defmodule GitStore.Consensus.IntegrationTest do
  # Writers are registered by id in the BEAM (Transport.Local), and their Ecto
  # repos by module: one test at a time.
  use ExUnit.Case, async: false

  import Ecto.Changeset, only: [change: 2]

  alias GitStore.Consensus
  alias GitStore.Consensus.Transport.Local
  alias GitStore.Schema

  for name <- [RepoA, RepoB] do
    defmodule Module.concat(__MODULE__, name) do
      use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
    end
  end

  defmodule Comment do
    use GitStore.Schema

    @primary_key {:id, :binary_id, autogenerate: true}
    document "comments" do
      body(:text)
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
      collection(:comments, Comment)
    end
  end

  defmodule Note do
    use GitStore.Schema

    @primary_key {:at, GitStore.Timestamp, autogenerate: true, truncate: :second}
    document "notes" do
      body(:text)
    end
  end

  defmodule Persona do
    use GitStore.Schema, rekey: false

    @primary_key {:id, :binary_id, autogenerate: true}
    document "personas" do
      field(:name, :string)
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
      collection(:notes, Note)
      collection(:personas, Persona)
      collection(:sections, Section)
    end
  end

  alias __MODULE__.{RepoA, RepoB}

  @moduletag :tmp_dir
  @prefix "ship-1"
  @at ~U[2026-11-11 10:30:00Z]

  setup %{tmp_dir: dir} = ctx do
    integrate = Map.get(ctx, :integrate, :manual)
    a = start!(dir, :a, RepoA, integrate)
    RepoA.insert!(%Meta{name: "Out"}, prefix: @prefix)
    RepoA.insert!(%Section{id: "s", title: "Start"}, prefix: @prefix)

    File.mkdir_p!(b_root = Path.join(dir, "b"))
    git!(b_root, ["clone", "-q", a.path, Path.join(b_root, @prefix)])
    b = start!(dir, :b, RepoB, integrate)
    %{a: a, b: b}
  end

  defp start!(dir, key, repo, integrate) do
    writer = "writer-#{key}"
    service = Module.concat(__MODULE__, "Consensus#{key}")
    root = Path.join(dir, Atom.to_string(key))
    author = {writer, "#{writer}@example.invalid"}
    start_supervised!({repo, path: root, flat: true, author: author, consensus: service})

    start_supervised!(
      {Consensus,
       name: service,
       repo: repo,
       writer: writer,
       layouts: [Ship],
       transports: [{Local, []}],
       integrate: integrate,
       claim_wait: 200,
       claim_ttl: 200},
      id: service
    )

    %{service: service, writer: writer, repo: repo, path: Path.join(root, @prefix)}
  end

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.email=t@t", "-c", "user.name=t" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    out
  end

  defp files(path, rev, dir),
    do: path |> git!(["ls-tree", "-r", "--name-only", rev, dir]) |> String.split("\n", trim: true)

  defp get!(repo, schema, rel) do
    {:ok, document} = GitStore.read(repo, schema, rel, prefix: @prefix)
    document
  end

  # Writes made while a and b cannot reach each other, then they meet.
  defp apart(%{a: a, b: b}, fun) do
    :ok = Local.disconnect(a.writer, b.writer)

    try do
      fun.()
    after
      :ok = Local.reconnect(a.writer, b.writer)
    end
  end

  defp show(path, rev, file), do: git!(path, ["show", "#{rev}:#{file}"])
  defp sha(path, rev), do: path |> git!(["rev-parse", rev]) |> String.trim()

  # b writes on its writer branch.
  defp b_write!(b, declared, fun) do
    case Consensus.write(b.service, @prefix, declared, fun) do
      {:ok, result, {:branch, _}} -> result
      {:ok, result, {:branch, _}, _reason} -> result
    end
  end

  defp eventually(fun, tries \\ 100) do
    fun.()
  rescue
    error in [ExUnit.AssertionError, MatchError] ->
      if tries == 0, do: reraise(error, __STACKTRACE__)
      Process.sleep(20)
      eventually(fun, tries - 1)
  end

  test "two writers apart add :free documents, then meet: one main with all of them", ctx do
    %{a: a, b: b} = ctx
    :ok = Local.disconnect(a.writer, b.writer)

    for i <- 1..3, do: RepoA.insert!(%Entry{message: "a#{i}\n"}, prefix: @prefix)

    for i <- 1..3,
        do:
          b_write!(b, [Entry], fn ->
            RepoB.insert!(%Entry{message: "b#{i}\n"}, prefix: @prefix)
          end)

    :ok = Local.reconnect(a.writer, b.writer)
    :ok = Consensus.announce(b.service, @prefix)
    assert {:ok, applied} = Consensus.integrate(a.service, @prefix, b.writer)
    assert length(applied) == 3

    assert length(files(a.path, "main", "logbook")) == 6
    assert git!(a.path, ["log", "-1", "--format=%an%n%B", "main"]) =~ "writer-b\n"

    assert git!(a.path, ["log", "-1", "--format=%B", "main"]) =~
             ~r/GitStore-Integrated: writer-b\/[0-9a-f]{40}\nGitStore-Epoch: 1\n/

    # b follows a's main; its branch is rebuilt on it, its commits dropped.
    # main moves before the branch is rebuilt: wait for both.
    eventually(fn ->
      assert sha(b.path, "main") == sha(a.path, "main")
      assert sha(b.path, "writer/writer-b") == sha(b.path, "main")
      assert length(files(b.path, "HEAD", "logbook")) == 6
    end)

    # Again: nothing left to integrate.
    assert {:ok, []} = Consensus.integrate(a.service, @prefix, b.writer)
  end

  @tag integrate: :auto
  test "an announced writer branch is integrated by an :auto holder", ctx do
    %{a: a, b: b} = ctx
    :ok = Consensus.subscribe(a.service, @prefix)

    b_write!(b, :free, fn -> RepoB.insert!(%Entry{message: "b\n"}, prefix: @prefix) end)

    assert_receive {Consensus, @prefix, {:integrated, "writer-b", last}}, 2_000
    assert sha(a.path, "main") == last
    eventually(fn -> assert sha(b.path, "main") == last end)
  end

  test "a same-second Timestamp collision: the next free second", ctx do
    %{a: a, b: b} = ctx

    apart(ctx, fn ->
      RepoA.insert!(%Note{at: @at, text: "from a\n"}, prefix: @prefix)
      RepoA.insert!(%Note{at: DateTime.add(@at, 1), text: "a again\n"}, prefix: @prefix)

      b_write!(b, [Note], fn ->
        RepoB.insert!(%Note{at: @at, text: "from b\n"}, prefix: @prefix)
      end)
    end)

    :ok = Consensus.announce(b.service, @prefix)
    assert {:ok, [_]} = Consensus.integrate(a.service, @prefix, b.writer)

    assert files(a.path, "main", "notes") ==
             [
               "notes/20261111T103000Z.md",
               "notes/20261111T103001Z.md",
               "notes/20261111T103002Z.md"
             ]

    rekeyed = show(a.path, "main", "notes/20261111T103002Z.md")
    assert rekeyed =~ "at: 2026-11-11T10:30:02Z"
    assert rekeyed =~ "from b"
    assert show(a.path, "main", "notes/20261111T103000Z.md") =~ "from a"

    assert git!(a.path, ["log", "-1", "--format=%B", "main"]) =~
             "GitStore-Rekeyed: notes/20261111T103000Z.md notes/20261111T103002Z.md\n"

    assert %Note{text: "from b\n"} = get!(RepoA, Note, "notes/20261111T103002Z.md")
  end

  test "a UUID collision: a new UUID, its collections with it", ctx do
    %{a: a, b: b} = ctx
    id = Ecto.UUID.generate()

    apart(ctx, fn ->
      RepoA.insert!(%Entry{id: id, message: "a\n"}, prefix: @prefix)

      b_write!(b, [Entry, Comment], fn ->
        entry = RepoB.insert!(%Entry{id: id, message: "b\n"}, prefix: @prefix)
        RepoB.insert!(Schema.cast_parent(%Comment{text: "on b\n"}, :comments, entry))
      end)

      # b then edits its entry: the edit follows the new key.
      b_write!(b, [Entry], fn ->
        entry = get!(RepoB, Entry, "logbook/#{id}.md")
        RepoB.update!(change(entry, message: "b, edited\n"))
      end)
    end)

    :ok = Consensus.announce(b.service, @prefix)
    assert {:ok, [_, _]} = Consensus.integrate(a.service, @prefix, b.writer)

    documents =
      for file <- files(a.path, "main", "logbook"), Path.dirname(file) == "logbook", do: file

    [new] = documents -- ["logbook/#{id}.md"]
    new_id = new |> Path.basename(".md")
    assert new_id != id and match?({:ok, _}, Ecto.UUID.cast(new_id))
    assert show(a.path, "main", "logbook/#{id}.md") =~ "a\n"
    assert show(a.path, "main", new) =~ "id: #{new_id}"
    assert show(a.path, "main", new) =~ "b, edited"
    assert [comment] = files(a.path, "main", "logbook/#{new_id}/comments")
    assert show(a.path, "main", comment) =~ "on b"
    assert files(a.path, "main", "logbook/#{id}") == []
  end

  test "a rekey: false collision stops, and is resolved by dropping it", ctx do
    %{a: a, b: b} = ctx
    :ok = Consensus.subscribe(a.service, @prefix)
    id = Ecto.UUID.generate()

    apart(ctx, fn ->
      RepoA.insert!(%Persona{id: id, name: "A"}, prefix: @prefix)

      b_write!(b, [Persona], fn -> RepoB.insert!(%Persona{id: id, name: "B"}, prefix: @prefix) end)

      b_write!(b, [Entry], fn -> RepoB.insert!(%Entry{message: "after\n"}, prefix: @prefix) end)
    end)

    b_tip = sha(b.path, "writer/writer-b")

    :ok = Consensus.announce(b.service, @prefix)
    main = sha(a.path, "main")

    assert {:error, {:conflict, commit, ["personas/" <> _]}} =
             Consensus.integrate(a.service, @prefix, b.writer)

    assert_receive {Consensus, @prefix, {:conflict, "writer-b", ^commit, _paths}}

    # Stopped: main and b's remaining commits untouched, until resolved.
    assert sha(a.path, "main") == main
    assert sha(b.path, "writer/writer-b") == b_tip
    assert {:error, {:conflict, ^commit, _}} = Consensus.integrate(a.service, @prefix, b.writer)

    assert {:ok, %{conflicts: %{"writer-b" => {^commit, _}}}} =
             Consensus.status(a.service, @prefix)

    assert {:ok, [_after]} = Consensus.resolve(a.service, @prefix, b.writer, commit, :dropped)
    assert show(a.path, "main", "personas/#{id}.md") =~ "name: A"

    assert git!(a.path, ["log", "--format=%s", "main"]) =~
             "consensus: dropped writer-b/#{commit}\n"

    # b drops it as integrated when it follows.
    eventually(fn ->
      assert sha(b.path, "main") == sha(a.path, "main")
      assert sha(b.path, "writer/writer-b") == sha(b.path, "main")
    end)
  end

  test "a rekey: false collision resolved by a merge the consumer wrote", ctx do
    %{a: a, b: b} = ctx
    id = Ecto.UUID.generate()

    apart(ctx, fn ->
      RepoA.insert!(%Persona{id: id, name: "A"}, prefix: @prefix)

      b_write!(b, [Persona], fn -> RepoB.insert!(%Persona{id: id, name: "B"}, prefix: @prefix) end)
    end)

    :ok = Consensus.announce(b.service, @prefix)
    assert {:error, {:conflict, commit, _}} = Consensus.integrate(a.service, @prefix, b.writer)

    persona = get!(RepoA, Persona, "personas/#{id}.md")
    RepoA.update!(change(persona, name: "A and B"))
    assert {:ok, []} = Consensus.resolve(a.service, @prefix, b.writer, commit, :merged)
    assert {:error, :not_found} = Consensus.resolve(a.service, @prefix, b.writer, commit, :merged)

    assert show(a.path, "main", "personas/#{id}.md") =~ "name: A and B"
    assert git!(a.path, ["log", "-1", "--format=%B", "main"]) =~ "GitStore-Resolved: merged\n"
  end

  test "one document edited on both sides stops integration", ctx do
    %{a: a, b: b} = ctx

    apart(ctx, fn ->
      section = get!(RepoA, Section, "sections/s.md")
      RepoA.update!(change(section, title: "By a"))

      b_write!(b, :branch, fn ->
        RepoB.update!(change(get!(RepoB, Section, "sections/s.md"), title: "By b"))
      end)
    end)

    :ok = Consensus.announce(b.service, @prefix)

    assert {:error, {:conflict, _commit, ["sections/s.md"]}} =
             Consensus.integrate(a.service, @prefix, b.writer)

    assert show(a.path, "main", "sections/s.md") =~ "title: By a"
    assert git!(a.path, ["status", "--porcelain"]) == ""
  end

  test "integrating needs the token", ctx do
    assert {:error, :not_holder} = Consensus.integrate(ctx.b.service, @prefix, ctx.a.writer)

    assert {:error, :not_holder} =
             Consensus.resolve(ctx.b.service, @prefix, ctx.a.writer, "x", :dropped)
  end
end
