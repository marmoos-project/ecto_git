defmodule GitStore.FirstBranchTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias GitStore.Adapter
  alias GitStore.Adapter.GitDir
  alias GitStore.GitRepo
  alias GitStore.Test.{FirstBranch, LogEntry, Voyage}

  defmodule Laptop do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule Phone do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  @moduletag :tmp_dir
  @author {"Ada", "ada@example.com"}

  describe "on a machine whose init.defaultBranch is trunk" do
    setup %{tmp_dir: dir} do
      home = Path.join(dir, "home")
      File.mkdir_p!(home)
      File.write!(Path.join(home, ".gitconfig"), "[init]\n\tdefaultBranch = trunk\n")

      {:ok, peer, _node} =
        :peer.start_link(%{
          connection: :standard_io,
          env: [{~c"HOME", to_charlist(home)}, {~c"XDG_CONFIG_HOME", to_charlist(home)}],
          args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
        })

      %{call: fn fun, args -> :peer.call(peer, FirstBranch, fun, args, 30_000) end}
    end

    test "git itself takes it", %{call: call, tmp_dir: dir} do
      assert call.(:git, [Path.join(dir, "plain")]) == "trunk"
    end

    test "a new repository starts on master", %{call: call, tmp_dir: dir} do
      assert call.(:create, [dir, []]) ==
               %{root: "master", storage_up: "master", prefix: "master", move: "master"}
    end

    test "a new repository starts on :initial_branch", %{call: call, tmp_dir: dir} do
      assert call.(:create, [dir, [initial_branch: "main"]]) ==
               %{root: "main", storage_up: "main", prefix: "main", move: "main"}
    end
  end

  test "an existing repository keeps its branch", %{tmp_dir: dir} do
    path = Path.join(dir, "data")
    opts = [path: path, author: @author]

    start_supervised!({Laptop, opts ++ [initial_branch: "work/one"]})
    Laptop.insert!(%LogEntry{message: "Out"})
    assert FirstBranch.head(path) == "work/one"

    stop_supervised!(Laptop)
    start_supervised!({Laptop, opts ++ [initial_branch: "main"]})
    Laptop.insert!(%LogEntry{message: "Back"})
    assert FirstBranch.head(path) == "work/one"

    # egit's process for the repository goes down: it is opened again.
    {:ok, repo} = Egit.open(path)
    ref = Process.monitor(repo)
    Process.exit(repo, :kill)
    assert_receive {:DOWN, ^ref, :process, ^repo, :killed}
    Laptop.insert!(%LogEntry{message: "Again"})
    assert FirstBranch.head(path) == "work/one"

    assert {:error, :already_up} = Adapter.storage_up(opts)
    assert {:ok, entries} = GitStore.load(Laptop, Voyage, :logbook)
    assert length(entries) == 3
  end

  test "what one device pushes to a server on main, another checks out", %{tmp_dir: dir} do
    origin = Path.join(dir, "trip.git")
    {_out, 0} = System.cmd("git", ["init", "-q", "--bare", "-b", "main", origin])
    uri = URI.new!("file://" <> origin)

    for {repo, name} <- [{Laptop, "laptop"}, {Phone, "phone"}] do
      path = Path.join(dir, name)
      start_supervised!({repo, path: path, flat: true, author: @author, initial_branch: "main"})
    end

    Laptop.insert!(%LogEntry{message: "Out"}, prefix: "voyage-trip")
    {:ok, git_repo} = GitRepo.read(Path.join(dir, "laptop/voyage-trip"))
    {:ok, git_repo} = GitRepo.add_remote(git_repo, "origin", uri)
    assert :ok = GitRepo.push(git_repo, "origin")

    assert {:ok, _git_repo} = uri |> GitRepo.init() |> GitRepo.checkout(Phone, Voyage)

    assert {:ok, [%LogEntry{message: "Out"}]} =
             GitStore.load(Phone, Voyage, :logbook, prefix: "voyage-trip")
  end

  describe ":initial_branch" do
    test "must name a branch", %{tmp_dir: dir} do
      for name <- ["", "a b", "a..b", "-a", "HEAD", :main, nil] do
        opts = [path: Path.join(dir, "data"), initial_branch: name]
        assert_raise ArgumentError, ~r/:initial_branch must name/, fn -> Adapter.init(opts) end

        assert_raise ArgumentError, ~r/:initial_branch must name/, fn ->
          Adapter.storage_up(opts)
        end
      end

      refute File.exists?(Path.join(dir, "data"))
    end

    property "takes the names that git takes" do
      piece =
        one_of([
          string(:alphanumeric, min_length: 1, max_length: 3),
          member_of(~w(. .. / // - @ { @{ .lock ~ ^ : ? * [ \\ é HEAD) ++ [" ", "\t", "\x7f"])
        ])

      check all(pieces <- list_of(piece, min_length: 1, max_length: 5), max_runs: 300) do
        name = Enum.join(pieces)
        assert GitDir.branch?(name) == git_branch?(name), "git disagrees on #{inspect(name)}"
      end
    end
  end

  # `check-ref-format --branch` would also expand `@{-1}`. The full name does
  # not, but knows nothing of what `git branch` refuses on top.
  defp git_branch?(name) do
    {_out, status} = System.cmd("git", ["check-ref-format", "refs/heads/" <> name])
    status == 0 and name != "HEAD" and not String.starts_with?(name, "-")
  end
end
