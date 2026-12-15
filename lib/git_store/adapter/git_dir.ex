defmodule GitStore.Adapter.GitDir do
  @moduledoc false
  # The git directory of a checkout, and the creation of a repository, for
  # `GitStore.Adapter` and `GitStore.Adapter.Keeper`.

  @doc """
  The git directory of the checkout at `path`: its `.git`, or, for a linked
  worktree (`git worktree add`), the directory its `.git` file names
  (`gitdir: <path>`). `nil` when `path` is not a checkout.
  """
  @spec path(Path.t()) :: Path.t() | nil
  def path(path) do
    dot_git = Path.join(path, ".git")

    cond do
      File.dir?(dot_git) -> dot_git
      File.regular?(dot_git) -> linked(dot_git, path)
      true -> nil
    end
  end

  defp linked(dot_git, path) do
    case File.read(dot_git) do
      {:ok, "gitdir: " <> dir} -> Path.expand(String.trim(dir), path)
      _other -> nil
    end
  end

  @doc """
  Opens the repository at `path`. If there is none, creates it, on `branch`:
  an existing one keeps the branch it is on.

  egit has no option for the first branch, and takes git's
  `init.defaultBranch`: `HEAD` is written once it has created the repository,
  which has no commit yet.
  """
  @spec open(Path.t(), String.t()) :: {:ok, Egit.repo()} | {:error, term()}
  def open(path, branch) do
    if path(path), do: Egit.init(path), else: create(path, branch)
  end

  defp create(path, branch) do
    with {:ok, repo} <- Egit.init(path),
         :ok <- File.write(Path.join([path, ".git", "HEAD"]), "ref: refs/heads/#{branch}\n") do
      {:ok, repo}
    end
  end

  @doc """
  Whether git takes `name` as the name of a branch: the rules of
  `git check-ref-format`, and those of `git branch`, which refuses `HEAD` and
  a leading `-`.
  """
  @spec branch?(term()) :: boolean()
  def branch?(name) when is_binary(name) do
    String.valid?(name) and name not in ["", "HEAD"] and
      not String.starts_with?(name, "-") and not String.ends_with?(name, ".") and
      not String.contains?(name, ["..", "@{"]) and
      not Regex.match?(~r/[\x00-\x20\x7f~^:?*\[\\]/, name) and
      name |> String.split("/") |> Enum.all?(&component?/1)
  end

  def branch?(_name), do: false

  defp component?(component) do
    component != "" and not String.starts_with?(component, ".") and
      not String.ends_with?(component, ".lock")
  end
end
