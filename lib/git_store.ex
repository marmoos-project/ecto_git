defmodule GitStore do
  @moduledoc """
  Models stored as files in a git repository, through an Ecto repo on
  `GitStore.Adapter`.

  This module reads and writes the files; `GitStore.Schema.load/2` and
  `GitStore.Schema.dump/1` turn them into structs and back, with the
  schema's codec. A schema that does not use `GitStore.Schema` raises
  `ArgumentError`.

  The repository is the one `GitStore.Adapter.repository/2`
  selects: a `:prefix` option of `read/4`, or a struct's
  `__meta__.prefix`.
  """

  alias GitStore.Adapter
  alias GitStore.Schema

  require Logger

  @type read_error ::
          File.posix()
          | :unsafe_path
          | {:unsupported_api_version, term()}
          | {:invalid_data, String.t()}
          | term()

  @type write_error :: File.posix() | :unsafe_path

  @type read_opt :: {:prefix, String.t() | nil}

  @type load_opt ::
          {:prefix, String.t() | nil}
          | {:limit, non_neg_integer() | nil}
          | {:offset, non_neg_integer()}
          | {:order, :asc | :desc}
          | {:ignore_errors, boolean()}

  @doc """
  Reads the document at `path`, relative to `repo`'s repository, as a
  `schema` struct, with `GitStore.Schema.load/2`.

  `repo` is the Repo module; its dynamic repo, if one is set, is the one read.

  The struct's prefix is the `:prefix` option, and its source the directory
  of `path` its primary key leaves: `notes/2026/03.md` of a document whose
  primary key is `"2026/03"` has the source `"notes"`, and is in the
  collection there, if any. A singleton, or a document whose primary key
  does not give its file name, keeps its schema's source. Collections are
  not read: see `load/4`.

  Options:

    * `:prefix` - the repository, see `GitStore.Adapter.repository/2`
  """
  @spec read(module(), module(), Path.t(), [read_opt()]) ::
          {:ok, Ecto.Schema.t()} | {:error, read_error()}
  def read(repo, schema, path, opts \\ []) do
    codec!(schema)
    prefix = Keyword.validate!(opts, prefix: nil)[:prefix]

    with {:ok, rel} <- safe_relative(path),
         {:ok, string} <- File.read(Path.join(root(repo, prefix), rel)),
         {:ok, struct} <- Schema.load(schema, string) do
      {:ok, Ecto.put_meta(struct, prefix: prefix, source: source_of(struct, rel))}
    end
  end

  # What `rel` is in, given the struct's file name from its primary key.
  defp source_of(%schema{} = struct, rel) do
    fields = Ecto.primary_key(struct)

    if Schema.singleton?(schema) or Enum.any?(fields, fn {_field, value} -> is_nil(value) end) do
      schema.__schema__(:source)
    else
      file = Path.relative_to(path_in(struct, "/", fields), "/")

      cond do
        rel == file -> "/"
        String.ends_with?(rel, "/" <> file) -> String.trim_trailing(rel, "/" <> file)
        true -> schema.__schema__(:source)
      end
    end
  end

  # The path of `struct`'s document under `root`, in the empty source.
  defp path_in(%schema{}, root, fields) do
    codec!(schema).path(%{path: root}, %{schema: schema, source: ""}, fields)
  end

  @doc """
  Reads the singleton document `name` of the repo `repo_layout`, declared
  with `GitStore.Schema.document/2` in its `repo/2` block, from the
  repository `:prefix` selects, with `read/4`.

  Raises `ArgumentError` on an unknown document, or one whose schema is not
  a singleton.
  """
  @spec get(module(), module(), atom(), [read_opt()]) ::
          {:ok, Ecto.Schema.t()} | {:error, read_error()}
  def get(repo, repo_layout, name, opts \\ []) do
    schema = document!(repo_layout, name)
    schema_meta = %{schema: schema, source: schema.__schema__(:source)}
    read(repo, schema, codec!(schema).path(%{path: ""}, schema_meta, []), opts)
  end

  @doc """
  Reads the collection `name` of `parent`, declared with
  `GitStore.Schema.collection/2`, with `read/4`: the documents directly in
  its directory (`GitStore.Schema.collection_dir/2`) with the codec's
  extension, sorted by file name. Their source is that directory.

  `parent` is a document struct, in its repository, or a repo (see
  `GitStore.Schema.repo/2`), in the repository `:prefix` selects. A missing
  directory is an empty collection.

  A media collection, of `GitStore.Media`, is read with
  `GitStore.Media.list/4`, with the same options but `:ignore_errors`, which
  does not apply.

  Options:

    * `:prefix` - the repository, defaults to a struct parent's prefix
    * `:order` - `:asc` (default) or `:desc`, the order of the file names
    * `:offset` - the number of documents skipped, after sorting, defaults
      to `0`
    * `:limit` - the maximum number of documents read, defaults to all
    * `:ignore_errors` - when `false` (default), stops at the first document
      that cannot be read, returning `{:error, {path, reason}}`, `path`
      relative to the repository; when `true`, skips it. Either way, a
      warning is logged.

  Raises `ArgumentError` on an unknown collection, or an invalid option.
  """
  @spec load(module(), Ecto.Schema.t() | module(), atom(), [load_opt()]) ::
          {:ok, [Ecto.Schema.t() | GitStore.Media.t()]}
          | {:error, File.posix() | :unsafe_path | {Path.t(), read_error()}}
  def load(repo, parent, name, opts \\ []) do
    opts = load_opts!(opts, parent)

    case collection!(parent_module(parent), name) do
      GitStore.Media ->
        media_opts = opts |> Map.take([:prefix, :order, :offset, :limit]) |> Keyword.new()
        GitStore.Media.list(repo, parent, name, media_opts)

      schema ->
        load_documents(repo, parent, name, schema, opts)
    end
  end

  defp load_documents(repo, parent, name, schema, opts) do
    ext = "." <> codec!(schema).ext()
    root = root(repo, opts.prefix)

    with {:ok, dir} <- Schema.collection_dir(parent, name),
         {:ok, files} <- ls(Path.join(root, dir)) do
      files
      |> Enum.filter(&(Path.extname(&1) == ext and File.regular?(Path.join([root, dir, &1]))))
      |> page(opts)
      |> Enum.map(&Path.join(dir, &1))
      |> read_all(
        fn rel ->
          with {:ok, struct} <- read(repo, schema, rel, prefix: opts.prefix),
               do: {:ok, Ecto.put_meta(struct, source: dir)}
        end,
        opts
      )
    end
  end

  defp parent_module(module) when is_atom(module), do: module
  defp parent_module(%module{}), do: module

  defp collection!(module, name) do
    case Schema.collections(module) do
      %{^name => related} -> related
      _ -> raise ArgumentError, "#{inspect(module)} has no collection #{inspect(name)}"
    end
  end

  defp document!(repo_layout, name) do
    case Schema.documents(repo_layout) do
      %{^name => schema} ->
        unless Schema.singleton?(schema),
          do: raise(ArgumentError, "#{inspect(schema)} is not a singleton document")

        schema

      _ ->
        raise ArgumentError, "#{inspect(repo_layout)} has no document #{inspect(name)}"
    end
  end

  @doc """
  A struct in `parent`'s collection `name`, with `attrs`: its source is the
  collection's directory and its prefix `parent`'s, so that `Repo.insert/2`
  writes it there.

  `parent` is a document struct, or a repo (see `GitStore.Schema.repo/2`),
  which has no prefix: give one to `Repo.insert/2`. For a repo, `name` may
  also be one of its singleton documents.

  Raises `ArgumentError` on an unknown collection or document, a media
  collection (see `GitStore.Media`), or a directory that would leave the
  repository.
  """
  @spec build(Ecto.Schema.t() | module(), atom(), map() | keyword()) :: Ecto.Schema.t()
  def build(parent, name, attrs \\ %{}) do
    module = parent_module(parent)

    if Map.has_key?(Schema.documents(module), name) do
      module |> document!(name) |> struct!(attrs)
    else
      schema = collection!(module, name)

      if schema == GitStore.Media,
        do:
          raise(
            ArgumentError,
            "#{inspect(module)}.#{name} is a media collection: see GitStore.Media"
          )

      case Schema.collection_dir(parent, name) do
        {:ok, dir} ->
          schema
          |> struct!(attrs)
          |> Ecto.put_meta(source: dir, prefix: prefix(parent))

        {:error, :unsafe_path} ->
          raise ArgumentError, "unsafe path for #{inspect(module)}.#{name}"
      end
    end
  end

  @doc false
  def page(names, %{order: order, offset: offset, limit: limit}) do
    names
    |> Enum.sort(order)
    |> Enum.drop(offset)
    |> then(&if(limit, do: Enum.take(&1, limit), else: &1))
  end

  defp load_opts!(opts, parent) do
    opts =
      Keyword.validate!(opts,
        prefix: prefix(parent),
        order: :asc,
        offset: 0,
        limit: nil,
        ignore_errors: false
      )
      |> Map.new()

    case opts do
      %{order: order} when order not in [:asc, :desc] ->
        raise ArgumentError, ":order must be :asc or :desc, got: #{inspect(order)}"

      %{offset: offset} when not is_integer(offset) or offset < 0 ->
        raise ArgumentError, ":offset must be a non-negative integer, got: #{inspect(offset)}"

      %{limit: limit} when not (is_nil(limit) or (is_integer(limit) and limit >= 0)) ->
        raise ArgumentError, ":limit must be a non-negative integer, got: #{inspect(limit)}"

      %{ignore_errors: ignore} when not is_boolean(ignore) ->
        raise ArgumentError, ":ignore_errors must be a boolean, got: #{inspect(ignore)}"

      opts ->
        opts
    end
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, files} -> {:ok, files}
      {:error, :enoent} -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_all(paths, read, %{ignore_errors: ignore_errors}) do
    paths
    |> Enum.reduce_while({:ok, []}, fn path, {:ok, acc} ->
      case read.(path) do
        {:ok, struct} ->
          {:cont, {:ok, [struct | acc]}}

        {:error, reason} ->
          Logger.warning("cannot load #{path}: #{inspect(reason)}")

          if ignore_errors,
            do: {:cont, {:ok, acc}},
            else: {:halt, {:error, {path, reason}}}
      end
    end)
    |> case do
      {:ok, structs} -> {:ok, Enum.reverse(structs)}
      error -> error
    end
  end

  @doc false
  def adapter_meta(repo), do: Ecto.Adapter.lookup_meta(repo.get_dynamic_repo())

  @doc """
  Loads the collections `preloads` of `structs` with `load/4`, and puts
  them in their virtual fields, as `Repo.preload/3` does Ecto associations.

  `structs` is a struct, a list of structs, or `nil`. `preloads` is a
  collection name, or a list of them, each possibly with the collections to
  preload in turn: `[:crew, logbook: :comments]`. A collection already
  loaded is loaded again.

  `opts` are `load/4`'s, but `:prefix`: each struct is read in its own
  repository. They apply to every collection, nested ones too.

  Errors are `{:error, {name, reason}}`, nested as the collections are.
  """
  @spec preload(module(), Ecto.Schema.t() | [Ecto.Schema.t()] | nil, atom() | list(), [
          load_opt()
        ]) ::
          {:ok, Ecto.Schema.t() | [Ecto.Schema.t()] | nil} | {:error, {atom(), term()}}
  def preload(repo, structs, preloads, opts \\ []) do
    if Keyword.has_key?(opts, :prefix),
      do: raise(ArgumentError, "preload/4 reads each struct in its own repository: no :prefix")

    do_preload(repo, structs, normalize_preloads!(preloads), opts)
  end

  defp do_preload(_repo, nil, _preloads, _opts), do: {:ok, nil}

  defp do_preload(repo, structs, preloads, opts) when is_list(structs) do
    structs
    |> Enum.reduce_while({:ok, []}, fn struct, {:ok, acc} ->
      case do_preload(repo, struct, preloads, opts) do
        {:ok, struct} -> {:cont, {:ok, [struct | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, structs} -> {:ok, Enum.reverse(structs)}
      error -> error
    end
  end

  defp do_preload(repo, struct, preloads, opts) do
    Enum.reduce_while(preloads, {:ok, struct}, fn {name, nested}, {:ok, struct} ->
      with {:ok, value} <- load(repo, struct, name, opts),
           {:ok, value} <- do_preload(repo, value, nested, opts) do
        {:cont, {:ok, Map.put(struct, name, value)}}
      else
        {:error, reason} -> {:halt, {:error, {name, reason}}}
      end
    end)
  end

  defp normalize_preloads!(name) when is_atom(name), do: [{name, []}]

  defp normalize_preloads!(preloads) when is_list(preloads) do
    Enum.flat_map(preloads, fn
      name when is_atom(name) -> [{name, []}]
      {name, nested} when is_atom(name) -> [{name, normalize_preloads!(nested)}]
      other -> raise ArgumentError, "invalid preload: #{inspect(other)}"
    end)
  end

  defp normalize_preloads!(other), do: raise(ArgumentError, "invalid preload: #{inspect(other)}")

  @doc """
  Writes `struct` to the repository of its prefix, with
  `GitStore.Schema.dump/1`, at the path its codec gives from its source
  and primary key. Returns that path, relative to the repository.

  The file is neither staged nor committed: `Repo.insert/2` and
  `Repo.update/2` do that.
  """
  @spec write(module(), Ecto.Schema.t()) :: {:ok, Path.t()} | {:error, write_error()}
  def write(repo, %schema{} = struct) do
    root = root(repo, prefix(struct))
    schema_meta = %{schema: schema, source: Ecto.get_meta(struct, :source)}
    path = codec!(schema).path(%{path: root}, schema_meta, primary_key!(struct))

    with {:ok, rel} <- inside(root, path),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, Schema.dump(struct)) do
      {:ok, rel}
    end
  end

  defp primary_key!(struct) do
    key = Ecto.primary_key!(struct)

    if Enum.any?(key, fn {_field, value} -> is_nil(value) end),
      do: raise(Ecto.NoPrimaryKeyValueError, struct: struct),
      else: key
  end

  defp codec!(schema) do
    if Schema.git?(schema),
      do: Schema.codec(schema),
      else: raise(ArgumentError, "#{inspect(schema)} has no codec")
  end

  defp root(repo, prefix) do
    %{path: path} = repo |> adapter_meta() |> Adapter.repository(prefix)
    path
  end

  defp prefix(schema) when is_atom(schema), do: nil
  defp prefix(struct), do: Ecto.get_meta(struct, :prefix)

  @doc false
  def safe_relative(path) do
    case Path.safe_relative(path) do
      {:ok, rel} -> {:ok, rel}
      :error -> {:error, :unsafe_path}
    end
  end

  # A path from a primary key must not leave the repository through a `..`.
  @doc false
  def inside(root, path) do
    rel = Path.relative_to(path, root)

    case ".." in Path.split(path) or Path.safe_relative(rel) do
      {:ok, ^rel} -> {:ok, rel}
      _ -> {:error, :unsafe_path}
    end
  end
end
