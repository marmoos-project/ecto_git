defmodule GitStore.Media do
  @moduledoc """
  Media files (images, audio, PDF...) of a document at the root of its
  repository (`document "/"`).

  They are plain files under the directory the parent's `:medias_path` field
  names, relative to the repository's root: no document describes them, and
  what a `t:t/0` holds is read from the file and its name. A parent whose
  `:medias_path` is `nil` has no media.

  The repository is the parent's: its prefix, as `GitStore.read/4`
  reads it. Writes are commits, or part of the caller's `Repo.transaction/2`,
  which rolls them back as it does documents.

  Paths are relative to the media directory, and may hold directories
  (`"2026/cape.jpg"`). A path or a `:medias_path` that is not relative, has a
  `..` or a `.git` segment, is `{:error, :unsafe_path}`.
  """
  alias GitStore.Adapter

  @enforce_keys [:path, :full_path, :content_type, :size]
  defstruct @enforce_keys

  @typedoc """
    * `path` - relative to the parent's media directory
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

  @type error :: :no_medias | :unsafe_path | File.posix()

  @type list_opt ::
          {:order, :asc | :desc}
          | {:offset, non_neg_integer()}
          | {:limit, non_neg_integer() | nil}

  @type put_opt :: {:message, String.t()} | {:overwrite, boolean()}

  @doc """
  The media of `parent`: the regular files under its media directory, in
  subdirectories too, by path. Symbolic links are left out. A missing
  directory has no media.

  Options:

    * `:order` - `:asc` (default) or `:desc`, the order of the paths
    * `:offset` - the number of media skipped, after sorting, defaults to `0`
    * `:limit` - the maximum number of media, defaults to all

  Raises `ArgumentError` on an invalid option, or a parent without a
  `:medias_path` field.
  """
  @spec list(module(), Ecto.Schema.t(), [list_opt()]) :: {:ok, [t()]} | {:error, error()}
  def list(repo, parent, opts \\ []) do
    opts = list_opts!(opts)
    root = root(repo, parent)

    with {:ok, dir} <- medias_dir(parent),
         {:ok, paths} <- walk(Path.join(root, dir), "") do
      {:ok,
       paths
       |> GitStore.page(opts)
       |> Enum.map(&media(&1, Path.join([root, dir, &1])))
       |> Enum.flat_map(fn
         {:ok, media} -> [media]
         # Removed meanwhile.
         {:error, _} -> []
       end)}
    end
  end

  @doc """
  The media of `parent` at `path`. A missing file, or one that is not a
  regular file, is `{:error, :enoent}`.
  """
  @spec get(module(), Ecto.Schema.t(), Path.t()) :: {:ok, t()} | {:error, error()}
  def get(repo, parent, path) do
    with {:ok, rel, path} <- rel(parent, path) do
      media(path, Path.join(root(repo, parent), rel))
    end
  end

  @doc """
  Copies the local file `source` to `path` in `parent`'s media, and commits
  it. The content is not read in memory.

  Options:

    * `:message` - the commit message, defaults to `"add <path>"`, or
      `"update <path>"` when it replaces a file
    * `:overwrite` - whether to replace an existing file, defaults to `false`:
      an existing file is then `{:error, :eexist}`

  A `source` that is not a regular file is `{:error, :enoent}`.
  """
  @spec put(module(), Ecto.Schema.t(), Path.t(), Path.t(), [put_opt()]) ::
          {:ok, t()} | {:error, error()}
  def put(repo, parent, path, source, opts \\ []) do
    opts = Keyword.validate!(opts, [:message, overwrite: false])

    with {:ok, rel, path} <- rel(parent, path),
         :ok <- regular(source) do
      transaction(repo, parent, opts, fn meta ->
        full_path = Path.join(meta.path, rel)
        exists? = File.exists?(full_path)

        if exists? and not opts[:overwrite] do
          {:error, :eexist}
        else
          message = opts[:message] || "#{if exists?, do: "update", else: "add"} #{rel}"
          Adapter.put_file!(meta, rel, source, message)
          media(path, full_path)
        end
      end)
    end
  end

  @doc """
  Removes the media of `parent` at `path`, and commits it. A missing file is
  `{:error, :enoent}`.

  Options:

    * `:message` - the commit message, defaults to `"delete <path>"`
  """
  @spec delete(module(), Ecto.Schema.t(), Path.t(), [{:message, String.t()}]) ::
          :ok | {:error, error()}
  def delete(repo, parent, path, opts \\ []) do
    opts = Keyword.validate!(opts, [:message])

    with {:ok, rel, _path} <- rel(parent, path) do
      transaction(repo, parent, opts, fn meta ->
        case File.lstat(Path.join(meta.path, rel)) do
          {:ok, %File.Stat{type: :regular}} ->
            Adapter.remove_file!(meta, rel, opts[:message] || "delete #{rel}")

          {:ok, _other} ->
            {:error, :enoent}

          {:error, reason} ->
            {:error, reason}
        end
      end)
    end
  end

  ###
  ### Priv
  ###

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
        Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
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
        end)

      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The file's path in the repository, and in the media directory.
  defp rel(parent, path) do
    with {:ok, dir} <- medias_dir(parent),
         {:ok, path} <- safe(path) do
      {:ok, Path.join(dir, path), path}
    end
  end

  defp medias_dir(%schema{} = parent) do
    unless :medias_path in schema.__schema__(:fields) do
      raise ArgumentError, "#{inspect(schema)} has no :medias_path field"
    end

    case parent.medias_path do
      nil -> {:error, :no_medias}
      dir -> safe(dir)
    end
  end

  defp safe(path) when is_binary(path) do
    with {:ok, rel} when rel not in ["", "."] <- GitStore.safe_relative(path),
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

  defp root(repo, parent) do
    %{path: path} = repository(repo, parent)
    path
  end

  defp repository(repo, parent) do
    repo |> GitStore.adapter_meta() |> Adapter.repository(Ecto.get_meta(parent, :prefix))
  end

  # Nested in the caller's transaction, if any. `fun`'s errors write nothing,
  # so they are returned, not rolled back: that would fail the caller's
  # transaction.
  defp transaction(repo, parent, opts, fun) do
    meta = repository(repo, parent)
    {:ok, result} = repo.transaction(fn -> fun.(meta) end, Keyword.take(opts, [:message]))
    result
  end

  defp list_opts!(opts) do
    opts = opts |> Keyword.validate!(order: :asc, offset: 0, limit: nil) |> Map.new()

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
