defmodule GitStore.Consensus.TokenTest do
  use ExUnit.Case, async: true

  alias GitStore.Consensus.History
  alias GitStore.Consensus.Record
  alias GitStore.Consensus.Token
  alias GitStore.GitRepo

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule PlainRepo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule Note do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "notes" do
      field(:title, :string)
    end
  end

  @moduletag :tmp_dir

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.email=t@t", "-c", "user.name=t" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    out
  end

  defp sha!(path, rev \\ "HEAD"), do: path |> git!(["rev-parse", rev]) |> String.trim()

  # A plain commit, as any write.
  defp write!(%GitRepo{path: path}, file) do
    File.write!(Path.join(path, file), file)
    git!(path, ["add", file])
    git!(path, ["commit", "-q", "-m", "write #{file}"])
    sha!(path)
  end

  defp repo!(dir, name) do
    path = Path.join(dir, name)
    git!(dir, ["init", "-q", "-b", "main", path])
    git!(path, ["config", "user.name", "Writer"])
    git!(path, ["config", "user.email", "writer@example.invalid"])
    %GitRepo{path: path}
  end

  defp token(git_repo, holder, epoch, fence),
    do: %Token{repo: Path.basename(git_repo.path), holder: holder, epoch: epoch, fence: fence}

  describe "Token.writer?/1" do
    test "a writer id is a non-empty string without whitespace" do
      assert Token.writer?("device-0b1c")
      assert Token.writer?("writer-1f3e7c2a-9d4b-4c5e-8f6a-7b8c9d0e1f2a")

      for bad <- ["", "a b", "a\nb", "a\tb", "a\u0000", <<0xFF>>, nil, :device, 1],
          do: refute(Token.writer?(bad))
    end
  end

  describe "History messages" do
    test "a handover, a kept token and a takeover" do
      assert History.handover_message("device-b", 8) ==
               "consensus: token to device-b\n\nGitStore-Token: device-b\nGitStore-Epoch: 8\n"

      assert History.kept_message("device-a", 9) ==
               "consensus: token kept\n\nGitStore-Token: device-a\nGitStore-Epoch: 9\n"

      assert History.takeover_message("device-c", 10, "device-a") ==
               "consensus: token taken over by device-c\n\n" <>
                 "GitStore-Token: device-c\nGitStore-Epoch: 10\nGitStore-Takeover: device-a\n"

      assert History.creation_trailers("device-a") ==
               [{"GitStore-Token", "device-a"}, {"GitStore-Epoch", "1"}]

      assert_raise ArgumentError, fn -> History.handover_message("device b", 1) end
      assert_raise ArgumentError, fn -> History.handover_message("device-b", 0) end
      assert_raise ArgumentError, fn -> History.takeover_message("device-c", 2, "") end
    end

    test "entry/1 reads them back" do
      assert History.entry(History.handover_message("device-b", 8)) ==
               %{holder: "device-b", epoch: 8, takeover: nil}

      assert History.entry(History.takeover_message("device-c", 10, "device-a")) ==
               %{holder: "device-c", epoch: 10, takeover: "device-a"}

      assert History.entry("insert notes/a.md\n\nGitStore-Token: a\nGitStore-Epoch: 1\n") ==
               %{holder: "a", epoch: 1, takeover: nil}
    end

    test "entry/1 of anything else is nil" do
      for message <- [
            "write a\n",
            "write a\n\nGitStore-Epoch: 3\n",
            "GitStore-Token: a\nGitStore-Epoch: 1\n",
            "x\n\nGitStore-Token: a\n",
            "x\n\nGitStore-Token: a\nGitStore-Epoch: 0\n",
            "x\n\nGitStore-Token: a\nGitStore-Epoch: 2x\n",
            "x\n\nGitStore-Token: a\nGitStore-Token: b\nGitStore-Epoch: 2\n",
            "x\n\nGitStore-Token: a\nGitStore-Epoch: 2\nGitStore-Takeover: b\nGitStore-Takeover: c\n",
            "x\n\nGitStore-Token: a\nGitStore-Epoch: 2\n\nnot trailers\n"
          ],
          do: assert(History.entry(message) == nil, message)
    end
  end

  describe "History.holder/2" do
    setup %{tmp_dir: dir}, do: %{git_repo: repo!(dir, "ship-1")}

    test "on every commit of a history with handovers, cancels and takeovers",
         %{git_repo: git_repo} do
      before = write!(git_repo, "a")
      assert {:ok, %Token{epoch: 1, fence: adopted}} = History.adopt(git_repo, "device-a")
      a1 = write!(git_repo, "b")
      assert {:ok, to_b} = History.handover(git_repo, "device-b", 2)
      b1 = write!(git_repo, "c")
      # b offered the token to c, which never accepted: b keeps it.
      assert {:ok, to_c} = History.handover(git_repo, "device-c", 3)
      assert {:ok, kept} = History.keep(git_repo, "device-b", 4)
      b2 = write!(git_repo, "d")
      # b went out of reach; c took over.
      assert {:ok, taken} = History.take_over(git_repo, "device-c", 5, "device-b")
      c1 = write!(git_repo, "e")

      expected = [
        {before, nil},
        {adopted, token(git_repo, "device-a", 1, adopted)},
        {a1, token(git_repo, "device-a", 1, adopted)},
        {to_b, token(git_repo, "device-b", 2, to_b)},
        {b1, token(git_repo, "device-b", 2, to_b)},
        {to_c, token(git_repo, "device-c", 3, to_c)},
        {kept, token(git_repo, "device-b", 4, kept)},
        {b2, token(git_repo, "device-b", 4, kept)},
        {taken, token(git_repo, "device-c", 5, taken)},
        {c1, token(git_repo, "device-c", 5, taken)}
      ]

      for {sha, token} <- expected, do: assert({:ok, ^token} = History.holder(git_repo, sha))

      assert {:ok, %Token{holder: "device-c", epoch: 5}} = History.holder(git_repo)
      assert {:ok, %Token{holder: "device-c"}} = History.holder(git_repo, "main")

      # The handover commits are empty: only the writes change the tree.
      for sha <- [adopted, to_b, to_c, kept, taken],
          do:
            assert(
              sha!(git_repo.path, sha <> "^{tree}") == sha!(git_repo.path, sha <> "~1^{tree}")
            )

      assert git!(git_repo.path, ["log", "-1", "--format=%B", taken]) ==
               History.takeover_message("device-c", 5, "device-b") <> "\n"
    end

    test "a history without a handover has no holder", %{git_repo: git_repo} do
      assert {:ok, nil} = History.holder(git_repo)
      write!(git_repo, "a")
      write!(git_repo, "b")
      assert {:ok, nil} = History.holder(git_repo)

      assert {:ok, %Record{token: nil, given: nil, unreachable_since: nil}} =
               Record.read(git_repo)
    end

    test "an unknown commit is an error", %{git_repo: git_repo} do
      write!(git_repo, "a")
      assert {:error, {:not_found, "nope"}} = History.holder(git_repo, "nope")
    end
  end

  describe "History.adopt/3" do
    setup %{tmp_dir: dir}, do: %{git_repo: repo!(dir, "ship-1")}

    test "commits the first handover and records the token", %{git_repo: git_repo} do
      write!(git_repo, "a")
      {:ok, record} = Record.read(git_repo)
      record = %{record | given: {"device-z", 3}}
      :ok = Record.write(git_repo, record)

      assert {:ok, %Token{repo: "ship-1", holder: "device-a", epoch: 1, fence: fence} = token} =
               History.adopt(git_repo, "device-a", author: {"Adopter", "adopter@example.invalid"})

      assert fence == sha!(git_repo.path)

      assert git!(git_repo.path, ["log", "-1", "--format=%an %s"]) ==
               "Adopter consensus: token to device-a\n"

      # The record's other fields are kept.
      assert {:ok, %Record{token: ^token, given: {"device-z", 3}}} = Record.read(git_repo)
    end

    test "is refused when main has a handover", %{git_repo: git_repo} do
      write!(git_repo, "a")
      assert {:ok, %Token{}} = History.adopt(git_repo, "device-a")
      write!(git_repo, "b")
      head = sha!(git_repo.path)

      assert {:error, :adopted} = History.adopt(git_repo, "device-b")
      assert sha!(git_repo.path) == head
      assert {:ok, %Record{token: %Token{holder: "device-a"}}} = Record.read(git_repo)
      assert_raise ArgumentError, fn -> History.adopt(git_repo, "") end
    end

    test "adopts a repository without any commit", %{git_repo: git_repo} do
      assert {:ok, %Token{holder: "device-a", epoch: 1}} = History.adopt(git_repo, "device-a")
      assert {:ok, %Token{holder: "device-a"}} = History.holder(git_repo)
    end
  end

  describe "Record" do
    setup %{tmp_dir: dir} do
      git_repo = repo!(dir, "ship-1")
      %{git_repo: git_repo, fence: write!(git_repo, "a")}
    end

    test "is written, read, and survives the repository being reopened",
         %{git_repo: %{path: path} = git_repo, fence: fence} do
      since = ~U[2026-12-02 10:00:00.123456Z]

      record = %Record{
        token: token(git_repo, "device-a", 7, fence),
        given: {"device-b", 8},
        accepted: {"device-c", 3},
        unreachable_since: since
      }

      assert :ok = Record.write(git_repo, record)

      assert git!(path, ["config", "--get-regexp", "^gitstore\\.consensus\\."]) ==
               """
               gitstore.consensus.holder device-a
               gitstore.consensus.epoch 7
               gitstore.consensus.fence #{fence}
               gitstore.consensus.given device-b 8
               gitstore.consensus.accepted device-c 3
               gitstore.consensus.unreachable 2026-12-02T10:00:00Z
               """

      expected = %{record | unreachable_since: ~U[2026-12-02 10:00:00Z]}
      assert {:ok, ^expected} = Record.read(git_repo)

      # Closed and opened again, as after a restart.
      {:ok, repo} = Egit.open(path)
      :ok = Egit.close(repo)
      {:ok, reopened} = GitRepo.read(path)
      assert {:ok, ^expected} = Record.read(reopened)
    end

    test "a nil field removes its keys, clear/1 all of them",
         %{git_repo: %{path: path} = git_repo, fence: fence} do
      :ok =
        Record.write(git_repo, %Record{
          token: token(git_repo, "device-a", 7, fence),
          given: {"device-b", 8}
        })

      # The handover accepted: the giver drops its token, keeps `given`.
      assert :ok = Record.write(git_repo, %Record{given: {"device-b", 8}})
      assert {:ok, %Record{token: nil, given: {"device-b", 8}}} = Record.read(git_repo)

      assert :ok = Record.clear(git_repo)

      assert {:ok, %Record{token: nil, given: nil, unreachable_since: nil}} =
               Record.read(git_repo)

      assert {_out, 1} = System.cmd("git", ["config", "--get-regexp", "^gitstore\\."], cd: path)
    end

    test "a record that cannot be read is an error", %{
      git_repo: %{path: path} = git_repo,
      fence: fence
    } do
      set = fn key, value -> git!(path, ["config", "gitstore.consensus." <> key, value]) end

      unset = fn key ->
        System.cmd("git", ["config", "--unset", "gitstore.consensus." <> key], cd: path)
      end

      set.("holder", "device-a")
      assert {:error, {:invalid, "epoch", nil}} = Record.read(git_repo)
      set.("epoch", "0")
      assert {:error, {:invalid, "epoch", "0"}} = Record.read(git_repo)
      set.("epoch", "3")
      set.("fence", "abc")
      assert {:error, {:invalid, "fence", "abc"}} = Record.read(git_repo)
      set.("fence", fence)
      assert {:ok, %Record{token: %Token{epoch: 3}}} = Record.read(git_repo)

      unset.("holder")
      assert {:error, {:invalid, "epoch", "3"}} = Record.read(git_repo)
      unset.("epoch")
      unset.("fence")

      set.("given", "device-b")
      assert {:error, {:invalid, "given", "device-b"}} = Record.read(git_repo)
      set.("given", "device-b x")
      assert {:error, {:invalid, "given", "device-b x"}} = Record.read(git_repo)
      unset.("given")

      set.("unreachable", "yesterday")
      assert {:error, {:invalid, "unreachable", "yesterday"}} = Record.read(git_repo)
    end

    test "a field that would not read back is refused", %{git_repo: git_repo, fence: fence} do
      for record <- [
            %Record{token: token(git_repo, "device a", 1, fence)},
            %Record{token: token(git_repo, "device-a", 0, fence)},
            %Record{token: token(git_repo, "device-a", 1, "HEAD")},
            %Record{given: {"device-b", 0}},
            %Record{given: {"", 2}},
            %Record{accepted: {"device-c", 0}},
            %Record{accepted: "device-c"}
          ],
          do: assert_raise(ArgumentError, fn -> Record.write(git_repo, record) end)

      assert {:ok, %Record{token: nil}} = Record.read(git_repo)
    end
  end

  describe "a repository created with a consensus" do
    setup %{tmp_dir: dir} do
      root = Path.join(dir, "repos")
      plain = Path.join(dir, "plain")
      service = :"consensus_token_#{System.unique_integer([:positive])}"
      config = [path: root, flat: true, author: {"A", "a@example.invalid"}, consensus: service]
      start_supervised!({Repo, config})
      start_supervised!({GitStore.Consensus, name: service, repo: Repo, writer: "device-a"})
      start_supervised!({PlainRepo, path: plain, flat: true, author: {"A", "a@example.invalid"}})
      %{root: root, plain: plain, config: config}
    end

    test "its creator holds epoch 1 from its first commit", %{root: root, config: config} do
      Repo.insert!(%Note{id: "a", title: "A"}, prefix: "ship-1")
      git_repo = %GitRepo{path: Path.join(root, "ship-1")}
      first = sha!(git_repo.path)

      assert git!(git_repo.path, ["log", "-1", "--format=%B"]) ==
               "insert notes/a.md\n\nGitStore-Token: device-a\nGitStore-Epoch: 1\n\n"

      token = token(git_repo, "device-a", 1, first)
      assert {:ok, %Record{token: ^token}} = Record.read(git_repo)
      assert {:ok, ^token} = History.holder(git_repo)

      # On main, created as main: later commits carry the epoch.
      assert git!(git_repo.path, ["rev-parse", "--abbrev-ref", "HEAD"]) == "main\n"
      Repo.insert!(%Note{id: "b", title: "B"}, prefix: "ship-1")

      assert git!(git_repo.path, ["log", "-1", "--format=%B"]) ==
               "insert notes/b.md\n\nGitStore-Epoch: 1\n\n"

      assert {:ok, ^token} = History.holder(git_repo)
      assert {:error, :adopted} = History.adopt(git_repo, "device-b")

      # The token survives the Ecto repo and the repository being restarted.
      stop_supervised!(Repo)
      {:ok, repo} = Egit.open(git_repo.path)
      :ok = Egit.close(repo)
      start_supervised!({Repo, config})
      assert {:ok, %Record{token: ^token}} = Record.read(git_repo)
      assert {:ok, ^token} = History.holder(git_repo)
    end

    test "a repository with commits already is left as it is", %{root: root} do
      path = Path.join(root, "ship-2")
      git!(root, ["init", "-q", "-b", "main", path])
      File.write!(Path.join(path, "x"), "x")
      git!(path, ["add", "x"])
      git!(path, ["commit", "-q", "-m", "x"])

      Repo.insert!(%Note{id: "a", title: "A"}, prefix: "ship-2")
      assert git!(path, ["log", "-1", "--format=%B"]) == "insert notes/a.md\n"
      assert {:ok, %Record{token: nil}} = Record.read(%GitRepo{path: path})
      assert {:ok, nil} = History.holder(%GitRepo{path: path})
    end

    test "without a consensus, nothing changes", %{plain: plain} do
      PlainRepo.insert!(%Note{id: "a", title: "A"}, prefix: "ship-1")
      git_repo = %GitRepo{path: Path.join(plain, "ship-1")}

      assert git!(git_repo.path, ["log", "-1", "--format=%B"]) == "insert notes/a.md\n"
      assert {:ok, %Record{token: nil}} = Record.read(git_repo)
      assert {:ok, nil} = History.holder(git_repo)
    end

    test "the option is checked", %{tmp_dir: dir} do
      for consensus <- ["consensus", [writer: "a"], 1] do
        assert_raise ArgumentError, fn ->
          GitStore.Adapter.init(path: Path.join(dir, "x"), consensus: consensus)
        end
      end
    end
  end
end
