defmodule GitStore.GitRepo do
  @moduledoc """
  The state of a git repository a document references (see
  `GitStore.Reference`): its remotes, the remote each branch tracks, and its
  working tree, once checked out.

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

  Every function returns once git is done. The git operations run in tasks
  of `GitStore.GitRepo.Worker`, so egit's messages never reach the caller.
  Options of the network operations (`checkout/4`, `push/3`, `pull/3`):

    * `:timeout` - in ms, defaults to `60_000`: the operation is stopped, and
      the result is `{:error, :timeout}`
    * `:credentials` - egit's, see `Egit`
    * `:headers` - extra HTTP headers, `["Name: value"]`, sent on every
      request of the operation: `["Authorization: Bearer " <> token]` for a
      server that takes a bearer token. They authenticate the LFS transfer
      too.
    * `:lfs_transfer` - how `push/3` uploads LFS objects, a
      `GitStore.LFS.Transfer` (see there)

  egit's `:deferred` (the host was unreachable while the app was in the
  background) is `{:error, :deferred}`: egit runs the operation again when
  the app is active, but nobody waits for it then.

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

  ## Branches

  Besides the current branch, a repository may keep others, e.g. a writer's
  own branch next to `main`. `create_branch/3` makes one at a commit,
  `checkout_branch/2` switches the working tree to it, `push_branch/4`
  pushes it by name, forced with `force: true`, and `fetch_ref/4` fetches a
  remote and returns where one of its branches is. Branches are local
  operations, except the last two, which take the network options above.

  ## Cherry-picks and trailers

  `cherry_pick/3` applies a commit onto the current branch and commits it
  with the commit's author (and its time), this repository's signature as
  committer, and the commit's message with trailers added (`with_trailers/2`).
  A conflict is `{:error, {:conflict, paths}}`, the working tree left as it
  was.

  Trailers are `Key: value` lines in the last paragraph of a message, as
  `git interpret-trailers` writes them: `trailers/1` reads them,
  `with_trailers/2` adds some.

  `rebuild/3` rebuilds the current branch on another commit: of its commits
  since they diverged, oldest first, those a predicate says are already
  there are dropped, the others cherry-picked, then the branch moved. At the
  first conflict the branch is left as it was.

  ## Packs

  Without a git server both ends reach, commits travel as a pack file.
  `pack/3` writes the objects from what the receiver has up to a commit;
  `unpack/3` indexes such a pack into the receiver and sets a ref to the
  commit sent, as a fetch would (e.g. `refs/remotes/peer/<writer>/main`).
  The pack file itself is the caller's to send and delete.

  ## Config, empty commits and history

  `get_config/2`, `put_config/3` and `delete_config/2` read and write any
  key of the repository's `.git/config` (`"gitstore.consensus.holder"` is
  the `holder` of `[gitstore "consensus"]`). `commit_empty/3` commits a
  message alone on the current branch, and `log/2` walks a branch's commits
  with their messages, newest first.
  """
  import GitStore.Utils

  alias GitStore.Adapter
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

  @type error ::
          :timeout
          | :deferred
          | :not_checked_out
          | :detached
          | :diverged
          | {:conflict, [String.t()]}
          | {:conflict, sha(), [String.t()], left :: [sha()]}
          | {:exists, String.t()}
          | {:not_found, String.t()}
          | {:no_remote, String.t()}
          | {:rejected, [{ref :: String.t(), reason :: String.t()}], messages :: [String.t()]}
          | term()

  @typedoc "A full hex commit id."
  @type sha :: String.t()

  @typedoc ~S(A commit message trailer, `{"GitStore-Epoch", "3"}`.)
  @type trailer :: {key :: String.t(), value :: String.t()}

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

  A repository already there is not cloned again: `git_repo` is written to
  it. Raises `ArgumentError` without an `"origin"` remote, or when
  `repo_layout` is not a repo.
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
    if File.dir?(Path.join(path, ".git")) do
      :ok
    else
      with {:ok, _repo} <- Worker.clone(URI.to_string(origin), path, egit_opts), do: :ok
    end
  end

  @doc """
  Pushes the current branch to `remote`: the one the branch tracks when
  `nil`, else `"origin"`. Refused by the server: `{:error, {:rejected, refs,
  messages}}`, see [A refused push](#module-a-refused-push).

  First, the content of the LFS pointers that the pushed commits refer to
  and the server lacks is uploaded (`GitStore.LFS.upload/6`): a failed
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
  Creates the local branch `branch` at `from`, a commit id or a ref (`"main"`,
  `"refs/remotes/origin/main"`), without checking it out.
  `{:error, {:exists, branch}}` if there is one already.
  """
  @spec create_branch(t(), String.t(), String.t()) :: :ok | {:error, error()}
  def create_branch(%__MODULE__{} = git_repo, branch, from) when is_binary(branch) do
    with_repo(git_repo, fn repo ->
      ref = "refs/heads/#{branch}"

      with :ok <- absent(repo, ref, branch),
           {:ok, sha} <- commit_of(repo, from) do
        git_ok(repo, :ref_set, [ref, sha, false])
      end
    end)
  end

  defp absent(repo, ref, name) do
    case git(repo, :rev_parse, [ref]) do
      {:ok, _sha} -> {:error, {:exists, name}}
      {:error, _reason} -> :ok
    end
  end

  defp commit_of(repo, rev) do
    case git(repo, :rev_parse, ["#{rev}^{commit}"]) do
      {:ok, sha} -> {:ok, sha}
      {:error, _reason} -> {:error, {:not_found, rev}}
    end
  end

  @doc """
  The commit `rev` names (a commit id, a branch, a ref), as a full id.
  `{:error, {:not_found, rev}}` if none.
  """
  @spec resolve(t(), String.t()) :: {:ok, sha()} | {:error, error()}
  def resolve(%__MODULE__{} = git_repo, rev) when is_binary(rev),
    do: with_repo(git_repo, &commit_of(&1, rev))

  @doc """
  Moves the local branch `branch` to `rev`, created if absent, whatever it
  pointed at: forced, as `git branch -f`. When `branch` is the one checked
  out, the index and working tree are reset to it too, as `git reset
  --hard`: changes not committed are lost.
  """
  @spec reset_branch(t(), String.t(), String.t()) :: :ok | {:error, error()}
  def reset_branch(%__MODULE__{path: path} = git_repo, branch, rev) when is_binary(branch) do
    with_repo(git_repo, fn repo ->
      with {:ok, sha} <- commit_of(repo, rev) do
        case current_branch(path) do
          {:ok, ^branch} -> git_ok(repo, :reset, [:hard, sha])
          _other -> git_ok(repo, :ref_set, ["refs/heads/#{branch}", sha, true])
        end
      end
    end)
  end

  @doc """
  Adds a linked worktree at `path` with the local branch `branch` checked
  out, as `git worktree add <path> <branch>`: a working tree of its own,
  read and written as a repository (`GitStore.Adapter`), its commits going
  to `branch`. `path` must not exist, or be empty; `branch` must exist and
  not be checked out elsewhere.
  """
  @spec add_worktree(t(), String.t(), Path.t()) :: :ok | {:error, error()}
  def add_worktree(%__MODULE__{} = git_repo, branch, path) when is_binary(branch) do
    name = String.replace(branch, ~r/[^A-Za-z0-9._-]/, "-")
    with_repo(git_repo, &git_ok(&1, :worktree_add, [name, path, branch]))
  end

  @doc """
  Checks out the local branch `branch`: the working tree and HEAD move to
  it. Changes not committed that the switch would overwrite make it fail,
  leaving everything as it was. `{:error, {:not_found, branch}}` if there
  is no such branch.
  """
  @spec checkout_branch(t(), String.t()) :: :ok | {:error, error()}
  def checkout_branch(%__MODULE__{} = git_repo, branch) when is_binary(branch) do
    with_repo(git_repo, fn repo ->
      with {:ok, _sha} <- local_branch(repo, branch) do
        git_ok(repo, :checkout, ["refs/heads/#{branch}", []])
      end
    end)
  end

  defp local_branch(repo, branch) do
    case git(repo, :rev_parse, ["refs/heads/#{branch}"]) do
      {:ok, sha} -> {:ok, sha}
      {:error, _reason} -> {:error, {:not_found, branch}}
    end
  end

  @doc """
  Pushes the local branch `branch` to the branch of the same name on
  `remote` (as `push/3` chooses it when `nil`), checked out or not, its LFS
  content first as `push/3` does.

  With `force: true`, the remote branch is replaced even when the push is
  not a fast-forward (a `+` refspec): a writer's branch rebuilt with
  `rebuild/3`. Takes `push/3`'s other options.
  """
  @spec push_branch(t(), String.t(), String.t() | nil, [opt() | {:force, boolean()}]) ::
          :ok | {:error, error()}
  def push_branch(git_repo, branch, remote \\ nil, opts \\ [])

  def push_branch(%__MODULE__{path: nil}, _branch, _remote, _opts),
    do: {:error, :not_checked_out}

  def push_branch(%__MODULE__{path: path} = git_repo, branch, remote, opts)
      when is_binary(branch) do
    {force, opts} = Keyword.pop(opts, :force, false)
    {timeout, egit_opts} = opts!(opts)
    lfs_opts = [headers: opts[:headers] || [], lfs_transfer: opts[:lfs_transfer]]
    refspec = if(force, do: "+", else: "") <> "refs/heads/#{branch}:refs/heads/#{branch}"

    with {:ok, remote} <- remote(git_repo, branch, remote) do
      url = URI.to_string(Map.fetch!(git_repo.remotes, remote))

      Worker.run(
        fn ->
          with {:ok, repo} <- Egit.open(path),
               {:ok, _sha} <- local_branch(repo, branch),
               :ok <- GitStore.LFS.upload(repo, path, url, branch, remote, lfs_opts) do
            Worker.network(repo, :push, [remote, [refspec], egit_opts])
          end
        end,
        timeout
      )
    end
  end

  @doc """
  Fetches `remote` (`"origin"` when `nil`), then returns the commit its
  branch `branch` is at, from its remote-tracking ref
  `refs/remotes/<remote>/<branch>`. The remote's configured refspecs are
  fetched, which for a cloned remote is all its branches. A branch the
  remote does not have is `{:error, {:no_remote, "<remote>/<branch>"}}`.
  Takes the network options.
  """
  @spec fetch_ref(t(), String.t() | nil, String.t(), [opt()]) :: {:ok, sha()} | {:error, error()}
  def fetch_ref(git_repo, remote, branch, opts \\ [])

  def fetch_ref(%__MODULE__{path: nil}, _remote, _branch, _opts), do: {:error, :not_checked_out}

  def fetch_ref(%__MODULE__{path: path} = git_repo, remote, branch, opts)
      when is_binary(branch) do
    {timeout, egit_opts} = opts!(opts)

    with {:ok, remote} <- remote(git_repo, branch, remote || @origin) do
      Worker.run(
        fn ->
          with {:ok, repo} <- Egit.open(path),
               :ok <- Worker.network(repo, :fetch, [remote, egit_opts]) do
            rev_parse(repo, "refs/remotes/#{remote}/#{branch}")
          end
        end,
        timeout
      )
    end
  end

  @doc """
  Applies the commit `sha` onto the current branch and commits it: its
  author and author time kept, this repository's signature
  (`user.name`, `user.email`) as committer, its message with `trailers`
  added (`with_trailers/2`). Returns the new commit, or `{:ok, nil}` when
  the commit changes nothing there (already applied).

  A conflict is `{:error, {:conflict, paths}}`: the working tree, the index
  and the branch are left as they were.
  """
  @spec cherry_pick(t(), sha(), [trailer()]) :: {:ok, sha() | nil} | {:error, error()}
  def cherry_pick(%__MODULE__{} = git_repo, sha, trailers \\ []) when is_list(trailers) do
    with_repo(git_repo, fn repo -> pick(repo, sha, trailers) end)
  end

  defp pick(repo, sha, trailers) do
    with {:ok, author, message} <- author(repo, sha) do
      case Egit.run(repo, :cherry_pick, [sha]) do
        {:ok, :ok} ->
          git(repo, :commit, [with_trailers(message, trailers), [author: author]])

        {:ok, {:conflict, paths}} ->
          with :ok <- git_ok(repo, :reset, [:hard, "HEAD"]), do: {:error, {:conflict, paths}}

        other ->
          error(other)
      end
    end
  end

  # The author, with the author's time from the raw header: commit_lookup's
  # time is the committer's, which differs for a commit already picked once.
  @author ~r/^author (.*) <(.*)> (-?\d+) ([+-])(\d\d)(\d\d)$/m

  defp author(repo, sha) do
    with {:ok, %{header: header, message: message}} <-
           Egit.run(repo, :commit_lookup, [sha, [:header, :message]]),
         [name, email, time, sign, hours, minutes] <-
           Regex.run(@author, header, capture: :all_but_first) do
      offset = String.to_integer(hours) * 3600 + String.to_integer(minutes) * 60
      offset = if sign == "-", do: -offset, else: offset
      {:ok, {name, email, String.to_integer(time), offset}, message}
    else
      _error -> {:error, {:not_found, sha}}
    end
  end

  @doc """
  The commit `sha`: its `author` (as `commit/3` of egit takes it, with its
  time), its `message` and its `parents`, oldest first.
  """
  @spec commit_info(t(), String.t()) ::
          {:ok, %{author: tuple(), message: String.t(), parents: [sha()]}} | {:error, error()}
  def commit_info(%__MODULE__{} = git_repo, sha) do
    with_repo(git_repo, fn repo ->
      with {:ok, sha} <- commit_of(repo, sha),
           {:ok, author, message} <- author(repo, sha),
           {:ok, %{header: header}} <- Egit.run(repo, :commit_lookup, [sha, [:header]]) do
        parents =
          for [parent] <-
                Regex.scan(~r/^parent ([0-9a-f]{40})$/m, header, capture: :all_but_first),
              do: parent

        {:ok, %{author: author, message: message, parents: parents}}
      end
    end)
  end

  @doc """
  The files changed from `from` to `to` (commits), each `{path, :added |
  :modified | :deleted}`, sorted by path.
  """
  @spec changes(t(), String.t(), String.t()) ::
          {:ok, [{Path.t(), :added | :modified | :deleted}]} | {:error, error()}
  def changes(%__MODULE__{} = git_repo, from, to) do
    with_repo(git_repo, fn repo ->
      case Egit.run(repo, :diff, [from, to]) do
        {:ok, diffs} when is_list(diffs) ->
          {:ok,
           diffs
           |> Enum.map(fn {path, status, _code, _similarity} -> {path, change(status)} end)
           |> Enum.sort()}

        other ->
          error(other)
      end
    end)
  end

  defp change("added"), do: :added
  defp change("deleted"), do: :deleted
  defp change(_modified), do: :modified

  @doc "The content of the file `path` at the commit `rev`: `{:error, {:not_found, path}}` if none."
  @spec read_file(t(), String.t(), Path.t()) :: {:ok, binary()} | {:error, error()}
  def read_file(%__MODULE__{} = git_repo, rev, path) do
    with_repo(git_repo, fn repo ->
      case Egit.run(repo, :cat_file, ["#{rev}:#{path}"]) do
        {:ok, %{data: data, type: "blob"}} -> {:ok, data}
        {:ok, %{data: data}} when is_binary(data) -> {:ok, data}
        _other -> {:error, {:not_found, path}}
      end
    end)
  end

  @doc """
  The commits of `tip` that `onto` does not have, oldest first: those a
  rebuild of `tip` on `onto` would replay (`rebuild/3`).
  """
  @spec commits(t(), String.t(), String.t()) :: {:ok, [sha()]} | {:error, error()}
  def commits(%__MODULE__{} = git_repo, onto, tip) do
    with_repo(git_repo, fn repo ->
      with {:ok, tip} <- commit_of(repo, tip),
           {:ok, onto} <- commit_of(repo, onto),
           do: since(repo, tip, onto)
    end)
  end

  @doc """
  Commits `files` on the current branch: each `{path, content}` written,
  or `{path, :delete}` removed, in the working tree and the index, with
  `message` and, as `cherry_pick/3` keeps it, `author` (`commit_info/2`).
  Returns the new commit, `nil` when nothing changed.
  """
  @spec commit_files(t(), [{Path.t(), binary() | :delete}], String.t(), tuple()) ::
          {:ok, sha() | nil} | {:error, error()}
  def commit_files(%__MODULE__{path: path} = git_repo, files, message, author) do
    with_repo(git_repo, fn repo ->
      files
      |> each(fn
        {rel, :delete} ->
          File.rm(Path.join(path, rel))
          git_ok(repo, :remove, [rel])

        {rel, content} ->
          file = Path.join(path, rel)
          File.mkdir_p!(Path.dirname(file))
          File.write!(file, content)
          git_ok(repo, :add, [[rel]])
      end)
      |> case do
        :ok -> git(repo, :commit, [message, [author: author]])
        error -> error
      end
    end)
  end

  @doc """
  Rebuilds the current branch on `onto`, a commit id or a ref: its commits
  since it diverged from `onto`, oldest first, are dropped when
  `drop?.(sha)` is true (already in `onto`, e.g. integrated), and
  cherry-picked onto `onto` otherwise, keeping their messages and authors;
  then the branch is moved there. Returns the branch's new commit.

  At the first commit that conflicts, the branch, index and working tree
  are left as they were, and the result is `{:error, {:conflict, sha,
  paths, left}}`: the commit, its paths, and the commits not rebuilt, that
  one first. A commit that changes nothing on `onto` is dropped too.

  `trailers.(sha)` gives the trailers added to each commit replayed (none
  by default), e.g. one keeping its original id.
  """
  @spec rebuild(t(), String.t(), (sha() -> boolean()), (sha() -> [trailer()])) ::
          {:ok, sha()} | {:error, error()}
  def rebuild(%__MODULE__{} = git_repo, onto, drop?, trailers \\ fn _sha -> [] end)
      when is_function(drop?, 1) and is_function(trailers, 1) do
    with_repo(git_repo, fn repo ->
      with {:ok, _branch} <- current_branch(git_repo.path),
           {:ok, tip} <- commit_of(repo, "HEAD"),
           {:ok, onto} <- commit_of(repo, onto),
           {:ok, commits} <- since(repo, tip, onto),
           :ok <- git_ok(repo, :reset, [:hard, onto]) do
        commits |> Enum.reject(drop?) |> replay(repo, tip, trailers)
      end
    end)
  end

  # The commits of tip not in onto, oldest first.
  defp since(repo, tip, onto) do
    case Egit.run(repo, :rev_list, [[tip, "^" <> onto], [:topo_order, :reverse]]) do
      {:ok, commits} when is_list(commits) -> {:ok, commits}
      other -> error(other)
    end
  end

  defp replay(commits, repo, tip, trailers) do
    commits
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {sha, i}, :ok ->
      case pick(repo, sha, trailers.(sha)) do
        {:ok, _new} ->
          {:cont, :ok}

        {:error, {:conflict, paths}} ->
          {:halt, restore(repo, tip, {:conflict, sha, paths, Enum.drop(commits, i)})}

        {:error, reason} ->
          {:halt, restore(repo, tip, reason)}
      end
    end)
    |> case do
      :ok -> commit_of(repo, "HEAD")
      error -> error
    end
  end

  defp restore(repo, tip, reason) do
    with :ok <- git_ok(repo, :reset, [:hard, tip]), do: {:error, reason}
  end

  @trailer ~r/^([A-Za-z0-9][A-Za-z0-9-]*):[ \t]*(.*)$/

  @doc """
  The trailers of a commit message: the `Key: value` lines of its last
  paragraph, when every line of it is one and it is not the only one (a
  subject is never trailers). In order, repeats kept.

      trailers("Integrate\\n\\nGitStore-Epoch: 3\\n")  #=> [{"GitStore-Epoch", "3"}]
  """
  @spec trailers(String.t()) :: [trailer()]
  def trailers(message) when is_binary(message) do
    case message |> String.trim() |> String.split(~r/\n[ \t]*\n/) do
      [_subject] ->
        []

      paragraphs ->
        lines = paragraphs |> List.last() |> String.split("\n")
        matches = Enum.map(lines, &Regex.run(@trailer, &1, capture: :all_but_first))

        if Enum.all?(matches),
          do: Enum.map(matches, fn [key, value] -> {key, String.trim_trailing(value)} end),
          else: []
    end
  end

  @doc """
  `message` with `trailers` added: after its trailers if it has some, else
  in a paragraph of their own. No trailers leaves it as it is.

      with_trailers("Integrate\\n", [{"GitStore-Epoch", "3"}])
      #=> "Integrate\\n\\nGitStore-Epoch: 3\\n"
  """
  @spec with_trailers(String.t(), [trailer()]) :: String.t()
  def with_trailers(message, []) when is_binary(message), do: message

  def with_trailers(message, trailers) when is_binary(message) do
    lines = Enum.map_join(trailers, fn {key, value} -> "#{key}: #{value}\n" end)
    separator = if trailers(message) == [], do: "\n\n", else: "\n"
    String.trim_trailing(message) <> separator <> lines
  end

  @doc """
  Writes to the file `path` a pack of the objects from `have` up to `want`:
  what a receiver whose branch is at `have` lacks to have `want`. `have` is
  a commit id, a list of them, or `nil` for everything up to `want`; a
  `have` this repository does not know is ignored. `want` is a commit id or
  a ref. Returns the number of objects packed.
  """
  @spec pack(t(), {sha() | [sha()] | nil, String.t()}, Path.t()) ::
          {:ok, %{objects: non_neg_integer()}} | {:error, error()}
  def pack(%__MODULE__{} = git_repo, {have, want}, path) do
    with_repo(git_repo, fn repo ->
      with {:ok, want} <- commit_of(repo, want) do
        git(repo, :pack_build, [[want], List.wrap(have), path])
      end
    end)
  end

  @doc """
  Indexes the pack file at `path` (from `pack/3`) into this repository, then
  points `ref`, a full name, at the commit `sha` it was sent for, replacing
  what `ref` pointed at: `refs/remotes/peer/<writer>/main`. Neither the
  current branch nor the working tree changes. A corrupt pack is an error
  and leaves nothing behind; the file at `path` is left as it is.
  """
  @spec unpack(t(), Path.t(), {String.t(), sha()}) ::
          {:ok, %{objects: non_neg_integer()}} | {:error, error()}
  def unpack(%__MODULE__{} = git_repo, path, {ref, sha}) when is_binary(ref) do
    with_repo(git_repo, fn repo ->
      with {:ok, %{objects: objects}} <- git(repo, :pack_index, [path]),
           :ok <- git_ok(repo, :ref_set, [ref, sha, true]) do
        {:ok, %{objects: objects}}
      end
    end)
  end

  @doc """
  The value of `key` in the repository's config, `{:ok, nil}` when it is not
  set. The repository's own `.git/config` comes first, then the user's and
  the system's.
  """
  @spec get_config(t(), String.t()) :: {:ok, String.t() | nil} | {:error, error()}
  def get_config(%__MODULE__{} = git_repo, key) when is_binary(key) do
    with_repo(git_repo, fn repo ->
      case git(repo, :config_get, [key]) do
        {:ok, value} -> {:ok, value}
        {:error, {:git, :not_found}} -> {:ok, nil}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc "Sets `key` to `value`, not empty, in the repository's `.git/config`."
  @spec put_config(t(), String.t(), String.t()) :: :ok | {:error, error()}
  def put_config(%__MODULE__{} = git_repo, key, value)
      when is_binary(key) and is_binary(value) and value != "" do
    with_repo(git_repo, &git_ok(&1, :config_set, [key, value]))
  end

  @doc "Removes `key` from the repository's `.git/config`: `:ok` if it was not set."
  @spec delete_config(t(), String.t()) :: :ok | {:error, error()}
  def delete_config(%__MODULE__{} = git_repo, key) when is_binary(key) do
    with_repo(git_repo, fn repo ->
      case git(repo, :config_delete, [key]) do
        {:ok, _} -> :ok
        {:error, {:git, :not_found}} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc """
  Commits `message` on the current branch with nothing else: the tree of
  its last commit, as `git commit --allow-empty`. Returns the new commit.

  Whatever is staged goes into the commit too: do not call it while an
  `GitStore.Adapter` transaction writes this repository. Options:

    * `:author` - `{name, email}`, author and committer; the repository's
      signature (`user.name`, `user.email`) by default
  """
  @spec commit_empty(t(), String.t(), [{:author, {String.t(), String.t()}}]) ::
          {:ok, sha()} | {:error, error()}
  def commit_empty(%__MODULE__{} = git_repo, message, opts \\ []) when is_binary(message) do
    signature =
      case Keyword.validate!(opts, author: nil)[:author] do
        nil ->
          []

        {name, email} = author when is_binary(name) and is_binary(email) ->
          [author: author, committer: author]
      end

    with_repo(git_repo, &git(&1, :commit, [message, [{:allow_empty, true} | signature]]))
  end

  @doc """
  The commits of `rev` (a commit id or a ref), newest first, each as `{sha,
  message}`: a lazy stream, which reads a message only when it is reached.
  `{:ok, []}` for an unborn branch.

  The stream reads the repository when it is run: run it before the
  history moves.
  """
  @spec log(t(), String.t()) :: {:ok, Enumerable.t({sha(), String.t()})} | {:error, error()}
  def log(%__MODULE__{} = git_repo, rev) when is_binary(rev) do
    with_repo(git_repo, fn repo ->
      with {:ok, tip} <- commit_of(repo, rev),
           {:ok, commits} <- history(repo, tip) do
        {:ok, Stream.map(commits, &{&1, message!(repo, &1)})}
      else
        {:error, {:not_found, ^rev}} = error ->
          if unborn?(git_repo.path, repo, rev), do: {:ok, []}, else: error

        error ->
          error
      end
    end)
  end

  defp history(repo, tip) do
    case Egit.run(repo, :rev_list, [[tip], [:topo_order]]) do
      {:ok, commits} when is_list(commits) -> {:ok, commits}
      other -> error(other)
    end
  end

  defp message!(repo, sha) do
    {:ok, %{message: message}} = Egit.run(repo, :commit_lookup, [sha, [:message]])
    message
  end

  # HEAD, or the branch it names, before its first commit.
  defp unborn?(path, repo, rev) do
    case current_branch(path) do
      {:ok, branch} ->
        rev in ["HEAD", branch, "refs/heads/" <> branch] and
          match?({:error, _}, git(repo, :rev_parse, ["HEAD"]))

      {:error, _reason} ->
        false
    end
  end

  defp with_repo(%__MODULE__{path: nil}, _fun), do: {:error, :not_checked_out}

  defp with_repo(%__MODULE__{path: path}, fun) do
    with {:ok, repo} <- Egit.open(path), do: fun.(repo)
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
  The branch checked out in the working tree at `path`, a checkout or a
  linked worktree: `{:error, :detached}` if HEAD is not a branch.
  """
  @spec current_branch(Path.t()) :: {:ok, String.t()} | {:error, error()}
  def current_branch(path) do
    case File.read(Path.join(git_dir(path), "HEAD")) do
      {:ok, "ref: refs/heads/" <> branch} -> {:ok, String.trim_trailing(branch)}
      {:ok, _sha} -> {:error, :detached}
      {:error, reason} -> {:error, reason}
    end
  end

  # A linked worktree's .git is a file naming its git directory.
  defp git_dir(path) do
    dot_git = Path.join(path, ".git")

    case File.read(dot_git) do
      {:ok, "gitdir: " <> dir} -> Path.expand(String.trim(dir), path)
      _dir -> dot_git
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
      Keyword.validate!(opts, timeout: @timeout, credentials: nil, headers: [], lfs_transfer: nil)

    egit_opts =
      opts
      |> Keyword.take([:credentials, :headers])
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
