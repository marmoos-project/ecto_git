defmodule GitStore.Media do
  @moduledoc """
  Media files (images, audio, PDF...) of a document or a repository, stored
  in its git repository.

  A media collection is declared as a collection of `GitStore.Media`, in a
  `GitStore.Schema.document/2` or `GitStore.Schema.repo/2` block:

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
  `list/4` does; `GitStore.build/3` raises on one.

  Writes are commits, or part of the caller's `Repo.transaction/2`, which
  rolls them back as it does documents.

  Paths are relative to the collection's directory, and may hold directories
  (`"2026/cape.jpg"`). A path that is not relative, or has a `..` or a `.git`
  segment, is `{:error, :unsafe_path}`, and so is a collection directory with
  a `.git` segment.

  Every function raises `ArgumentError` on an unknown collection, one that is
  not a media collection, or an invalid option.
  """
  import GitStore.Utils

  alias GitStore.Adapter
  alias GitStore.Schema

  @enforce_keys [:path, :full_path, :content_type, :size]
  defstruct @enforce_keys

  @typedoc """
    * `path` - relative to the collection's directory
    * `full_path` - the absolute path of the file
    * `content_type` - the MIME type, from the file's extension,
      `application/octet-stream` if it is unknown
    * `size` - in bytes
  """
  @type t :: %__MODULE__{
          path: Path.t(),
          full_path: Path.t(),
          content_type: String.t(),
          size: non_neg_integer()
        }

  @typedoc "A document struct, or a repo module."
  @type parent :: Ecto.Schema.t() | module()

  @type error :: :unsafe_path | File.posix()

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

    with {:ok, dir} <- medias_dir(parent, name),
         root = root(repo, opts.prefix),
         {:ok, paths} <- walk(Path.join(root, dir), "") do
      {:ok,
       paths
       |> page(opts)
       |> Enum.map(&media(&1, Path.join([root, dir, &1])))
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
    opts = Keyword.validate!(opts, prefix: prefix(parent))

    with {:ok, rel, path} <- rel(parent, name, path) do
      media(path, Path.join(root(repo, opts[:prefix]), rel))
    end
  end

  @doc """
  Copies the local file `source` to `path` in `parent`'s collection `name`,
  and commits it. The content is not read in memory.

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
    opts = Keyword.validate!(opts, [:message, prefix: prefix(parent), overwrite: false])

    with {:ok, rel, path} <- rel(parent, name, path),
         :ok <- regular(source) do
      transaction(repo, opts, &do_put(&1, rel, path, source, opts))
    end
  end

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
    opts = Keyword.validate!(opts, [:message, prefix: prefix(parent)])

    with {:ok, rel, _path} <- rel(parent, name, path) do
      transaction(repo, opts, &do_delete(&1, rel, opts))
    end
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
  defp do_put(meta, rel, path, source, opts) do
    full_path = Path.join(meta.path, rel)
    exists? = File.exists?(full_path)

    if exists? and not opts[:overwrite] do
      {:error, :eexist}
    else
      message = opts[:message] || "#{if exists?, do: "update", else: "add"} #{rel}"
      Adapter.put_file!(meta, rel, source, message)
      media(path, full_path)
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

  defp media(path, full_path) do
    case File.lstat(full_path) do
      {:ok, %File.Stat{type: :regular, size: size}} ->
        {:ok,
         %__MODULE__{
           path: path,
           full_path: full_path,
           content_type: MIME.from_path(full_path),
           size: size
         }}

      {:ok, _other} ->
        {:error, :enoent}

      {:error, reason} ->
        {:error, reason}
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

  # The file's path in the repository, and in the collection's directory.
  defp rel(parent, name, path) do
    with {:ok, dir} <- medias_dir(parent, name),
         {:ok, path} <- safe(path) do
      {:ok, Path.join(dir, path), path}
    end
  end

  defp medias_dir(parent, name) do
    module = parent_module(parent)

    unless collection?(module, name),
      do: raise(ArgumentError, "#{inspect(module)} has no media collection #{inspect(name)}")

    with {:ok, dir} <- Schema.collection_dir(parent, name), do: safe(dir)
  end

  defp parent_module(module) when is_atom(module), do: module
  defp parent_module(%module{}), do: module

  defp prefix(module) when is_atom(module), do: nil
  defp prefix(struct), do: Ecto.get_meta(struct, :prefix)

  defp safe(path) when is_binary(path) do
    with {:ok, rel} when rel not in ["", "."] <- safe_relative(path),
         false <- Enum.any?(Path.split(rel), &(String.downcase(&1) == ".git")) do
      {:ok, rel}
    else
      _ -> {:error, :unsafe_path}
    end
  end

  defp safe(_path), do: {:error, :unsafe_path}

  defp regular(source) do
    case File.stat(source) do
      {:ok, %File.Stat{type: :regular}} -> :ok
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
      |> Keyword.validate!(prefix: prefix(parent), order: :asc, offset: 0, limit: nil)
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
