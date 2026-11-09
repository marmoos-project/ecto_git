defmodule GitStore do
  @moduledoc """
  Models stored as files in a git repository, through an Ecto repo on
  `GitStore.Adapter`.

  This module reads and writes the files; `GitStore.Schema.load/2` and
  `GitStore.Schema.dump/1` turn them into structs and back, with the
  schema's codec. A schema without a codec in its context raises
  `ArgumentError`.

  The repository is the one `GitStore.Adapter.repository/2`
  selects: a `:prefix` option of `read/4`, or a struct's
  `__meta__.prefix`.
  """

  alias GitStore.Adapter
  alias GitStore.Gitmodules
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

  @type load_error ::
          {:not_fetched, String.t()}
          | File.posix()
          | Gitmodules.parse_error()
          | Gitmodules.link_error()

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

  The `GitStore.Schema.dir_field/1`, if the schema has one, is set to
  the directory of `path`, and the struct's prefix to the `:prefix` option.
  Relations are not read: see `load/4`.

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
      {:ok, struct |> put_dir(rel) |> Ecto.put_meta(prefix: prefix)}
    end
  end

  defp put_dir(%schema{} = struct, rel) do
    case Schema.dir_field(schema) do
      nil -> struct
      field -> Map.put(struct, field, rel_dirname(rel))
    end
  end

  # The repository's root is "", which `Path.join/1` skips.
  defp rel_dirname(rel) do
    case Path.dirname(rel) do
      "." -> ""
      dir -> dir
    end
  end

  @doc """
  Reads the relation `relation` of `parent`, declared with
  `GitStore.Schema.has_many/3` or `belongs_to/3`, with `read/4`.

  `parent` is a struct, in its repository, or, for a `has_many` relation, a
  schema, whose relation is at the root of the repository. A `has_many`
  relation is a list, a `belongs_to` one a struct, or `nil`:

    * `has_many`, `layout: :dir` - the documents directly in the relation's
      directory, `GitStore.Schema.relation_dir/2`, with the codec's
      extension, by file name. A missing directory is an empty relation, an
      unsafe one `{:error, :unsafe_path}`.
    * `has_many`, `layout: :submodule` - the root documents of the
      repositories linked by the submodules directly under the relation's
      path, by submodule name.
    * `belongs_to`, `layout: :dir` - the document whose `has_many` directory
      (the inverse relation's) `parent` is in, if `parent`'s directory field
      is one. It must be at a fixed path: its primary key fields, but the
      directory field, have defaults. An inverse with a `:path_key` cannot be
      loaded: its directory does not give the parent back.
    * `belongs_to`, `layout: :submodule` - the root document of the
      repository linked by the submodule at the relation's path.

  A submodule's repository is next to `parent`'s: see
  `GitStore.Gitmodules`. If it is not there, it has not been
  fetched: the error is `{:not_fetched, id}`. A missing root document there,
  or a missing parent document, is a read error.

  Options:

    * `:prefix` - the repository, defaults to a struct parent's prefix
    * `:order` - `:asc` (default) or `:desc`, the order of a `has_many`
      relation's file or submodule names
    * `:offset` - the number of documents of a `has_many` relation skipped,
      after sorting, defaults to `0`
    * `:limit` - the maximum number of documents of a `has_many` relation
      read, defaults to all
    * `:ignore_errors` - when `false` (default), stops at the first document
      of a `has_many` relation that cannot be read, returning
      `{:error, {path, reason}}`, `path` its file or submodule path; when
      `true`, skips it. Either way, a warning is logged.

  A `.gitmodules` that cannot be read or holds an unsafe link is
  `{:error, {".gitmodules", reason}}`, see `GitStore.Gitmodules.links/1`.

  Raises `ArgumentError` on an unknown relation, an invalid option, a
  `belongs_to` relation of a schema rather than a struct, a `belongs_to`
  relation with `layout: :dir` without an inverse, whose inverse has a
  `:path_key`, or whose parent is not at a fixed path, and a `:path_key`
  relation of a schema rather than a struct.
  """
  @spec load(module(), Ecto.Schema.t() | module(), atom(), [load_opt()]) ::
          {:ok, [Ecto.Schema.t()] | Ecto.Schema.t() | nil}
          | {:error, File.posix() | :unsafe_path | {Path.t(), read_error() | load_error()}}
  def load(repo, parent, relation, opts \\ []) do
    schema = if is_atom(parent), do: parent, else: parent.__struct__
    related = relation!(schema, relation)
    opts = load_opts!(opts, parent)

    if related.cardinality == :one and is_atom(parent) do
      raise ArgumentError,
            "#{inspect(schema)}.#{relation} is a belongs_to relation: it needs a struct"
    end

    load_relation(repo, parent, Map.put(related, :name, relation), opts)
  end

  defp relation!(schema, relation) do
    case Schema.relations(schema) do
      %{^relation => related} ->
        related

      _ ->
        raise ArgumentError, "#{inspect(schema)} has no relation #{inspect(relation)}"
    end
  end

  defp load_relation(repo, parent, %{cardinality: :many, layout: :dir} = related, opts) do
    %{schema: schema} = related
    ext = "." <> codec!(schema).ext()
    root = root(repo, opts.prefix)

    with {:ok, dir} <- relation_dir(parent, related),
         {:ok, files} <- ls(Path.join(root, dir)) do
      files
      |> Enum.filter(&(Path.extname(&1) == ext and File.regular?(Path.join([root, dir, &1]))))
      |> page(opts)
      |> Enum.map(&Path.join(dir, &1))
      |> read_all(fn rel -> read(repo, schema, rel, prefix: opts.prefix) end, opts)
    end
  end

  defp load_relation(repo, _parent, %{cardinality: :many, layout: :submodule} = related, opts) do
    %{schema: schema, path: path} = related

    with {:ok, links} <- links(repo, opts.prefix) do
      links
      |> Enum.filter(fn {link, _id} -> Path.dirname(link) == path end)
      |> Map.new(fn {link, id} -> {Path.basename(link), id} end)
      |> Map.keys()
      |> page(opts)
      |> Enum.map(&Path.join(path, &1))
      |> read_all(fn link -> read_linked(repo, schema, Map.fetch!(links, link)) end, opts)
    end
  end

  defp load_relation(repo, _parent, %{cardinality: :one, layout: :submodule} = related, opts) do
    %{schema: schema, path: path} = related

    with {:ok, links} <- links(repo, opts.prefix) do
      case links do
        %{^path => id} ->
          with {:error, reason} <- read_linked(repo, schema, id), do: {:error, {path, reason}}

        _ ->
          {:ok, nil}
      end
    end
  end

  defp load_relation(repo, %schema{} = parent, %{cardinality: :one, layout: :dir} = related, opts) do
    dir = Map.fetch!(parent, Schema.dir_field(schema))

    case parent_of(dir, has_many_path!(schema, related)) do
      nil ->
        {:ok, nil}

      parent_dir ->
        rel = fixed_path!(root(repo, opts.prefix), related.schema, parent_dir)

        if rel_dirname(rel) == parent_dir do
          with {:error, reason} <- read(repo, related.schema, rel, prefix: opts.prefix),
               do: {:error, {rel, reason}}
        else
          {:ok, nil}
        end
    end
  end

  # A schema's relation is at the root of the repository.
  defp relation_dir(parent, %{name: name} = related) when is_atom(parent) do
    if related.path_key do
      raise ArgumentError,
            "#{inspect(parent)}.#{name} has a :path_key: loading it needs a struct"
    end

    safe_relative(related.path)
  end

  defp relation_dir(parent, %{name: name}), do: Schema.relation_dir(parent, name)

  # The directory the parent's has_many relation keeps this document in.
  defp has_many_path!(schema, %{name: name, schema: parent}) do
    case Schema.inverse(schema, name) do
      {:ok, inverse} when inverse != nil ->
        case Schema.relations(parent)[inverse] do
          %{path_key: nil, path: path} ->
            path

          %{path_key: path_key} ->
            raise ArgumentError,
                  "cannot load #{inspect(schema)}.#{name}: #{inspect(parent)}.#{inverse} " <>
                    "has a :path_key (#{inspect(path_key)}), its directory does not give " <>
                    "the parent back"
        end

      other ->
        raise ArgumentError,
              "cannot load #{inspect(schema)}.#{name}: no inverse relation in " <>
                "#{inspect(parent)} (#{inspect(other)})"
    end
  end

  # The directory of the document whose relation directory is `dir`, nil if
  # `dir` is not one.
  defp parent_of(dir, subdir) do
    dir = Path.split(dir)
    subdir = Path.split(subdir)
    {parent, tail} = Enum.split(dir, max(length(dir) - length(subdir), 0))

    # The repository's root is "", which `Path.join/1` skips.
    if tail == subdir, do: Path.join(["" | parent]), else: nil
  end

  # The path of `schema`'s document in `dir`, from its primary key defaults.
  defp fixed_path!(root, schema, dir) do
    dir_field = Schema.dir_field(schema)
    defaults = struct(schema)

    fields =
      for field <- schema.__schema__(:primary_key) do
        value = if field == dir_field, do: dir, else: Map.fetch!(defaults, field)

        if is_nil(value) do
          raise ArgumentError,
                "#{inspect(schema)} is not at a fixed path: #{field} has no default"
        end

        {field, value}
      end

    schema_meta = %{schema: schema, source: schema.__schema__(:source)}
    path = codec!(schema).path(%{path: root}, schema_meta, fields)

    case inside(root, path) do
      {:ok, rel} -> rel
      {:error, :unsafe_path} -> raise ArgumentError, "unsafe path: #{inspect(path)}"
    end
  end

  # The root document of the repository `id`, next to this one.
  defp read_linked(repo, schema, id) do
    root = root(repo, id)

    if File.dir?(root),
      do: read(repo, schema, fixed_path!(root, schema, ""), prefix: id),
      else: {:error, {:not_fetched, id}}
  end

  defp links(repo, prefix) do
    with {:ok, modules} <- Gitmodules.read(root(repo, prefix)),
         {:ok, links} <- Gitmodules.links(modules) do
      {:ok, links}
    else
      {:error, reason} -> {:error, {Gitmodules.file_name(), reason}}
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

  @doc """
  Links `parent` to `target` through `parent`'s relation `relation`, declared
  with `layout: :submodule`, and `target` back to `parent` through the
  inverse relation, if there is one (see `GitStore.Schema.inverse/2`).

  Each side is a gitlink to the other's repository `HEAD`, with its
  `.gitmodules` section and an empty directory: at the relation's path for a
  `belongs_to`, at `<path>/<id>` for a `has_many`, `id` the other side's
  prefix. A `belongs_to` already linked to another repository is unlinked
  first, and so is the inverse side in that repository, if it has been
  fetched.

  Both structs must have a prefix, their repository, and `target`'s must have
  a commit. Everything is written in one transaction: each repository gets a
  commit, with `:message` if given.

  Returns `{:error, {:not_fetched, id}}` if a repository is not in the root.
  Raises `ArgumentError` on a relation that is not a `:submodule` one: a
  `layout: :dir` document is linked by its directory field, through
  `Repo.insert/2`.
  """
  @spec link(module(), Ecto.Schema.t(), atom(), Ecto.Schema.t(), keyword()) ::
          :ok | {:error, {:not_fetched, String.t()}}
  def link(repo, parent, relation, target, opts \\ []) do
    %{schema: related} = related_relation = submodule_relation!(parent, relation)

    unless is_struct(target, related),
      do: raise(ArgumentError, "expected a #{inspect(related)}, got: #{inspect(target)}")

    parent_id = prefix!(parent)
    target_id = prefix!(target)
    if parent_id == target_id, do: raise(ArgumentError, "cannot link #{parent_id} to itself")
    back = back!(parent.__struct__, relation)

    with :ok <- fetched(repo, [parent_id, target_id]) do
      transaction(repo, opts, fn meta ->
        link_side!(meta, parent_id, related_relation, back, target_id)

        if back do
          back_relation = Schema.relations(related)[back]
          link_side!(meta, target_id, back_relation, relation, parent_id)
        end
      end)
    end
  end

  @doc """
  Removes the link of `parent`'s relation `relation`, declared with
  `layout: :submodule`, and the inverse link, as `link/5` sets them.

  For a `has_many` relation, `target` is the linked struct; for a
  `belongs_to`, it is not needed. Unlinking what is not linked does nothing.
  The inverse side is left alone if its repository has not been fetched.

  Raises `ArgumentError` as `link/5` does, and on a `has_many` relation
  without a `target`.
  """
  @spec unlink(module(), Ecto.Schema.t(), atom(), Ecto.Schema.t() | nil, keyword()) ::
          :ok | {:error, {:not_fetched, String.t()}}
  def unlink(repo, parent, relation, target \\ nil, opts \\ []) do
    related_relation = submodule_relation!(parent, relation)
    parent_id = prefix!(parent)
    back = back!(parent.__struct__, relation)

    target_id =
      case {related_relation.cardinality, target} do
        {:many, nil} -> raise ArgumentError, "unlink/5 of a has_many relation needs a target"
        {_, nil} -> nil
        {_, target} -> prefix!(target)
      end

    with :ok <- fetched(repo, [parent_id]) do
      transaction(repo, opts, fn meta ->
        target_id = target_id || current_link(meta, parent_id, related_relation.path)

        if target_id do
          unlink_side!(meta, parent_id, related_relation, target_id)

          if back && fetched?(meta, target_id) do
            back_relation = Schema.relations(related_relation.schema)[back]
            unlink_side!(meta, target_id, back_relation, parent_id)
          end
        end
      end)
    end
  end

  # One side of a link: its gitlink, replacing a belongs_to's previous one and
  # the inverse side of that.
  defp link_side!(meta, owner_id, relation, back, other_id) do
    if relation.cardinality == :one do
      case current_link(meta, owner_id, relation.path) do
        old when old in [nil, other_id] ->
          :ok

        old ->
          if back && fetched?(meta, old) do
            back_relation = Schema.relations(relation.schema)[back]
            unlink_side!(meta, old, back_relation, owner_id)
          end
      end
    end

    path = link_path(relation, other_id)

    # Already linked: the gitlink keeps the commit it recorded.
    if current_link(meta, owner_id, path) != other_id do
      Adapter.put_links!(
        repository(meta, owner_id),
        %{path => other_id},
        "link #{path} to #{other_id}"
      )
    end

    :ok
  end

  # A belongs_to side is only unlinked from the repository it links to.
  defp unlink_side!(meta, owner_id, relation, other_id) do
    path = link_path(relation, other_id)

    if current_link(meta, owner_id, path) == other_id do
      Adapter.put_links!(repository(meta, owner_id), %{path => nil}, "unlink #{path}")
    end

    :ok
  end

  defp link_path(%{cardinality: :one, path: path}, _id), do: path
  defp link_path(%{cardinality: :many, path: path}, id), do: Path.join(path, id)

  defp current_link(meta, id, path) do
    with {:ok, modules} <- Gitmodules.read(repository(meta, id).path),
         {:ok, links} <- Gitmodules.links(modules) do
      Map.get(links, path)
    else
      {:error, reason} -> raise "cannot read the links of #{id}: #{inspect(reason)}"
    end
  end

  defp submodule_relation!(%schema{}, relation) do
    case relation!(schema, relation) do
      %{layout: :submodule} = related ->
        related

      _ ->
        raise ArgumentError,
              "#{inspect(schema)}.#{relation} is not a :submodule relation: a layout: :dir " <>
                "document is linked by its directory field"
    end
  end

  defp back!(schema, relation) do
    case Schema.inverse(schema, relation) do
      {:ok, back} ->
        back

      {:error, reason} ->
        raise ArgumentError, "#{inspect(schema)}.#{relation}: #{inspect(reason)}"
    end
  end

  defp prefix!(struct) do
    case prefix(struct) do
      nil ->
        raise ArgumentError, "#{inspect(struct.__struct__)} has no prefix: it is in no repository"

      prefix ->
        prefix
    end
  end

  defp fetched(repo, ids) do
    meta = adapter_meta(repo)

    case Enum.find(ids, &(not fetched?(meta, &1))) do
      nil -> :ok
      id -> {:error, {:not_fetched, id}}
    end
  end

  defp fetched?(meta, id), do: File.dir?(Path.join(repository(meta, id).path, ".git"))

  defp repository(meta, id), do: Adapter.repository(meta, id)

  @doc false
  def adapter_meta(repo), do: Ecto.Adapter.lookup_meta(repo.get_dynamic_repo())

  # The adapter's transaction, through the Repo: nested in the caller's, if
  # any. Raises what `fun` raises, after the rollback.
  defp transaction(repo, opts, fun) do
    meta = adapter_meta(repo)
    {:ok, _} = repo.transaction(fn -> fun.(meta) end, Keyword.take(opts, [:message]))
    :ok
  end

  @doc """
  Loads the relations `preloads` of `structs` with `load/4`, and puts them in
  their virtual fields, as `Repo.preload/3` does Ecto associations.

  `structs` is a struct, a list of structs, or `nil`. `preloads` is a
  relation name, or a list of them, each possibly with the relations to
  preload in turn: `[:logbook, ship: [owner: :ships]]`. A relation already
  loaded is loaded again.

  `opts` are `load/4`'s, but `:prefix`: each struct is read in its own
  repository. They apply to every relation, nested ones too.

  Errors are `{:error, {relation, reason}}`, nested as the relations are.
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
  `GitStore.Schema.dump/1`, at the path its codec gives from its
  primary key. Returns that path, relative to the repository.

  The file is neither staged nor committed: `Repo.insert/2` and
  `Repo.update/2` do that.
  """
  @spec write(module(), Ecto.Schema.t()) :: {:ok, Path.t()} | {:error, write_error()}
  def write(repo, %schema{} = struct) do
    root = root(repo, prefix(struct))
    schema_meta = %{schema: schema, source: schema.__schema__(:source)}
    path = codec!(schema).path(%{path: root}, schema_meta, primary_key!(struct))

    with {:ok, rel} <- inside(root, path),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, Schema.dump(struct)) do
      {:ok, rel}
    end
  end

  # A nil directory field falls back to the source.
  defp primary_key!(%schema{} = struct) do
    key = Ecto.primary_key!(struct)
    dir_field = Schema.dir_field(schema)

    if Enum.any?(key, fn {field, value} -> is_nil(value) and field != dir_field end),
      do: raise(Ecto.NoPrimaryKeyValueError, struct: struct),
      else: key
  end

  defp codec!(schema) do
    case Schema.context(schema) do
      %{codec: codec} when codec != nil -> codec
      _ -> raise ArgumentError, "#{inspect(schema)} has no codec"
    end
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
