defmodule GitStore.Media do
  @moduledoc """
  Media files (images, audio, PDF...) of a document or a repository, stored
  in its git repository.

  A media collection is declared as a collection of `GitStore.Media`, in a
  `GitStore.Schema.Document.document/2` or `GitStore.Schema.Repo.repo/2` block:

      repo "ship" do
        document(:meta, Ship.Meta)
        collection(:medias, GitStore.Media)
      end

      document "logbook" do
        collection(:photos, GitStore.Media)
      end

  Its files are plain files under the collection's directory,
  `GitStore.Schema.collection_dir/2`: `medias/` at the root of a `ship`
  repository, `logbook/<id>/photos/` for a log entry. No document describes
  them: what a `t:t/0` holds is read from the file and its name. As for
  documents' collections, a document's media follow it when an update changes
  its primary key, and are left in place when it is deleted.

  `parent` is a document struct, in its repository, or a repo module, in the
  repository the `:prefix` option selects (`GitStore.Adapter.repository/2`),
  as `GitStore.load/4` reads collections. Every function takes `:prefix`,
  which defaults to a struct parent's prefix.

  `GitStore.load/4` and `GitStore.preload/4` read a media collection as
  `list/4` does; `GitStore.Schema.cast_parent/3` raises on one.

  Writes are commits, or part of the caller's `Repo.transaction/2`, which
  rolls them back as it does documents.

  Paths are relative to the collection's directory, and may hold directories
  (`"2026/cape.jpg"`). They are assumed safe: check one from a user with
  `GitStore.Schema.validate_safe_path/1` (see
  [Path safety](GitStore.Schema.html#module-path-safety)).

  Every function raises `ArgumentError` on an unknown collection, one that is
  not a media collection, or an invalid option.

  ## Large medias: LFS pointers

  A media collection may declare a threshold,
  `collection(:medias, GitStore.Media, lfs_threshold: 512 * 1024)`. From that
  size, `put/6` does not commit the file: it commits a standard git LFS
  pointer at its path (`GitStore.LFS.Pointer`), and keeps the content in the
  repository's LFS cache (`GitStore.LFS`), marked pending upload. It works
  offline. Smaller medias, and every media of a collection without a
  threshold, are plain files, as before: a repository written before keeps
  working, and readers do not care which form a media is in.

  `list/4` and `get/5` read a pointer as its media: `size` is the
  pointer's, `content_type` comes from the name, `lfs` is `%{oid: oid}`, and
  `full_path` is the cached content when it is there, `nil` when it is not.
  `fetch/3` downloads a missing one, through the LFS batch API of the
  repository's remote: call it when the media is needed.

  `GitStore.GitRepo.push/3` uploads, first, the content of every pointer the
  pushed commits refer to and the server lacks: a push never leaves the
  server pointing at nothing, and a failed upload stops it.
  `GitStore.LFS.prune/2` evicts cached content, least recently used first,
  but never what is pending or not pushed yet.
  """
  import GitStore.Utils

  alias GitStore.Adapter
  alias GitStore.Container
  alias GitStore.GitRepo
  alias GitStore.GitRepo.Worker
  alias GitStore.LFS
  alias GitStore.LFS.Pointer
  alias GitStore.Schema

  @enforce_keys [:path, :full_path, :content_type, :size]
  defstruct @enforce_keys ++ [lfs: nil]

  @typedoc """
    * `path` - relative to the collection's directory
    * `full_path` - the absolute path of the file, or of its cached content
      for an LFS pointer: `nil` while it is not cached (see `fetch/3`)
    * `content_type` - the MIME type, from the file's extension,
      `application/octet-stream` if it is unknown
    * `size` - in bytes, of the content
    * `lfs` - `%{oid: oid}` for a media stored as an LFS pointer, `nil` for
      a plain file
  """
  @type t :: %__MODULE__{
          path: Path.t(),
          full_path: Path.t() | nil,
          content_type: String.t(),
          size: non_neg_integer(),
          lfs: %{oid: String.t()} | nil
        }

  @typedoc "A document struct, or a repo module."
  @type parent :: Ecto.Schema.t() | module()

  @type error :: File.posix()

  @type prefix_opt :: {:prefix, String.t() | nil}

  @type list_opt ::
          prefix_opt()
          | {:order, :asc | :desc}
          | {:offset, non_neg_integer()}
          | {:limit, non_neg_integer() | nil}

  @type put_opt :: prefix_opt() | {:message, String.t()} | {:overwrite, boolean()}

  @type delete_opt :: prefix_opt() | {:message, String.t()}

  @doc """
  The media of `parent`'s collection `name`: the regular files under its
  directory, in subdirectories too, by path. Symbolic links are left out. A
  missing directory has no media.

  Options:

    * `:prefix` - the repository, defaults to a struct parent's prefix
    * `:order` - `:asc` (default) or `:desc`, the order of the paths
    * `:offset` - the number of media skipped, after sorting, defaults to `0`
    * `:limit` - the maximum number of media, defaults to all
  """
  @spec list(module(), parent(), atom(), [list_opt()]) :: {:ok, [t()]} | {:error, error()}
  def list(repo, parent, name, opts \\ []) do
    opts = list_opts!(opts, parent)

    dir = medias_dir(parent, name)
    root = root(repo, opts.prefix)

    with {:ok, paths} <- walk(Path.join(root, dir), "") do
      {:ok,
       paths
       |> page(opts)
       |> Enum.map(&media(&1, Path.join([root, dir, &1]), root))
       |> Enum.flat_map(fn
         {:ok, media} -> [media]
         # Removed meanwhile.
         {:error, _} -> []
       end)}
    end
  end

  @doc """
  The media at `path` in `parent`'s collection `name`. A missing file, or one
  that is not a regular file, is `{:error, :enoent}`.

  Options:

    * `:prefix` - the repository, defaults to a struct parent's prefix
  """
  @spec get(module(), parent(), atom(), Path.t(), [prefix_opt()]) ::
          {:ok, t()} | {:error, error()}
  def get(repo, parent, name, path, opts \\ []) do
    opts = Keyword.validate!(opts, prefix: Container.prefix(parent))

    root = root(repo, opts[:prefix])
    media(path, Path.join(root, rel(parent, name, path)), root)
  end

  @doc """
  Copies the local file `source` to `path` in `parent`'s collection `name`,
  and commits it. The content is not read in memory. From the collection's
  `:lfs_threshold`, the commit holds an LFS pointer instead, and the content
  goes to the repository's LFS cache (see
  [Large medias](#module-large-medias-lfs-pointers)).

      {:ok, photo} = GitStore.Media.put(Repo, note, :photos, "harbour.jpg", "/tmp/upload-42")
      "image/jpeg" = photo.content_type

  See the guide [Photos and large files](photos-and-large-files.md).

  Options:

    * `:prefix` - the repository, defaults to a struct parent's prefix
    * `:message` - the commit message, defaults to `"add <path>"`, or
      `"update <path>"` when it replaces a file, `path` relative to the
      repository
    * `:overwrite` - whether to replace an existing file, defaults to `false`:
      an existing file is then `{:error, :eexist}`

  A `source` that is not a regular file is `{:error, :enoent}`.
  """
  @spec put(module(), parent(), atom(), Path.t(), Path.t(), [put_opt()]) ::
          {:ok, t()} | {:error, error()}
  def put(repo, parent, name, path, source, opts \\ []) do
    opts = Keyword.validate!(opts, [:message, prefix: Container.prefix(parent), overwrite: false])

    rel = rel(parent, name, path)
    threshold = lfs_threshold(Container.module(parent), name)

    with {:ok, size} <- regular(source) do
      lfs? = threshold != nil and size >= threshold
      transaction(repo, opts, &do_put(&1, rel, path, source, lfs?, opts))
    end
  end

  @doc """
  `media`, with its content in the cache of `git_repo` (the checked-out
  repository it is in): a plain file, or a pointer whose content is cached,
  as it is; else the content downloaded through the LFS batch API of the
  remote, checked against the pointer's SHA-256 and size, and cached. Its
  `full_path` is then set.

  Options:

    * `:remote` - defaults to `"origin"`
    * `:headers` - the HTTP headers, as for git (`GitStore.GitRepo`): the
      git token authenticates the transfer too
    * `:timeout` - in ms, defaults to `60_000`
    * `:lfs_transfer` - a `GitStore.LFS.Transfer`, see there
  """
  @spec fetch(GitRepo.t(), t(), keyword()) :: {:ok, t()} | {:error, term()}
  def fetch(git_repo, media, opts \\ [])

  def fetch(_git_repo, %__MODULE__{lfs: nil} = media, _opts), do: {:ok, media}

  def fetch(%GitRepo{path: nil}, _media, _opts), do: {:error, :not_checked_out}

  def fetch(%GitRepo{path: root} = git_repo, %__MODULE__{lfs: %{oid: oid}} = media, opts) do
    opts =
      Keyword.validate!(opts, remote: "origin", headers: [], timeout: 60_000, lfs_transfer: nil)

    cache = LFS.cache_path(root, oid)

    cond do
      File.regular?(cache) ->
        LFS.touch(root, oid)
        {:ok, %{media | full_path: cache}}

      url = git_repo.remotes[opts[:remote]] ->
        Worker.run(
          fn ->
            with {:ok, path} <- LFS.download(root, URI.to_string(url), oid, media.size, opts),
                 do: {:ok, %{media | full_path: path}}
          end,
          opts[:timeout]
        )

      true ->
        {:error, {:not_found, opts[:remote]}}
    end
  end

  @doc """
  The `:lfs_threshold` of the media collection `name` of `module`, a
  document schema or a repo: `nil` when its medias are all plain files.
  """
  @spec lfs_threshold(module(), atom()) :: pos_integer() | nil
  def lfs_threshold(module, name), do: Map.get(module.__git_schema__(:lfs_thresholds), name)

  @doc """
  Removes the media at `path` in `parent`'s collection `name`, and commits it.
  A missing file is `{:error, :enoent}`.

  Options:

    * `:prefix` - the repository, defaults to a struct parent's prefix
    * `:message` - the commit message, defaults to `"delete <path>"`, `path`
      relative to the repository
  """
  @spec delete(module(), parent(), atom(), Path.t(), [delete_opt()]) ::
          :ok | {:error, error()}
  def delete(repo, parent, name, path, opts \\ []) do
    opts = Keyword.validate!(opts, [:message, prefix: Container.prefix(parent)])

    rel = rel(parent, name, path)
    transaction(repo, opts, &do_delete(&1, rel, opts))
  end

  @doc """
  Whether the collection `name` of `module`, a document schema or a repo, is
  a media collection.
  """
  @spec collection?(module(), atom()) :: boolean()
  def collection?(module, name), do: Map.get(Schema.collections(module), name) == __MODULE__

  ###
  ### Priv
  ###
  defp do_put(meta, rel, path, source, lfs?, opts) do
    full_path = Path.join(meta.path, rel)
    exists? = File.exists?(full_path)

    if exists? and not opts[:overwrite] do
      {:error, :eexist}
    else
      message = opts[:message] || "#{if exists?, do: "update", else: "add"} #{rel}"

      if lfs?,
        do: put_pointer!(meta, rel, source, message),
        else: Adapter.put_file!(meta, rel, source, message)

      media(path, full_path, meta.path)
    end
  end

  # The content to the cache, its pointer to the commit.
  defp put_pointer!(meta, rel, source, message) do
    {:ok, %{oid: oid, size: size}} = LFS.store(meta.path, source)
    pointer = Path.join(meta.path, ".git/lfs/tmp/#{oid}.pointer")
    File.write!(pointer, Pointer.encode(oid, size))

    try do
      Adapter.put_file!(meta, rel, pointer, message)
    after
      File.rm(pointer)
    end
  end

  defp do_delete(meta, rel, opts) do
    case File.lstat(Path.join(meta.path, rel)) do
      {:ok, %File.Stat{type: :regular}} ->
        Adapter.remove_file!(meta, rel, opts[:message] || "delete #{rel}")

      {:ok, _other} ->
        {:error, :enoent}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The media at `full_path` in the repository at `root`: a plain file, or
  # an LFS pointer, resolved to its cached content.
  defp media(path, full_path, root) do
    case File.lstat(full_path) do
      {:ok, %File.Stat{type: :regular, size: size}} ->
        media = %__MODULE__{
          path: path,
          full_path: full_path,
          content_type: MIME.from_path(full_path),
          size: size
        }

        {:ok, if(Pointer.candidate?(size), do: resolve_pointer(media, root), else: media)}

      {:ok, _other} ->
        {:error, :enoent}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_pointer(media, root) do
    with {:ok, data} <- File.read(media.full_path),
         {:ok, %{oid: oid, size: size}} <- Pointer.parse(data) do
      cache = LFS.cache_path(root, oid)
      %{media | full_path: if(File.regular?(cache), do: cache), size: size, lfs: %{oid: oid}}
    else
      _plain -> media
    end
  end

  # The regular files under `dir`, relative to it, with `prefix`.
  defp walk(dir, prefix) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.reduce_while(names, {:ok, []}, &do_walk(dir, prefix, &1, &2))

      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_walk(dir, prefix, name, {:ok, acc}) do
    path = Path.join(dir, name)
    rel = if prefix == "", do: name, else: Path.join(prefix, name)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        {:cont, {:ok, [rel | acc]}}

      {:ok, %File.Stat{type: :directory}} ->
        case walk(path, rel) do
          {:ok, paths} -> {:cont, {:ok, paths ++ acc}}
          {:error, reason} -> {:halt, {:error, reason}}
        end

      _other ->
        {:cont, {:ok, acc}}
    end
  end

  # The file's path in the repository.
  defp rel(parent, name, path), do: Path.join(medias_dir(parent, name), path)

  defp medias_dir(parent, name) do
    module = Container.module(parent)

    unless collection?(module, name),
      do: raise(ArgumentError, "#{inspect(module)} has no media collection #{inspect(name)}")

    Schema.collection_dir(parent, name)
  end

  defp regular(source) do
    case File.stat(source) do
      {:ok, %File.Stat{type: :regular, size: size}} -> {:ok, size}
      {:ok, _other} -> {:error, :enoent}
      {:error, reason} -> {:error, reason}
    end
  end

  defp root(repo, prefix) do
    %{path: path} = repository(repo, prefix)
    path
  end

  defp repository(repo, prefix) do
    repo |> adapter_meta() |> Adapter.repository(prefix)
  end

  # Nested in the caller's transaction, if any. `fun`'s errors write nothing,
  # so they are returned, not rolled back: that would fail the caller's
  # transaction.
  defp transaction(repo, opts, fun) do
    meta = repository(repo, opts[:prefix])
    {:ok, result} = repo.transaction(fn -> fun.(meta) end, Keyword.take(opts, [:message]))
    result
  end

  defp list_opts!(opts, parent) do
    opts =
      opts
      |> Keyword.validate!(prefix: Container.prefix(parent), order: :asc, offset: 0, limit: nil)
      |> Map.new()

    case opts do
      %{order: order} when order not in [:asc, :desc] ->
        raise ArgumentError, ":order must be :asc or :desc, got: #{inspect(order)}"

      %{offset: offset} when not is_integer(offset) or offset < 0 ->
        raise ArgumentError, ":offset must be a non-negative integer, got: #{inspect(offset)}"

      %{limit: limit} when not (is_nil(limit) or (is_integer(limit) and limit >= 0)) ->
        raise ArgumentError, ":limit must be a non-negative integer, got: #{inspect(limit)}"

      opts ->
        opts
    end
  end
end
