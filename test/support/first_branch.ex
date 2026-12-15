defmodule GitStore.Test.FirstBranch do
  @moduledoc """
  Creates a repository in each way the adapter does, and tells the branch it
  starts on. For a node of its own: libgit2 reads the global git config once,
  when it is loaded.
  """
  alias GitStore.Test.LogEntry

  defmodule Repo do
    @moduledoc false
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  @doc """
  The branch of a repository created under `dir` with the repo options
  `opts`: the root of a repo, by `storage_up/1`, by the first write to a
  prefix, and by a move to another one.
  """
  @spec create(Path.t(), keyword()) :: %{atom() => String.t()}
  def create(dir, opts) do
    {:ok, _apps} = Application.ensure_all_started(:git_store)
    opts = [author: {"Ada", "ada@example.com"}] ++ opts

    root = Path.join(dir, "root")
    run([path: root] ++ opts, fn -> Repo.insert!(%LogEntry{message: "Out"}) end)

    storage = Path.join(dir, "storage")
    :ok = GitStore.Adapter.storage_up([path: storage] ++ opts)

    flat = Path.join(dir, "flat")

    run([path: flat, flat: true] ++ opts, fn ->
      entry = Repo.insert!(%LogEntry{message: "Out"}, prefix: "voyage-1")
      {:ok, _entry} = GitStore.move(Repo, entry, {:prefix, "voyage-2"})
    end)

    %{
      root: head(root),
      storage_up: head(storage),
      prefix: head(Path.join(flat, "voyage-1")),
      move: head(Path.join(flat, "voyage-2"))
    }
  end

  @doc "The branch that a repository created by git itself starts on."
  @spec git(Path.t()) :: String.t()
  def git(path) do
    {:ok, _apps} = Application.ensure_all_started(:git_store)
    {:ok, _repo} = Egit.init(path)
    head(path)
  end

  @doc "The branch checked out in the repository at `path`."
  @spec head(Path.t()) :: String.t()
  def head(path) do
    "ref: refs/heads/" <> branch = File.read!(Path.join([path, ".git", "HEAD"]))
    String.trim(branch)
  end

  defp run(opts, fun) do
    {:ok, pid} = Repo.start_link(opts)
    fun.()
    Supervisor.stop(pid)
  end
end
