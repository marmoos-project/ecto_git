defmodule GitStore do
  @moduledoc """
  Reads documents from a git repository, through an Ecto repo on
  `GitStore.Adapter`.

  Documents are written with the Ecto repo itself (`Repo.insert/2`,
  `Repo.update/2`, `Repo.delete/2`), which has no queries. Reading is here:

    * `read/4` - one document, by its path
    * `get/4` - a singleton document of a repository
    * `load/4` - a collection, sorted and paginated
    * `preload/4` - the collections of documents already read

  `move/4` moves a document to another collection or repository.

      {:ok, note} = GitStore.read(Repo, Note, "notes/tides.md")
      {:ok, notes} = GitStore.load(Repo, Notebook, :notes, order: :desc, limit: 10)
      {:ok, note} = GitStore.preload(Repo, note, :comments)

  The schemas are defined with `GitStore.Schema`; any other raises
  `ArgumentError`. With several repositories, the `:prefix` option, or a
  struct's `__meta__.prefix`, selects one: see `GitStore.Adapter`.
  """
  import GitStore.Utils

  alias GitStore.Adapter
  alias GitStore.Container
  alias GitStore.Media
  alias GitStore.Schema
  alias GitStore.Schema.Collection
  alias GitStore.Schema.Document

  require Logger

  @type read_error ::
          File.posix()
          | :unsafe_path
          | {:unsupported_api_version, term()}
          | {:invalid_data, String.t()}
          | term()

  @type write_error :: File.posix()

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

      {:ok, note} = GitStore.read(Repo, Note, "notes/tides.md")
      {:error, :enoent} = GitStore.read(Repo, Note, "notes/none.md")

  See [Getting started](getting-started.md).

  `repo` is the Repo module; its dynamic repo, if one is set, is the one read.

  The struct's prefix is the `:prefix` option, and its source the directory
  of `path` its primary key leaves: `notes/2026/03.md` of a document whose
  primary key is `"2026/03"` has the source `"notes"`, and is in the
  collection there, if any. A singleton, or a document whose primary key
  does not give its file name, keeps its schema's source. Collections are
  not read: see `load/4`.

  `path`, and the path the loaded primary key gives, are checked with
  `GitStore.Schema.validate_safe_path/1`: either unsafe is
  `{:error, :unsafe_path}`.

  Options:

    * `:prefix` - the repository, see `GitStore.Adapter.repository/2`
  """
  @spec read(module(), module(), Path.t(), [read_opt()]) ::
          {:ok, Ecto.Schema.t()} | {:error, read_error()}
  def read(repo, schema, path, opts \\ []) do
    prefix = Keyword.get(opts, :prefix, nil)

    with {:ok, rel} <- Schema.validate_safe_path(path),
         {:ok, string} <- File.read(Path.join(root(repo, prefix), rel)),
         {:ok, struct} <- Schema.load(schema, string),
         struct = Ecto.put_meta(struct, prefix: prefix, source: source_of(struct, rel)),
         :ok <- validate_document_path(struct) do
      {:ok, struct}
    end
  end

  @doc """
  Reads the singleton document `name` of the repo `repo_layout`, declared
  with `GitStore.Schema.Document.document/2` in its `repo/2` block, from the
  repository `:prefix` selects, with `read/4`.

      {:ok, settings} = GitStore.get(Repo, Notebook, :settings)

  See [Laying out a repository](repository-layout.md).

  Raises `ArgumentError` on an unknown document, or one whose schema is not
  a singleton.
  """
  @spec get(module(), module(), atom(), [read_opt()]) ::
          {:ok, Ecto.Schema.t()} | {:error, read_error()}
  def get(repo, repo_layout, name, opts \\ []) do
    schema = document!(repo_layout, name)
    schema_meta = %{schema: schema, source: schema.__schema__(:source)}
    codec = Schema.codec(schema)

    read(
      repo,
      schema,
      codec.path(%{path: ""}, schema_meta, []),
      opts
    )
  end

  @doc """
  Reads the collection `name` of `parent`, declared with
  `GitStore.Schema.Collection.collection/3`, with `read/4`: the documents
  directly in its directory (`GitStore.Schema.collection_dir/2`) with the
  codec's extension, sorted by file name. Their source is that directory.

      {:ok, notes} = GitStore.load(Repo, Notebook, :notes)
      {:ok, [latest]} = GitStore.load(Repo, note, :comments, order: :desc, limit: 1)

  See [Laying out a repository](repository-layout.md).

  `parent` is a document struct, in its repository, or a repo (see
  `GitStore.Schema.Repo.repo/2`), in the repository `:prefix` selects. A missing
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
          {:ok, [Ecto.Schema.t() | Media.t()]}
          | {:error, File.posix() | {Path.t(), read_error()}}
  def load(repo, parent, name, opts \\ []) do
    opts = load_opts!(opts, parent)

    parent
    |> Collection.fetch!(name)
    |> load_collection(repo, parent, name, opts)
  end

  @doc """
  Loads the collections `preloads` of `structs` with `load/4`, and puts
  them in their virtual fields, as `Repo.preload/3` does Ecto associations.

      {:ok, notes} = GitStore.preload(Repo, notes, :comments)

  See [Laying out a repository](repository-layout.md).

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

  @doc """
  Writes `struct` to the repository of its prefix, with
  `GitStore.Schema.dump/1`, at the path its codec gives from its source
  and primary key. Returns that path, relative to the repository.

  The file is neither staged nor committed: `Repo.insert/2` and
  `Repo.update/2` do that.
  """
  @spec write(module(), Ecto.Schema.t()) :: {:ok, Path.t()} | {:error, write_error()}
  def write(repo, %schema{} = struct) do
    root = root(repo, Container.prefix(struct))
    schema_meta = %{schema: schema, source: Ecto.get_meta(struct, :source)}
    codec = Schema.codec(schema)
    path = codec.path(%{path: root}, schema_meta, primary_key!(struct))

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, Schema.dump(struct)) do
      {:ok, Path.relative_to(path, root)}
    end
  end

  @typedoc """
  Where `move/4` moves a document:

    * `{:collection, parent, name}` - into the collection `name` of `parent`
      (a document struct, or a repo module for a collection at the root),
      which must be a collection of the document's schema. The repository is
      `parent`'s for a struct, the document's own for a module.
    * `{:prefix, prefix}` - to the same path in the repository `prefix`.
  """
  @type move_target :: {:collection, Ecto.Schema.t() | module(), atom()} | {:prefix, String.t()}

  @type move_opt ::
          {:replace, boolean()} | {:message, String.t()} | {:author, {String.t(), String.t()}}

  @doc """
  Moves the document `struct`, read from its repository, with its
  collections (the directory named after its file: comments, medias...), to
  `target` (see `t:move_target/0`), in one commit per repository touched, or
  as part of the caller's `Repo.transaction/2`. Its primary key does not
  change. Returns the document read at its new place, with its new source
  and prefix.

      # In the same repository, to the collection `:archive` of its layout
      {:ok, note} = GitStore.move(Repo, note, {:collection, Notebook, :archive})

      # To the same path in another repository
      {:ok, note} = GitStore.move(Repo, note, {:prefix, "notebook-bob"})

  The guide [Transactions and moves](transactions-and-moves.md) runs both, and
  shows what a failure between two repositories leaves.

  Within a repository, each file is renamed: git shows a rename, which
  `git log --follow` follows. LFS pointers move as they are.

  Between two repositories, the target is created by the move if it does not
  exist. LFS objects are per repository: the object of each moved pointer is
  copied from the source's cache to the target's, marked pending upload
  (`GitStore.LFS`), and the pointer copied. An object not in the source's
  cache is `{:error, {:not_cached, paths}}`, paths relative to the source,
  and nothing is written: fetching it is the caller's
  (`GitStore.Media.fetch/3`). A rollback restores both repositories; an
  object already copied stays in the target's cache.

  The target is written first, even when `replace: true` clears it, so it
  is committed first (`GitStore.Adapter`, "Transactions"): if the source's
  commit then fails, the document is in both, the source restored to its
  `HEAD`; never in neither.

  A target that holds the document, or files in its directory, is
  `{:error, :exists}`, and nothing is written; with `replace: true`, they
  are removed first. A document that is not there is `{:error, :enoent}`.

  Options:

    * `:replace` - defaults to `false`
    * `:message` - the commit message, defaults to `"move <from> to <to>"`
    * `:author` - as for a write (see `GitStore.Adapter`)

  Raises `ArgumentError` on a singleton (it has no primary key to keep), or
  on a collection that is not of the document's schema.
  """
  @spec move(module(), Ecto.Schema.t(), move_target(), [move_opt()]) ::
          {:ok, Ecto.Schema.t()}
          | {:error, :enoent | :exists | {:not_cached, [Path.t()]} | read_error()}
  def move(repo, %schema{} = struct, target, opts \\ []) do
    if Schema.singleton?(schema),
      do: raise(ArgumentError, "#{inspect(schema)} is a singleton: it cannot be moved")

    from_prefix = Container.prefix(struct)
    {to_prefix, to_source} = move_target!(struct, target)
    from = Document.path!(struct)
    to = struct |> Ecto.put_meta(source: to_source) |> Document.path!()

    meta = adapter_meta(repo)

    with :ok <-
           Adapter.move(
             Adapter.repository(meta, from_prefix),
             from,
             Adapter.repository(meta, to_prefix),
             to,
             opts
           ) do
      read(repo, schema, to, prefix: to_prefix)
    end
  end

  defp move_target!(%schema{} = struct, {:collection, parent, name}) do
    case Collection.fetch!(parent, name) do
      ^schema ->
        {Container.prefix(parent) || Container.prefix(struct),
         Schema.collection_dir(parent, name)}

      other ->
        raise ArgumentError,
              "#{inspect(name)} is a collection of #{inspect(other)}, not #{inspect(schema)}"
    end
  end

  defp move_target!(struct, {:prefix, prefix}) when is_binary(prefix),
    do: {prefix, Ecto.get_meta(struct, :source)}

  defp move_target!(_struct, target),
    do: raise(ArgumentError, "invalid move target: #{inspect(target)}")

  ###
  ### Priv
  ###
  defp load_collection(Media, repo, parent, name, opts) do
    media_opts =
      opts
      |> Map.take([:prefix, :order, :offset, :limit])
      |> Keyword.new()

    Media.list(repo, parent, name, media_opts)
  end

  defp load_collection(schema, repo, parent, name, opts) do
    ext = "." <> Schema.codec(schema).ext()
    root = root(repo, opts.prefix)

    dir = Schema.collection_dir(parent, name)

    with {:ok, files} <- ls(Path.join(root, dir)) do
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

  # The primary key comes from the file: its path must be safe too. Without
  # one, the document has no path.
  defp validate_document_path(struct) do
    if Enum.any?(Ecto.primary_key(struct), fn {_field, value} -> is_nil(value) end) do
      :ok
    else
      with {:ok, _rel} <- struct |> Document.path!() |> Schema.validate_safe_path(), do: :ok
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
    Schema.codec(schema).path(%{path: root}, %{schema: schema, source: ""}, fields)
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

  defp load_opts!(opts, parent) do
    opts =
      Keyword.validate!(opts,
        prefix: Container.prefix(parent),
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

  defp primary_key!(struct) do
    key = Ecto.primary_key!(struct)

    if Enum.any?(key, fn {_field, value} -> is_nil(value) end),
      do: raise(Ecto.NoPrimaryKeyValueError, struct: struct),
      else: key
  end

  defp root(repo, prefix) do
    %{path: path} =
      repo
      |> adapter_meta()
      |> Adapter.repository(prefix)

    path
  end
end
