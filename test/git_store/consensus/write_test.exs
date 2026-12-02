defmodule GitStore.Consensus.WriteTest do
  # Writers are registered by id in the BEAM (Transport.Local), and their Ecto
  # repos by module: one test at a time.
  use ExUnit.Case, async: false

  alias GitStore.Consensus
  alias GitStore.Consensus.Record
  alias GitStore.Consensus.Refused
  alias GitStore.Consensus.Token
  alias GitStore.Consensus.Transport.Local

  for name <- [RepoA, RepoB] do
    defmodule Module.concat(__MODULE__, name) do
      use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
    end
  end

  defmodule Meta do
    use GitStore.Schema

    @primary_key :singleton
    document "meta" do
      field(:name, :string)
    end
  end

  defmodule Entry do
    use GitStore.Schema

    @primary_key {:id, :binary_id, autogenerate: true}
    document "logbook" do
      body(:message)
    end
  end

  defmodule Section do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "sections" do
      field(:title, :string)
    end
  end

  defmodule Ship do
    use GitStore.Schema

    repo "ship" do
      document(:meta, Meta)
      collection(:logbook, Entry)
      collection(:sections, Section)
    end
  end

  alias __MODULE__.{RepoA, RepoB}

  @moduletag :tmp_dir
  @prefix "ship-1"

  setup %{tmp_dir: dir} do
    :persistent_term.put({__MODULE__, :policy}, :refuse)
    policy = fn _prefix, _claimant -> :persistent_term.get({__MODULE__, :policy}) end
    a = start!(dir, :a, RepoA, release_policy: policy)
    # a creates the repository: it holds epoch 1 from its first commit.
    RepoA.insert!(%Meta{name: "Out"}, prefix: @prefix)
    assert %Token{holder: "writer-a", epoch: 1} = token(a)

    File.mkdir_p!(b_root = Path.join(dir, "b"))
    git!(b_root, ["clone", "-q", a.path, Path.join(b_root, @prefix)])
    %{a: a, b_root: b_root, dir: dir}
  end

  defp start!(dir, key, repo, opts) do
    writer = "writer-#{key}"
    service = Module.concat(__MODULE__, "Consensus#{key}")
    root = Path.join(dir, Atom.to_string(key))

    start_supervised!(
      {repo,
       path: root, flat: true, author: {writer, "#{writer}@example.invalid"}, consensus: service}
    )

    config =
      [
        name: service,
        repo: repo,
        writer: writer,
        layouts: [Ship],
        transports: [{Local, []}],
        claim_wait: 300,
        claim_ttl: 300
      ] ++ opts

    start_supervised!({Consensus, config}, id: service)
    %{service: service, writer: writer, repo: repo, path: Path.join(root, @prefix)}
  end

  defp b!(ctx, opts \\ []), do: start!(ctx.dir, :b, RepoB, opts)

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.email=t@t", "-c", "user.name=t" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    out
  end

  defp token(writer) do
    {:ok, record} = Record.read(%GitStore.GitRepo{path: writer.path})
    record.token
  end

  defp head(path, format \\ "%B"), do: git!(path, ["log", "-1", "--format=#{format}"])
  defp sha(path, rev \\ "HEAD"), do: path |> git!(["rev-parse", rev]) |> String.trim()
  defp branch(path), do: path |> git!(["rev-parse", "--abbrev-ref", "HEAD"]) |> String.trim()
  defp clean?(path), do: git!(path, ["status", "--porcelain"]) == ""

  describe "the holder" do
    test "writes main, whatever the sensibility, with the epoch trailer", %{a: a} do
      for {declared, write} <- [
            {:free, fn -> RepoA.insert!(%Entry{message: "x"}, prefix: @prefix) end},
            {:branch, fn -> RepoA.insert!(%Section{id: "s", title: "S"}, prefix: @prefix) end},
            {:forbid, fn -> RepoA.update!(Ecto.Changeset.change(meta(RepoA), name: "In")) end}
          ] do
        before = sha(a.path)
        assert {:ok, _result, :main} = Consensus.write(a.service, @prefix, declared, write)
        assert sha(a.path, "HEAD~1") == before
        assert head(a.path) =~ ~r/\n\nGitStore-Epoch: 1\n/
      end

      # A write outside write/4 is guarded and trailed the same.
      RepoA.insert!(%Entry{message: "y"}, prefix: @prefix)
      assert head(a.path) =~ ~r/\n\nGitStore-Epoch: 1\n/
      assert branch(a.path) == "main"
    end
  end

  defp meta(repo) do
    {:ok, meta} = GitStore.get(repo, Ship, :meta, prefix: @prefix)
    meta
  end

  describe "a writer without the token" do
    test "writes :free and :branch paths on its writer branch, with its trailers", ctx do
      b = b!(ctx)
      main = sha(b.path)

      assert {:ok, %Entry{}, {:branch, "writer/writer-b"}} =
               Consensus.write(b.service, @prefix, [Entry], fn ->
                 RepoB.insert!(%Entry{message: "x"}, prefix: @prefix)
               end)

      assert branch(b.path) == "writer/writer-b"
      assert head(b.path) =~ "\n\nGitStore-Writer: writer-b\nGitStore-Collision: free\n"

      # :branch claims the token; a refuses (its default policy): written on
      # the branch, with the reason.
      assert {:ok, _section, {:branch, "writer/writer-b"}, :refused} =
               Consensus.write(b.service, @prefix, :branch, fn ->
                 RepoB.insert!(%Section{id: "s", title: "S"}, prefix: @prefix)
               end)

      assert head(b.path) =~ "\n\nGitStore-Writer: writer-b\nGitStore-Collision: branch\n"
      assert sha(b.path, "main") == main
      assert clean?(b.path)
    end

    test "a :forbid write is refused by the intent, and nothing is written", ctx do
      b = b!(ctx)
      before = sha(b.path)

      assert {:error, :refused} =
               Consensus.write(b.service, @prefix, ["meta.md"], fn ->
                 RepoB.update!(Ecto.Changeset.change(meta(RepoB), name: "In"))
               end)

      assert sha(b.path) == before
      assert clean?(b.path)
    end

    test "a :forbid path written on the writer branch is refused and nothing committed", ctx do
      b = b!(ctx)
      {:ok, _entry, {:branch, _}} = Consensus.write(b.service, @prefix, :free, fn -> :ok end)
      before = sha(b.path)

      # Declared :free, but it writes meta.md too.
      assert {:error, {:consensus, :forbid, ["meta.md"]}} =
               Consensus.write(b.service, @prefix, :free, fn ->
                 RepoB.insert!(%Entry{message: "x"}, prefix: @prefix)
                 RepoB.update!(Ecto.Changeset.change(meta(RepoB), name: "In"))
               end)

      assert sha(b.path) == before
      assert clean?(b.path)
      assert meta(RepoB).name == "Out"

      # Outside a transaction, it raises.
      assert_raise Refused, ~r/forbid write here: meta.md/, fn ->
        RepoB.update!(Ecto.Changeset.change(meta(RepoB), name: "In"))
      end

      assert sha(b.path) == before
      assert clean?(b.path)
    end

    test "writing main without the token is refused", ctx do
      b = b!(ctx)
      assert branch(b.path) == "main"
      before = sha(b.path)

      assert {:error, {:consensus, :free, [_entry]}} =
               RepoB.transaction(fn -> RepoB.insert!(%Entry{message: "x"}, prefix: @prefix) end)

      assert sha(b.path) == before
      assert clean?(b.path)
    end

    test "a transaction over two repositories, one refused, commits neither", ctx do
      b = b!(ctx)
      {:ok, _, {:branch, _}} = Consensus.write(b.service, @prefix, :free, fn -> :ok end)
      before = sha(b.path)
      other = Path.join(ctx.b_root, "ship-2")

      assert {:error, {:consensus, :forbid, ["meta.md"]}} =
               RepoB.transaction(fn ->
                 # b creates ship-2: allowed alone.
                 RepoB.insert!(%Meta{name: "Two"}, prefix: "ship-2")
                 RepoB.update!(Ecto.Changeset.change(meta(RepoB), name: "In"))
               end)

      assert sha(b.path) == before
      assert clean?(b.path)
      assert {_out, code} = System.cmd("git", ["rev-parse", "-q", "--verify", "HEAD"], cd: other)
      assert code != 0
      refute File.exists?(Path.join(other, "meta.md"))
    end

    test "writes go to its worktree, main staying checked out", ctx do
      worktrees = Path.join(ctx.dir, "b-writer")
      b = b!(ctx, writer_checkout: {:worktree, &Path.join(worktrees, &1)})
      tree = Path.join(worktrees, @prefix)
      main = sha(b.path)

      assert {:ok, %Entry{id: id}, {:branch, "writer/writer-b"}} =
               Consensus.write(b.service, @prefix, :free, fn ->
                 RepoB.insert!(%Entry{message: "x"}, prefix: @prefix)
               end)

      assert branch(b.path) == "main"
      assert sha(b.path) == main
      assert File.exists?(Path.join([tree, "logbook", id <> ".md"]))
      refute File.exists?(Path.join([b.path, "logbook", id <> ".md"]))
      assert head(tree) =~ "GitStore-Writer: writer-b\nGitStore-Collision: free\n"
      assert clean?(tree) and clean?(b.path)

      # Outside write/4, the prefix is the checkout of main again.
      assert {:error, {:consensus, :free, _}} =
               RepoB.transaction(fn -> RepoB.insert!(%Entry{message: "y"}, prefix: @prefix) end)
    end
  end

  test "once handed the token, the writer writes main", ctx do
    b = b!(ctx)
    :persistent_term.put({__MODULE__, :policy}, :accept)

    assert {:ok, _meta, :main} =
             Consensus.write(b.service, @prefix, [Meta], fn ->
               RepoB.update!(Ecto.Changeset.change(meta(RepoB), name: "In"))
             end)

    assert branch(b.path) == "main"
    assert head(b.path) =~ ~r/\n\nGitStore-Epoch: 2\n/
    assert head(b.path, "%s") == "update meta.md\n"

    assert git!(b.path, ["log", "-1", "--format=%s", "HEAD~1"]) ==
             "consensus: token to writer-b\n"

    # a, without it now, writes its writer branch.
    assert {:ok, _entry, {:branch, "writer/writer-a"}} =
             Consensus.write(ctx.a.service, @prefix, :free, fn ->
               RepoA.insert!(%Entry{message: "x"}, prefix: @prefix)
             end)

    assert head(ctx.a.path) =~ "GitStore-Writer: writer-a\n"
  end
end
