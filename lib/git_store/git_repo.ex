defmodule GitStore.GitRepo do
  @moduledoc """
  Checks out, pushes and pulls the git repositories that hold documents.

  The struct is the state of one of them, often known by a document that
  references it (see `GitStore.Reference`): its remotes, the remote each
  branch tracks, and its working tree, once checked out.

      {:ok, crew} = GitStore.read(Repo, Crew, "crew/pat.md")
      git_repo = GitStore.GitRepo.init(crew.ship)
      {:ok, git_repo} = GitStore.GitRepo.checkout(git_repo, Repo, Ship)
      :ok = GitStore.GitRepo.pull(git_repo)

  ## The struct and `.git/config`

    * `path` - the working tree, `nil` until checked out
    * `remotes` - by name, the remote's URL, as a `URI`
    * `branches` - by local branch name, the remote it tracks
      (`branch.<name>.remote`)

  Once checked out, `read/1` builds the struct from the repository's
  `.git/config`, and `write/1` writes it there; `add_remote/3` and
  `del_remote/2` change both. Without a path, they only change the struct:
  `checkout/4` writes it.

  ## Working tree

  `checkout/4` clones the `"origin"` remote into the Ecto repo's root, as
  the repository `<repo name>-<id>` (`prefix/2`): `<repo name>` is the repo
  layout's (`GitStore.Schema.Repo.repo/2`), and the last segment of origin's
  path, without `.git`, is either already `<repo name>-<id>` (a server
  naming its repositories by their prefix, `https://host/git/voyage-<id>`)
  or `<id>`. That is also the prefix `GitStore.Adapter.repository/2`
  selects, so its documents are then read and written with
  `prefix: "<repo name>-<id>"`, the same as where the repository was
  created: a relative reference between two repositories (`../ship-<id>`)
  resolves in either place.

  ## Synchronous

  Every function returns once git is done. The git operations run in tasks of
  their own, so egit's messages never reach the caller.
  Options of the network operations (`checkout/4`, `push/3`, `pull/3`):

    * `:timeout` - in ms, defaults to `60_000`: the result is then
      `{:error, :timeout}` (see [Timeouts](#module-timeouts))
    * `:credentials` - egit's, as `%{type: :token, token: token}`: see
      [its documentation](https://github.com/saleyn/egit/blob/main/CREDENTIALS.md)
    * `:headers` - extra HTTP headers, `["Name: value"]`, sent on every
      request of the operation: `["Authorization: Bearer " <> token]` for a
      server that takes a bearer token. They authenticate the LFS transfer
      too.
    * `:lfs_transfer` - how `push/3` uploads LFS objects, a
      `GitStore.LFS.Transfer` (see there)
    * `:progress` - `{pid, ref}`: while git transfers, `pid` receives
      `{:egit_progress, ref, :fetch | :push, %{done: n, total: n, bytes: n}}`.
      `checkout/4` reports its clone, `pull/3` its fetch only (the
      fast-forward is local), `push/3` its git push, not the LFS upload
      before it. A clone skipped because the repository is already there
      sends nothing.

  egit's `:deferred` (the host was unreachable while the app was in the
  background) is `{:error, :deferred}`: egit runs the operation again when
  the app is active, but nobody waits for it then.

  ## Timeouts

  A timeout ends the wait, not the operation: git can't be interrupted, so what
  it was doing goes on in the background, and the next operation on the same
  repository comes after it. So after `{:error, :timeout}`:

    * a checkout may still complete. Call `checkout/4` again: it waits for the
      clone that is running, within its own `:timeout`, rather than start
      another
    * a pull may have fetched only. Pull again
    * a push may still reach the server. Push again: it has nothing to send if
      it did

  ## A refused push

  A push the server refuses, for any of its refs, is `{:error, {:rejected,
  refs, messages}}`: each refused ref with the server's reason
  (`{"refs/heads/main", "pre-receive hook declined"}`), and the lines the
  server sent the client (what `git push` shows as `remote:`, e.g. a hook's
  explanation).

  ## Pull

  `pull/3` fetches, then fast-forwards the current branch to the remote's.
  egit cannot write merge commits, so when both have new commits, the
  working tree is left as it was, and the result is `{:error, :diverged}`.
  """
  import GitStore.Utils

  alias GitStore.Adapter
  alias GitStore.Adapter.GitDir
  alias GitStore.GitRepo.Worker
  alias GitStore.Schema

  defstruct path: nil, remotes: %{}, branches: %{}

  @type t :: %__MODULE__{
          path: Path.t() | nil,
          remotes: %{String.t() => URI.t()},
          branches: %{String.t() => String.t()}
        }

  @type opt ::
          {:timeout, timeout()}
          | {:credentials, map()}
          | {:headers, [String.t()]}
          | {:lfs_transfer, GitStore.LFS.Transfer.t() | nil}
          | {:progress, {pid(), term()} | nil}

  @type error ::
          :timeout
          | :deferred
          | :not_checked_out
          | :detached
          | :diverged
          | {:conflict, [String.t()]}
          | {:no_remote, String.t()}
          | {:rejected, [{ref :: String.t(), reason :: String.t()}], messages :: [String.t()]}
          | term()

  @timeout 60_000
  @origin "origin"

  @doc """
  A repository known by its reference, the `URI` of a `GitStore.Reference`:
  its `"origin"` remote. Nothing is written until `checkout/4`.
  """
  @spec init(URI.t()) :: t()
  def init(%URI{} = uri), do: %__MODULE__{remotes: %{@origin => uri}}

  @doc """
  Reads the remotes and the branches' remotes from the `.git/config` of the
  repository at `path`.
  """
  @spec read(Path.t()) :: {:ok, t()} | {:error, error()}
  def read(path) do
    with {:ok, repo} <- Egit.open(path),
         {:ok, remotes} <- git(repo, :list_remotes, []),
         {:ok, branches} <- git(repo, :list_branches, [[:local]]),
         {:ok, branches} <- tracked(repo, branches) do
      {:ok,
       %__MODULE__{
         path: path,
         remotes: Map.new(remotes, fn {name, url, _dirs} -> {name, uri(url)} end),
         branches: branches
       }}
    end
  end

  # As GitStore.Reference casts them; an scp-like `git@host:path` is no URI.
  defp uri(url) do
    case URI.new(url) do
      {:ok, uri} -> uri
      {:error, _part} -> %URI{path: url}
    end
  end

  defp tracked(repo, branches) do
    Enum.reduce_while(branches, {:ok, %{}}, fn {:local, branch}, {:ok, acc} ->
      case git(repo, :config_get, ["branch.#{branch}.remote"]) do
        {:ok, remote} -> {:cont, {:ok, Map.put(acc, branch, remote)}}
        {:error, {:git, :not_found}} -> {:cont, {:ok, acc}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc """
  Writes `git_repo`'s remotes and branches' remotes to its `.git/config`:
  remotes are added, changed or removed to match. A branch's remote is set,
  and its `branch.<name>.merge` too if it has none; a branch left out of
  `branches` keeps what it had.

  `{:error, :not_checked_out}` without a path.
  """
  @spec write(t()) :: :ok | {:error, error()}
  def write(%__MODULE__{path: nil}), do: {:error, :not_checked_out}

  def write(%__MODULE__{path: path} = git_repo) do
    with {:ok, repo} <- Egit.open(path),
         {:ok, current} <- git(repo, :list_remotes, []),
         :ok <- write_remotes(repo, current, git_repo.remotes) do
      write_branches(repo, git_repo.branches)
    end
  end

  defp write_remotes(repo, current, remotes) do
    current = Map.new(current, fn {name, url, _dirs} -> {name, url} end)

    changes =
      Enum.flat_map(remotes, fn {name, uri} ->
        url = URI.to_string(uri)

        case current do
          %{^name => ^url} -> []
          %{^name => _other} -> [{:remote_set_url, [name, url]}]
          _ -> [{:remote_add, [name, url]}]
        end
      end) ++
        for name <- Map.keys(current), not Map.has_key?(remotes, name) do
          {:remote_delete, [name]}
        end

    each(changes, fn {fun, args} -> git_ok(repo, fun, args) end)
  end

  defp write_branches(repo, branches) do
    each(branches, fn {branch, remote} ->
      with :ok <- git_ok(repo, :config_set, ["branch.#{branch}.remote", remote]) do
        case git(repo, :config_get, ["branch.#{branch}.merge"]) do
          {:ok, _merge} -> :ok
          {:error, {:git, :not_found}} -> git_ok(repo, :config_set, merge(branch))
          {:error, reason} -> {:error, reason}
        end
      end
    end)
  end

  defp merge(branch), do: ["branch.#{branch}.merge", "refs/heads/#{branch}"]

  @doc """
  Clones `git_repo`'s `"origin"` remote, as the repository
  `<repo name>-<id>` in the root of the Ecto repo `repo`, `repo_layout`
  naming it (see [Working tree](#module-working-tree)), then writes its other
  remotes and branches there. Returns it, read back, with its path.

      {:ok, git_repo} =
        URI.new!("https://example.com/ada.git")
        |> GitStore.GitRepo.init()
        |> GitStore.GitRepo.checkout(Repo, Notebook)

      {:ok, notes} = GitStore.load(Repo, Notebook, :notes, prefix: "notebook-ada")

  See the guide [Syncing two devices](syncing-two-devices.md).

  A repository already there is not cloned again: `git_repo` is written to
  it. If its directory was removed or renamed, it is cloned again.

  Raises `ArgumentError` without an `"origin"` remote, or when `repo_layout` is
  not a repo.
  """
  @spec checkout(t(), module(), module(), [opt()]) :: {:ok, t()} | {:error, error()}
  def checkout(%__MODULE__{} = git_repo, repo, repo_layout, opts \\ []) do
    {timeout, egit_opts} = opts!(opts)
    origin = Map.get(git_repo.remotes, @origin) || raise ArgumentError, "no origin remote"

    path =
      repo
      |> adapter_meta()
      |> Adapter.repository(prefix(repo_layout, origin))
      |> Map.fetch!(:path)

    Worker.run(
      fn ->
        with :ok <- clone(origin, path, egit_opts),
             :ok <- write(%{git_repo | path: path}) do
          read(path)
        end
      end,
      timeout
    )
  end

  @doc """
  The prefix `checkout/4` clones `origin` as, for `repo_layout`:
  `<repo name>-<id>`, from the last segment of origin's path, without
  `.git`: that segment as is when it is already `<repo name>-<id>`, else
  `<repo name>-<segment>`.

      prefix(Voyage, URI.new!("https://host/git/voyage-1"))  #=> "voyage-1"
      prefix(Voyage, URI.new!("https://host/repos/1.git"))   #=> "voyage-1"
  """
  @spec prefix(module(), URI.t()) :: String.t()
  def prefix(repo_layout, %URI{} = origin) do
    Schema.repo!(repo_layout)

    name = repo_layout.__git_schema__(:name)

    segment =
      (origin.path || "") |> String.trim_trailing("/") |> Path.basename() |> Path.rootname(".git")

    if String.starts_with?(segment, name <> "-"), do: segment, else: "#{name}-#{segment}"
  end

  defp clone(origin, path, egit_opts) do
    if GitDir.settled?(path) do
      :ok
    else
      case Worker.clone(URI.to_string(origin), path, egit_opts) do
        # Another checkout started one meanwhile.
        {:error, :already_open} -> clone(origin, path, egit_opts)
        result -> result
      end
    end
  end

  @doc """
  Pushes the current branch to `remote`: the one the branch tracks when
  `nil`, else `"origin"`. Refused by the server: `{:error, {:rejected, refs,
  messages}}`, see [A refused push](#module-a-refused-push).

  First, the content of the LFS pointers that the pushed commits refer to
  and the server lacks is uploaded (see `GitStore.LFS`): a failed
  upload is `{:error, {:lfs_upload, oid, reason}}`, and nothing is pushed.
  """
  @spec push(t(), String.t() | nil, [opt()]) :: :ok | {:error, error()}
  def push(git_repo, remote \\ nil, opts \\ [])

  def push(%__MODULE__{path: nil}, _remote, _opts), do: {:error, :not_checked_out}

  def push(%__MODULE__{path: path} = git_repo, remote, opts) do
    {timeout, egit_opts} = opts!(opts)
    lfs_opts = [headers: opts[:headers] || [], lfs_transfer: opts[:lfs_transfer]]

    with {:ok, branch} <- current_branch(path),
         {:ok, remote} <- remote(git_repo, branch, remote) do
      url = URI.to_string(Map.fetch!(git_repo.remotes, remote))

      Worker.run(
        fn ->
          with {:ok, repo} <- Egit.open(path),
               :ok <- GitStore.LFS.upload(repo, path, url, branch, remote, lfs_opts) do
            Worker.network(repo, :push, [remote, ["refs/heads/#{branch}"], egit_opts])
          end
        end,
        timeout
      )
    end
  end

  @doc """
  Fetches `remote` (as `push/3` chooses it), then fast-forwards the current
  branch to the remote's: see [Pull](#module-pull). A branch the remote
  does not have is `{:error, {:no_remote, branch}}`; a conflicting merge
  `{:error, {:conflict, paths}}`, the working tree left as it was.
  """
  @spec pull(t(), String.t() | nil, [opt()]) :: :ok | {:error, error()}
  def pull(git_repo, remote \\ nil, opts \\ [])

  def pull(%__MODULE__{path: nil}, _remote, _opts), do: {:error, :not_checked_out}

  def pull(%__MODULE__{path: path} = git_repo, remote, opts) do
    {timeout, egit_opts} = opts!(opts)

    with {:ok, branch} <- current_branch(path),
         {:ok, remote} <- remote(git_repo, branch, remote) do
      Worker.run(
        fn ->
          with {:ok, repo} <- Egit.open(path),
               :ok <- Worker.network(repo, :fetch, [remote, egit_opts]) do
            fast_forward(repo, "refs/remotes/#{remote}/#{branch}")
          end
        end,
        timeout
      )
    end
  end

  defp fast_forward(repo, ref) do
    with {:ok, oid} <- rev_parse(repo, ref) do
      case Egit.run(repo, :merge, [oid]) do
        {:ok, {:ok, :up_to_date}} ->
          :ok

        # egit moves HEAD, not the index nor the working tree.
        {:ok, {:ok, :fast_forward}} ->
          git_ok(repo, :reset, [:hard])

        {:ok, {:ok, :merged}} ->
          with :ok <- git_ok(repo, :reset, [:hard]), do: {:error, :diverged}

        {:ok, {:conflict, paths}} ->
          with :ok <- git_ok(repo, :reset, [:hard]), do: {:error, {:conflict, paths}}

        other ->
          error(other)
      end
    end
  end

  defp rev_parse(repo, "refs/remotes/" <> branch = ref) do
    case git(repo, :rev_parse, [ref]) do
      {:ok, oid} -> {:ok, oid}
      {:error, _reason} -> {:error, {:no_remote, branch}}
    end
  end

  @doc """
  Adds the remote `name` at `uri`: to the struct, and to `.git/config` once
  checked out. `{:error, {:exists, name}}` if there is one already.
  """
  @spec add_remote(t(), String.t(), URI.t() | String.t()) :: {:ok, t()} | {:error, error()}
  def add_remote(%__MODULE__{} = git_repo, name, uri) when is_binary(name) do
    uri = if is_binary(uri), do: uri(uri), else: uri

    if Map.has_key?(git_repo.remotes, name) do
      {:error, {:exists, name}}
    else
      with :ok <- on_disk(git_repo, :remote_add, [name, URI.to_string(uri)]) do
        {:ok, %{git_repo | remotes: Map.put(git_repo.remotes, name, uri)}}
      end
    end
  end

  @doc """
  Removes the remote `name`: from the struct, and from `.git/config` once
  checked out. Branches tracking it no longer track any remote.
  `{:error, {:not_found, name}}` if there is none.
  """
  @spec del_remote(t(), String.t()) :: {:ok, t()} | {:error, error()}
  def del_remote(%__MODULE__{} = git_repo, name) when is_binary(name) do
    if Map.has_key?(git_repo.remotes, name) do
      with :ok <- on_disk(git_repo, :remote_delete, [name]) do
        branches =
          for {branch, remote} <- git_repo.branches,
              remote != name,
              into: %{},
              do: {branch, remote}

        {:ok, %{git_repo | remotes: Map.delete(git_repo.remotes, name), branches: branches}}
      end
    else
      {:error, {:not_found, name}}
    end
  end

  defp on_disk(%__MODULE__{path: nil}, _fun, _args), do: :ok

  defp on_disk(%__MODULE__{path: path}, fun, args) do
    with {:ok, repo} <- Egit.open(path), do: git_ok(repo, fun, args)
  end

  @doc """
  The branch checked out in the working tree at `path`: `{:error, :detached}`
  if HEAD is not a branch.
  """
  @spec current_branch(Path.t()) :: {:ok, String.t()} | {:error, error()}
  def current_branch(path) do
    case File.read(Path.join([path, ".git", "HEAD"])) do
      {:ok, "ref: refs/heads/" <> branch} -> {:ok, String.trim_trailing(branch)}
      {:ok, _sha} -> {:error, :detached}
      {:error, reason} -> {:error, reason}
    end
  end

  defp remote(git_repo, branch, nil) do
    remote(git_repo, branch, Map.get(git_repo.branches, branch, @origin))
  end

  defp remote(git_repo, _branch, remote) do
    if Map.has_key?(git_repo.remotes, remote),
      do: {:ok, remote},
      else: {:error, {:not_found, remote}}
  end

  defp opts!(opts) do
    opts =
      Keyword.validate!(opts,
        timeout: @timeout,
        credentials: nil,
        headers: [],
        lfs_transfer: nil,
        progress: nil
      )

    egit_opts =
      opts
      |> Keyword.take([:credentials, :headers, :progress])
      |> Enum.reject(fn {_key, value} -> value in [nil, []] end)
      |> Map.new()

    {opts[:timeout], egit_opts}
  end

  # egit returns some errors rather than raising them.
  defp git(repo, fun, args) do
    case Egit.run(repo, fun, args) do
      {:ok, {:ok, value}} -> {:ok, value}
      {:ok, {:error, reason}} -> {:error, {:git, reason}}
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, reason}
    end
  end

  defp git_ok(repo, fun, args) do
    case git(repo, fun, args) do
      {:ok, _value} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp error({:ok, {:error, reason}}), do: {:error, {:git, reason}}
  defp error({:error, reason}), do: {:error, reason}
  defp error(other), do: {:error, {:git, other}}

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end
end
