defmodule GitStore.LFS do
  @moduledoc """
  The LFS side of a checked-out repository: the local cache of large
  medias, their upload before a push, their download on demand, and the
  cache's pruning. `GitStore.Media` and `GitStore.GitRepo` use it; see
  `GitStore.Media` for how medias become pointers.

  ## The cache

  Per repository, in git-lfs's layout, so that it goes with the repository
  and desktop `git lfs` reads it too:
  `.git/lfs/objects/<oid[0..1]>/<oid[2..3]>/<oid>`. An object is written to
  `.git/lfs/tmp/`, hashed while it is copied, and renamed into place: the
  cache never holds a partial or wrong object.

  An object stored by `GitStore.Media.put/6` and not uploaded yet is
  *pending*: an empty file `.git/lfs/pending/<oid>`. A push uploads it and
  clears the mark; `prune/2` never evicts it.

  ## Transfer

  The batch endpoint is the remote's URL followed by
  `/info/lfs/objects/batch`; requests carry the git `:headers`, and go
  through a `GitStore.LFS.Transfer` (`:lfs_transfer`).
  """
  alias GitStore.GitRepo
  alias GitStore.LFS.Pointer
  alias GitStore.LFS.Transfer

  @chunk 64 * 1024
  @empty_tree "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

  @type opt :: {:headers, [String.t()]} | {:lfs_transfer, Transfer.t() | nil}

  ## The cache

  @doc "Where the object `oid` is cached in the repository at `root`, there or not."
  @spec cache_path(Path.t(), String.t()) :: Path.t()
  def cache_path(root, <<a::binary-size(2), b::binary-size(2), _rest::binary>> = oid),
    do: Path.join([lfs_dir(root), "objects", a, b, oid])

  @doc """
  Copies the file `source` into the cache of the repository at `root`,
  hashing it on the way: its oid and size. Marked pending.
  """
  @spec store(Path.t(), Path.t()) :: {:ok, Pointer.t()} | {:error, File.posix()}
  def store(root, source) do
    tmp = tmp(root)

    try do
      with {:ok, %{oid: oid} = object} <- copy(source, tmp) do
        target = cache_path(root, oid)
        File.mkdir_p!(Path.dirname(target))
        File.rename!(tmp, target)
        mark_pending(root, oid)
        {:ok, object}
      end
    after
      File.rm(tmp)
    end
  end

  defp copy(source, tmp) do
    File.open!(tmp, [:write, :binary, :raw], fn file ->
      source
      |> File.stream!(@chunk)
      |> Enum.reduce({:crypto.hash_init(:sha256), 0}, fn chunk, {hash, size} ->
        :ok = IO.binwrite(file, chunk)
        {:crypto.hash_update(hash, chunk), size + byte_size(chunk)}
      end)
    end)
    |> then(fn {hash, size} -> {:ok, %{oid: hex(:crypto.hash_final(hash)), size: size}} end)
  rescue
    e in File.Error -> {:error, e.reason}
  end

  @doc "Marks `oid` used now, for `prune/2`'s least recently used order."
  @spec touch(Path.t(), String.t()) :: :ok
  def touch(root, oid) do
    _ = File.touch(cache_path(root, oid))
    :ok
  end

  @doc "The oids pending upload in the repository at `root`."
  @spec pending(Path.t()) :: [String.t()]
  def pending(root) do
    case File.ls(pending_dir(root)) do
      {:ok, oids} -> Enum.sort(oids)
      {:error, _reason} -> []
    end
  end

  defp mark_pending(root, oid) do
    File.mkdir_p!(pending_dir(root))
    File.touch!(Path.join(pending_dir(root), oid))
  end

  defp clear_pending(root, oid), do: File.rm(Path.join(pending_dir(root), oid))

  ## Upload before a push

  # The objects that the commits of `branch` not on `remote` yet add or
  # change, by their pointers: those a push of `branch` makes the remote
  # refer to. `repo` is the repository's `Egit` process.
  @doc false
  @spec unpushed(Egit.repo(), String.t(), String.t()) :: {:ok, [Pointer.t()]} | {:error, term()}
  def unpushed(repo, branch, remote) do
    local = "refs/heads/" <> branch
    tracking = "refs/remotes/#{remote}/#{branch}"

    specs =
      case Egit.run(repo, :rev_parse, [tracking]) do
        {:ok, {:ok, _oid}} -> [local, :not, tracking]
        _no_remote_branch -> [local]
      end

    with {:ok, commits} when is_list(commits) <- Egit.run(repo, :rev_list, [specs, []]) do
      pointers =
        commits
        |> Enum.flat_map(&commit_pointers(repo, &1))
        |> Enum.uniq_by(& &1.oid)

      {:ok, pointers}
    end
  end

  defp commit_pointers(repo, commit) do
    {:ok, %{parents: parents}} = Egit.run(repo, :cat_file, [commit, []])
    from = List.first(parents) || @empty_tree
    {:ok, changes} = Egit.run(repo, :diff, [from, commit])

    for {path, status, _code, _similarity} <- changes,
        status not in ["deleted", "unknown"],
        {:ok, pointer} <- [blob_pointer(repo, "#{commit}:#{path}")],
        do: pointer
  end

  defp blob_pointer(repo, rev) do
    with {:ok, {:ok, size}} <- Egit.run(repo, :cat_file, [rev, [:size]]),
         true <- Pointer.candidate?(size),
         {:ok, %{type: :blob, data: data}} <- Egit.run(repo, :cat_file, [rev, []]) do
      Pointer.parse(data)
    else
      _not_a_pointer -> :error
    end
  end

  # Uploads what a push of `branch` to `remote` (whose URL is `url`) will
  # refer to and the server lacks: the batch API says which, each goes to the
  # `href` it gives. Their pending marks are cleared. An object the server
  # lacks and the cache does not have, or a failed upload, is an error: the
  # push must not happen. For `GitStore.GitRepo.push/3`.
  @doc false
  @spec upload(Egit.repo(), Path.t(), String.t(), String.t(), String.t(), [opt()]) ::
          :ok | {:error, term()}
  def upload(repo, root, url, branch, remote, opts) do
    with {:ok, pointers} <- unpushed(repo, branch, remote) do
      send_objects(root, url, pointers, opts)
    end
  end

  defp send_objects(_root, _url, [], _opts), do: :ok

  defp send_objects(root, url, pointers, opts) do
    {module, config} = Transfer.resolve(opts[:lfs_transfer])

    with {:ok, objects} <-
           module.batch(config, batch_url(url), :upload, pointers, opts[:headers] || []),
         :ok <- each_upload(module, config, root, objects) do
      Enum.each(pointers, &clear_pending(root, &1.oid))
    end
  end

  defp each_upload(module, config, root, objects) do
    Enum.reduce_while(objects, :ok, fn object, :ok ->
      case upload_object(module, config, root, object) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:lfs_upload, object["oid"], reason}}}
      end
    end)
  end

  defp upload_object(_module, _config, _root, %{"error" => error}), do: {:error, error}

  defp upload_object(module, config, root, %{"oid" => oid, "actions" => %{"upload" => action}}) do
    path = cache_path(root, oid)
    if File.regular?(path), do: module.upload(config, action, path), else: {:error, :not_cached}
  end

  # The server has it already.
  defp upload_object(_module, _config, _root, _object), do: :ok

  ## Download on demand

  @doc """
  Downloads the object `oid` of `size` bytes from the remote whose URL is
  `url` into the cache of the repository at `root`, through the batch API.
  It is kept only if its SHA-256 and size are right.
  """
  @spec download(Path.t(), String.t(), String.t(), non_neg_integer(), [opt()]) ::
          {:ok, Path.t()} | {:error, term()}
  def download(root, url, oid, size, opts) do
    {module, config} = Transfer.resolve(opts[:lfs_transfer])
    pointer = %{oid: oid, size: size}

    with {:ok, objects} <-
           module.batch(config, batch_url(url), :download, [pointer], opts[:headers] || []),
         {:ok, action} <- download_action(objects, oid) do
      fetch_into_cache(module, config, action, root, pointer)
    end
  end

  defp download_action(objects, oid) do
    case Enum.find(objects, &(&1["oid"] == oid)) do
      %{"actions" => %{"download" => action}} -> {:ok, action}
      %{"error" => error} -> {:error, {:lfs_download, oid, error}}
      _missing -> {:error, {:lfs_download, oid, :no_action}}
    end
  end

  defp fetch_into_cache(module, config, action, root, %{oid: oid, size: size}) do
    tmp = tmp(root)

    try do
      with :ok <- module.download(config, action, tmp),
           {:ok, %{oid: ^oid, size: ^size}} <- hash_file(tmp) do
        target = cache_path(root, oid)
        File.mkdir_p!(Path.dirname(target))
        File.rename!(tmp, target)
        {:ok, target}
      else
        {:ok, %{}} -> {:error, {:lfs_download, oid, :corrupted}}
        {:error, reason} -> {:error, {:lfs_download, oid, reason}}
      end
    after
      File.rm(tmp)
    end
  end

  defp hash_file(path) do
    {hash, size} =
      path
      |> File.stream!(@chunk)
      |> Enum.reduce({:crypto.hash_init(:sha256), 0}, fn chunk, {hash, size} ->
        {:crypto.hash_update(hash, chunk), size + byte_size(chunk)}
      end)

    {:ok, %{oid: hex(:crypto.hash_final(hash)), size: size}}
  end

  ## Pruning

  @doc """
  Evicts objects from `git_repo`'s cache, least recently used first, until
  it holds at most `keep_bytes`. Never one that is pending, nor one that the
  current branch's commits not on its remote yet refer to: their content
  would be lost. Returns the number of bytes freed. An evicted object comes
  back with `GitStore.Media.fetch/3`.
  """
  @spec prune(GitRepo.t(), non_neg_integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def prune(%GitRepo{path: nil}, _keep_bytes), do: {:error, :not_checked_out}

  def prune(%GitRepo{path: root} = git_repo, keep_bytes) do
    with {:ok, kept} <- protected(git_repo) do
      cached = cached(root)
      total = cached |> Enum.map(& &1.size) |> Enum.sum()

      {_left, freed} =
        cached
        |> Enum.reject(&MapSet.member?(kept, &1.oid))
        |> Enum.sort_by(& &1.mtime)
        |> Enum.reduce_while({total, 0}, fn object, {left, freed} ->
          if left <= keep_bytes do
            {:halt, {left, freed}}
          else
            File.rm!(object.path)
            {:cont, {left - object.size, freed + object.size}}
          end
        end)

      {:ok, freed}
    end
  end

  defp protected(%GitRepo{path: root} = git_repo) do
    pending = MapSet.new(pending(root))

    with {:ok, branch} <- GitRepo.current_branch(root),
         {:ok, repo} <- Egit.open(root) do
      try do
        remote = Map.get(git_repo.branches, branch, "origin")

        with {:ok, pointers} <- unpushed(repo, branch, remote),
             do: {:ok, Enum.into(pointers, pending, & &1.oid)}
      after
        Egit.close(repo)
      end
    else
      # A detached HEAD: only what is pending is kept.
      {:error, :detached} -> {:ok, pending}
      error -> error
    end
  end

  defp cached(root) do
    root
    |> lfs_dir()
    |> Path.join("objects/*/*/*")
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      case File.stat(path, time: :posix) do
        {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} ->
          [%{oid: Path.basename(path), path: path, size: size, mtime: mtime}]

        _other ->
          []
      end
    end)
  end

  ## Helpers

  @doc false
  def batch_url(url), do: String.trim_trailing(url, "/") <> "/info/lfs/objects/batch"

  defp lfs_dir(root), do: Path.join([root, ".git", "lfs"])
  defp pending_dir(root), do: Path.join(lfs_dir(root), "pending")

  defp tmp(root) do
    dir = Path.join(lfs_dir(root), "tmp")
    File.mkdir_p!(dir)
    Path.join(dir, Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false))
  end

  defp hex(hash), do: Base.encode16(hash, case: :lower)
end
