defmodule GitStore.Schema do
  @moduledoc """
  Defines documents stored in git, and repositories laying them out.

  `timestamps()` are `:utc_datetime_usec` (`@timestamps_opts`).

  Options of `use GitStore.Schema`:

    * `:codec` - the `GitStore.Codec` storing its documents:
      `GitStore.Codec.Markdown` (default), markdown with a YAML front
      matter, or `GitStore.Codec.Yaml`, a plain YAML file for a document
      without a body
    * `:collision` and `:rekey` - a document schema's collision
      sensibility: see [Collision sensibility](#module-collision-sensibility)

  A module defines either a document, with `GitStore.Schema.Document.document/2`
  and a block, or a repository, with `GitStore.Schema.Repo.repo/2`. Collections
  are declared in either with `GitStore.Schema.Collection.collection/2`; both
  are a `GitStore.Container`, as is a document struct.

  ## Documents

  `document "notes" do ... end` defines an Ecto schema, whose `@primary_key`
  is:

    * `:singleton` - none of its own: the only document of its schema in a
      repository, at `<name>.<ext>` at its root, `name` being the source
      (`document "meta"` is `meta.md`). Ecto still needs a primary key: it is
      the hidden boolean field `:__singleton__`, never stored
    * anything else, unset too, is left to Ecto: the adapter generates
      `:binary_id` keys (UUIDs), not `:id` ones. For a key generated from
      the creation time, see `GitStore.Timestamp`

  Any other document is at `<source>/<primary key fields joined by _>.<ext>`,
  relative to its repository's root. The source is the struct's
  `__meta__.source`: the schema's, or the directory of the collection the
  document is in (see [Collections](#module-collections)).

  The schema publishes how it is stored through `__git_schema__/1`, which
  `type/1`, `singleton?/1`, `codec/1`,
  `GitStore.Schema.Document.api_version/1`, `body_field/1` and
  `collections/1` read: its codec and api version, and what its block
  declares with `body/1` and `collection/2`. The adapter only stores such
  schemas. (Ecto's `@schema_context` cannot hold them: Ecto copies it into
  the struct's `__meta__` before the block runs.)

  `__git_schema__/1` answers, for any module defined here, `:type`,
  `:collections`, `:collection_dirs`, `:documents` and `:singleton`, which
  code dispatching on
  either type (as `GitStore.Container`) relies on. A document also answers
  `:body`, `:codec` and `:version`; a repo `:name`.

  These functions, and those of `GitStore` and `GitStore.Media`, take only
  modules defined with `document/2` or `repo/2` (and their structs):
  anything else, as an `embedded_schema` or a plain Ecto schema, is not
  checked for and raises `UndefinedFunctionError`. Only the entry points
  given a module from outside check it, with `document!/1` or `repo!/1`:
  `GitStore.Adapter`, `GitStore.Reference` and `GitStore.GitRepo`.

  ## Repositories

  `repo "ship" do ... end` lays out one git repository, and holds nothing
  else than:

    * `document(name, Schema)` - the singleton document `Schema`, at the root
    * `collection(name, Schema)` - the directory `<name>` at the root, of
      `Schema` documents

  A repo is not an Ecto schema: `__git_schema__/1` publishes its name,
  documents and collections, which `type/1`, `documents/1` and
  `collections/1` read. `GitStore.get/4` reads its documents, and
  `GitStore.load/4` its collections, in the repository its `:prefix` selects.

  ## Collections

  In a `document/2` block, `collection(name, Schema)` declares a directory of
  `Schema` documents belonging to this one, `<name>` in the directory named
  after the document's file without its extension: `logbook/1.md` keeps its
  `:comments` in `logbook/1/comments`, `meta.md` in `meta/comments`. In a
  repo, it is `<name>` at the root. `collection(name, Schema, dir: "...")`
  gives another directory than `<name>`, in the same place:
  `dir: "media/photos"` in a log entry is `logbook/1/media/photos`.

  `collection_dir/2` gives it. The collection's documents have that
  directory as their source: `cast_parent/3` sets it, `GitStore.load/4`
  reads them, and `Repo.insert/2` writes one there. An update changing a
  document's primary key moves its collections along.

  `collection(name, GitStore.Media)` declares a media collection instead: a
  directory of plain files, written and read with `GitStore.Media`.

  In a document, it also defines the virtual field `name`, not loaded until
  `GitStore.preload/4` loads it, as an Ecto association's. Ecto knows nothing
  else of it: it is not in `__schema__(:associations)`, and
  `Repo.preload/3`, `cast_assoc/3` and `put_assoc/4` do not handle it.

  ## Collision sensibility

  Two writers of a repository may each create a document on their side
  (see `GitStore.Consensus.Sensibility`). How bad it is if both create the
  same path is a sensibility: `:free` (giving one of them another key
  resolves it), `:branch` (a person merges) or `:forbid` (not acceptable),
  in that order.

  The most specific declaration wins, for each place a schema is used:

    1. the place: `collection(:logbook, LogEntry, collision: :free)` in a
       repo or document block, `document(:meta, Meta, collision: :branch)`
       in a repo block
    2. the schema: `use GitStore.Schema, collision: :free`
    3. inferred, by `collision/1`:

  | Schema | Default |
  |---|---|
  | `@primary_key :singleton` | `:forbid` |
  | an autogenerated key: `:binary_id`, the unset `@primary_key`, or a `GitStore.Timestamp` with `autogenerate: true` | `:free` |
  | any other key (given by the caller) | `:branch` |
  | a `GitStore.Media` collection at a repository's root | `:branch` |
  | a `GitStore.Media` collection of a document | the document's |

  `repo "ship", collision: :forbid do ... end` gives the sensibility of a
  path no schema of the layout describes, `:branch` by default.

  `rekey:` (`use GitStore.Schema, rekey: false`, or on a collection) says
  whether a colliding `:free` document may be given another key at
  integration; `rekey?/1` defaults it to `true` for an autogenerated key,
  `false` otherwise. Set it `false` on a schema whose ids are referred to,
  by other documents or outside git. A media collection takes no `rekey:`.

  Options are checked at compile time. `__git_schema__/1` publishes the
  declarations: `:collision` and `:rekey` (`nil` when not declared) and
  `:places`, by name, what a place overrides.

  ## Path safety

  A path in a repository is safe when it stays inside it, and out of its
  `.git` directory: `validate_safe_path/1` checks it. It is checked only
  where a path comes from outside:

    * by the developer, on any path or primary key from a user: a media
      path, a document's id, a `:source`...
    * by `GitStore.read/3`, hence `GitStore.load/4`, on the path it reads,
      and on the path the loaded document's primary key gives, since it
      comes from the file

  Anything else assumes the paths it is given, and those it derives from a
  struct's source and primary key, are safe: `collection_dir/2`,
  `GitStore.write/2`, `Repo.insert/2` and the other writes, and
  `GitStore.Media`. A collection's name is checked by `collection/2`, at
  compile time.
  """
  alias GitStore.Adapter
  alias GitStore.Codec.Markdown
  alias GitStore.Container
  alias GitStore.Schema.Collection
  alias GitStore.Schema.Document
  alias GitStore.Utils

  defmacro __using__(opts) do
    codec = Keyword.get(opts, :codec, Markdown)

    places =
      __place_opts__!("use GitStore.Schema", Keyword.delete(opts, :codec), [:collision, :rekey])

    quote do
      use Ecto.Schema

      # timestamps() are UTC, with microseconds, in every model.
      @timestamps_opts [type: :utc_datetime_usec]

      import Ecto.Schema, only: [embedded_schema: 1]
      import GitStore.Schema.Document, only: [document: 2, document: 3, body: 1]
      import GitStore.Schema.Repo, only: [repo: 2, repo: 3]
      import GitStore.Schema.Collection, only: [collection: 2, collection: 3]

      # {:document, source} or {:repo, name}, once defined.
      @__git_schema__ nil
      @__git_codec__ unquote(codec)
      # Declared with `use`, nil otherwise: see collision/1 and rekey?/1.
      @__git_collision__ unquote(places[:collision])
      @__git_rekey__ unquote(places[:rekey])
      # By declared name, what the place overrides: %{collision:, rekey:}.
      Module.register_attribute(__MODULE__, :__git_places__, accumulate: true)
      Module.register_attribute(__MODULE__, :__git_collections__, accumulate: true)
      Module.register_attribute(__MODULE__, :__git_collection_dirs__, accumulate: true)
      Module.register_attribute(__MODULE__, :__git_lfs_thresholds__, accumulate: true)
      Module.register_attribute(__MODULE__, :__git_documents__, accumulate: true)
    end
  end

  @doc """
  What `module` defines: `:document` with `document/2`, `:repo` with
  `repo/2`.
  """
  @spec type(module()) :: :document | :repo
  def type(module), do: git_schema(module, :type)

  @doc """
  `module` if it is defined with `document/2`. Raises `ArgumentError`
  otherwise, as for an Ecto schema, an `embedded_schema`, `nil` or a
  missing module.
  """
  @spec document!(module()) :: module()
  def document!(module), do: type!(module, :document)

  @doc """
  `module` if it is defined with `repo/2`. Raises `ArgumentError`
  otherwise, as for a document, `nil` or a missing module.
  """
  @spec repo!(module()) :: module()
  def repo!(module), do: type!(module, :repo)

  defp type!(module, type) do
    if is_atom(module) and Code.ensure_loaded?(module) and
         function_exported?(module, :__git_schema__, 1) and type(module) == type,
       do: module,
       else: raise(ArgumentError, "#{inspect(module)} is not a #{type}")
  end

  @doc """
  Whether `schema` is a singleton document, with `@primary_key :singleton`.
  """
  @spec singleton?(module()) :: boolean()
  def singleton?(schema), do: git_schema(schema, :singleton)

  @doc """
  The collision sensibility of `schema`, for every place it is used that
  does not override it: see [Collision sensibility](#module-collision-sensibility).
  For a document schema, the one `use GitStore.Schema, collision: ...`
  declares, else the inferred default; for a repo, that of a path no schema
  of its layout describes, `:branch` unless `repo/3` declares one.
  """
  @spec collision(module()) :: GitStore.Consensus.Sensibility.t()
  def collision(module) do
    case {type(module), git_schema(module, :collision)} do
      {_type, collision} when collision != nil -> collision
      {:repo, nil} -> :branch
      {:document, nil} -> inferred_collision(module)
    end
  end

  defp inferred_collision(schema) do
    cond do
      singleton?(schema) -> :forbid
      autogenerated?(schema) -> :free
      true -> :branch
    end
  end

  @doc """
  Whether a colliding `:free` document of the document schema `schema` may be
  given another key at integration: the `rekey:` that `use GitStore.Schema`
  declares, else whether its key is autogenerated. See
  [Collision sensibility](#module-collision-sensibility).
  """
  @spec rekey?(module()) :: boolean()
  def rekey?(schema) do
    case git_schema(document!(schema), :rekey) do
      nil -> autogenerated?(schema)
      rekey -> rekey
    end
  end

  # A single primary key field the adapter generates (:binary_id, or the
  # unset @primary_key's :id), or a GitStore.Timestamp generated on insert.
  defp autogenerated?(schema) do
    case schema.__schema__(:primary_key) do
      [field] ->
        match?({^field, _source, _type}, schema.__schema__(:autogenerate_id)) or
          (match?({:parameterized, {GitStore.Timestamp, _}}, schema.__schema__(:type, field)) and
             List.keymember?(schema.__schema__(:autogenerate), [field], 0))

      _fields ->
        false
    end
  end

  @doc false
  # The collision options of a declaration, validated: a keyword list of
  # those in `allowed` that are given.
  def __place_opts__!(what, opts, allowed) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "#{what} needs a keyword list, got: #{inspect(opts)}")

    Enum.map(opts, fn
      {:collision, value} = opt when value in [:free, :branch, :forbid] ->
        allowed!(what, opt, allowed)

      {:rekey, value} = opt when is_boolean(value) ->
        allowed!(what, opt, allowed)

      {key, value} when key in [:collision, :rekey] ->
        raise ArgumentError, "#{what} #{inspect(key)}: invalid value #{inspect(value)}"

      {key, _value} ->
        raise ArgumentError, "#{what}: unknown option #{inspect(key)}"
    end)
  end

  defp allowed!(what, {key, _value} = opt, allowed) do
    if key in allowed,
      do: opt,
      else: raise(ArgumentError, "#{what}: unknown option #{inspect(key)}")
  end

  @doc """
  The codec of the document `schema`, from `use GitStore.Schema, codec: ...`,
  `GitStore.Codec.Markdown` by default.
  """
  @spec codec(module()) :: module()
  def codec(schema), do: git_schema(schema, :codec)

  @doc """
  The field holding the body of `schema`'s documents, declared by `body/1`,
  `nil` if none.
  """
  @spec body_field(module()) :: atom() | nil
  def body_field(schema), do: git_schema(schema, :body)

  @doc """
  The collections of a document schema or struct, or of a repo, by name:
  their schema. See `GitStore.Container`.
  """
  @spec collections(Container.t()) :: %{atom() => module()}
  defdelegate collections(container), to: Container

  @doc """
  The singleton documents of a repo, by name: their schema; none for a
  document. See `GitStore.Container`.
  """
  @spec documents(Container.t()) :: %{atom() => module()}
  defdelegate documents(container), to: Container

  @doc """
  The directory of the collection `name` of `parent`, a document struct or
  a repo, relative to the repository's root: see
  [Collections](#module-collections).

  The directory is assumed safe (see [Path safety](#module-path-safety)): a
  repo's always is, a struct's is as safe as its own path.

  Raises `ArgumentError` on an unknown collection, a module that is not a
  repo, or a struct without its primary key.
  """
  @spec collection_dir(Ecto.Schema.t() | module(), atom()) :: Path.t()
  defdelegate collection_dir(parent, name), to: Container

  @doc """
  Puts in `struct` the metadata of a document of the collection `name` of
  `parent`, a document struct or a repo: its `:source` is the collection's
  directory (see `collection_dir/2`), its `:prefix` the parent's, `nil` for
  a repo, so that `Repo.insert/2` writes it there.

  Raises `ArgumentError` on an unknown collection, a struct of another
  schema than the collection's, or a parent struct without its primary key.
  """
  @spec cast_parent(Ecto.Schema.t(), atom(), Container.t()) :: Ecto.Schema.t()
  def cast_parent(%schema{} = struct, name, parent) do
    case Collection.fetch!(parent, name) do
      ^schema ->
        Ecto.put_meta(struct,
          source: collection_dir(parent, name),
          prefix: Container.prefix(parent)
        )

      expected ->
        raise ArgumentError,
              "#{inspect(Container.module(parent))}.#{name} holds #{inspect(expected)}, " <>
                "not #{inspect(schema)}"
    end
  end

  @doc """
  `path`, relative and normalized, if it is safe: see
  [Path safety](#module-path-safety). `{:error, :unsafe_path}` if it is
  absolute, empty or `"."`, or has a `..` or a `.git` segment (in any case).
  """
  @spec validate_safe_path(Path.t()) :: {:ok, Path.t()} | {:error, :unsafe_path}
  defdelegate validate_safe_path(path), to: Utils, as: :safe_dir

  @doc """
  The path of a document: `root`, then `source`, then the primary key
  fields, joined by `_`, with the extension `ext`. A singleton's is `root`,
  then `<source>.<ext>`. A `DateTime` is written in the ISO 8601 basic
  format, `20261111T103000Z`, which a file name can hold.
  """
  @spec path(map(), map(), keyword(), String.t()) :: Path.t()
  def path(%{path: root}, %{schema: schema, source: source}, fields, ext) do
    if singleton?(schema) do
      Path.join(root, "#{source}.#{ext}")
    else
      filename =
        :primary_key
        |> schema.__schema__()
        |> Enum.map_join("_", &segment(Keyword.fetch!(fields, &1)))

      Path.join([root, source, "#{filename}.#{ext}"])
    end
  end

  ###
  ### Helpers for shared schema types
  ###

  # A module defines one document or one repo.
  @doc false
  def __define__!(module, type, name) do
    if Module.get_attribute(module, :__git_schema__),
      do: raise(ArgumentError, "#{inspect(module)} already defines a document or a repo")

    Module.put_attribute(module, :__git_schema__, {type, name})
  end

  # Names are unique among a module's documents and collections.
  @doc false
  def __declare__!(module, attribute, what, name, schema) do
    unless directory_name?(name),
      do: raise(ArgumentError, "#{what} needs a directory name, got: #{inspect(name)}")

    unless is_atom(schema) and schema not in [nil, true, false],
      do: raise(ArgumentError, "#{what} needs a schema module, got: #{inspect(schema)}")

    declared =
      Module.get_attribute(module, :__git_collections__) ++
        Module.get_attribute(module, :__git_documents__)

    if List.keymember?(declared, name, 0),
      do: raise(ArgumentError, "#{inspect(name)} declared twice in #{inspect(module)}")

    Module.put_attribute(module, attribute, {name, schema})
  end

  ###
  ### Private
  ###

  # A single directory name, as an atom.
  defp directory_name?(name) when is_atom(name) and name not in [nil, true, false] do
    dir = Atom.to_string(name)

    dir != "" and
      Path.basename(dir) == dir and
      not String.starts_with?(dir, ".")
  end

  defp directory_name?(_name), do: false

  defp segment(%DateTime{} = at), do: DateTime.to_iso8601(at, :basic)
  defp segment(value), do: to_string(value)

  @doc """
  Dumps a schema struct as a document, with the schema's codec.

  Fields go through the git adapter's dumpers, as in `Repo.insert/2`, so both
  write the same document. The schema's `api_version` is added at the top
  level. Embeds are dumped recursively, `nil` values are left out, and so
  is a singleton's hidden primary key. The schema's
  `body_field/1` is written as the document body; an embed has no
  body, so its own stays in the document. Raises `ArgumentError` if a dumper
  refuses a value or the codec cannot encode the document.
  """
  @spec dump(Ecto.Schema.t()) :: String.t()
  def dump(%schema{} = struct) do
    {document, body} = dump_document(struct)

    case codec(schema).encode(document, body) do
      {:ok, string} ->
        string

      {:error, reason} ->
        raise ArgumentError, "cannot dump #{inspect(schema)}: #{inspect(reason)}"
    end
  end

  @doc """
  The mapping `dump/1` writes, as the codec's `decode/1` reads it back, but
  without writing and parsing it: `api_version` at the top level, the body
  left out, `nil` values of maps left out at any depth, map keys and atoms
  other than `true`, `false` and `nil` as strings, dates and times as their
  ISO 8601 strings (a `DateTime` in UTC).

  For a document's data as a plain map (comparing, or handing it to code that
  takes the file's mapping) at a fraction of `dump/1`'s cost. Raises as
  `dump/1` does if a dumper refuses a value.
  """
  @spec to_document(Ecto.Schema.t()) :: map()
  def to_document(%_{} = struct) do
    {document, _body} = dump_document(struct)
    plain(document)
  end

  defp plain(%DateTime{} = at), do: at |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_iso8601()

  defp plain(%module{} = value) when module in [Date, Time, NaiveDateTime],
    do: module.to_iso8601(value)

  defp plain(map) when is_map(map) and not is_struct(map),
    do: for({k, v} <- map, not is_nil(v), into: %{}, do: {plain_key(k), plain(v)})

  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(atom) when is_atom(atom) and atom not in [nil, true, false], do: Atom.to_string(atom)
  defp plain(value), do: value

  defp plain_key(key) when is_atom(key), do: Atom.to_string(key)
  defp plain_key(key), do: key

  # The document's mapping, as the codec is given it, and its body.
  defp dump_document(%schema{} = struct) do
    body_field = body_field(schema)
    singleton = Document.__singleton_key__()

    {body, document} =
      :fields
      |> schema.__schema__()
      |> Enum.reduce({nil, %{}}, fn
        ^singleton, {body, document} ->
          {body, document}

        ^body_field, {_, document} ->
          body = dump_field!(struct, body_field)
          {body, document}

        field, {body, document} ->
          {body,
           Map.put(
             document,
             to_string(schema.__schema__(:field_source, field)),
             dump_field!(struct, field)
           )}
      end)

    {Map.put(document, "api_version", Document.api_version(schema)), body}
  end

  defp dump_field!(%schema{} = struct, field) do
    type = schema.__schema__(:type, field)
    value = Map.fetch!(struct, field)

    case Ecto.Type.adapter_dump(Adapter, type, value) do
      {:ok, value} ->
        value

      :error ->
        raise ArgumentError,
              "cannot dump #{inspect(value)} as #{inspect(type)} in #{inspect(schema)}.#{field}"
    end
  end

  @doc """
  Loads a `schema` struct from a document, with the schema's codec.

  Returns the struct. The document's
  `api_version` must match the schema's.
  """
  @spec load(module(), String.t()) ::
          {:ok, Ecto.Schema.t()}
          | {:error,
             {:unsupported_api_version, term()}
             | {:invalid_data, String.t()}
             | term()}
  def load(schema, string) do
    codec = codec(schema)

    with {:ok, document, body} <- codec.decode(string),
         {version, data} = Map.pop(document, "api_version"),
         :ok <- check_api_version(schema, version) do
      {:ok, schema |> Ecto.embedded_load(data, codec.embedded_format()) |> put_body(body)}
    end
  rescue
    e in ArgumentError -> {:error, {:invalid_data, Exception.message(e)}}
  end

  defp put_body(%schema{} = struct, body) do
    case body_field(schema) do
      nil -> struct
      field -> Map.put(struct, field, body)
    end
  end

  defp check_api_version(schema, version) do
    if version == Document.api_version(schema),
      do: :ok,
      else: {:error, {:unsupported_api_version, version}}
  end

  defp git_schema(schema, key), do: schema.__git_schema__(key)
end
