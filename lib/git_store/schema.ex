defmodule GitStore.Schema do
  @moduledoc """
  Defines documents stored in git, and repositories laying them out.

  `timestamps()` are `:utc_datetime_usec` (`@timestamps_opts`).

  Options of `use GitStore.Schema`:

    * `:codec` - the `GitStore.Codec` storing its documents, defaults to
      `GitStore.Codec.Markdown`

  A module defines either a document, with `document/2` and a block, or a
  repository, with `repo/2`.

  ## Documents

  `document "notes" do ... end` defines an Ecto schema, whose `@primary_key`
  is:

    * `:singleton` - none of its own: the only document of its schema in a
      repository, at `<name>.<ext>` at its root, `name` being the source
      (`document "meta"` is `meta.md`). Ecto still needs a primary key: it is
      the hidden boolean field `:__singleton__`, never stored
    * `{name, :utc_datetime, opts}` - a date and time key. With
      `autogenerate: true`, the adapter sets it to the current time on
      insert, unless given, truncated to the `:truncate` option: `:second`
      (default), `:minute`, `:hour` or `:day`. Two documents generated within
      the same truncated time conflict, as any two with the same key
    * anything else, unset too, is left to Ecto: the adapter generates
      `:binary_id` keys (UUIDs), not `:id` ones

  Ecto lets an adapter autogenerate `:id` and `:binary_id` keys only, so
  `document/2` takes `:autogenerate` and `:truncate` off a `:utc_datetime`
  key before Ecto sees it, and marks it `read_after_writes: true` instead:
  Ecto then reads back the value the adapter generated.

  Any other document is at `<source>/<primary key fields joined by _>.<ext>`,
  relative to its repository's root. The source is the struct's
  `__meta__.source`: the schema's, or the directory of the collection the
  document is in (see [Collections](#module-collections)).

  The schema publishes how it is stored through `__git_schema__/1`, which
  `git?/1`, `singleton?/1`, `codec/1`, `api_version/1`, `body_field/1` and
  `collections/1` read: its codec and api version, and what its block
  declares with `body/1` and `collection/2`. The adapter only stores such
  schemas. (Ecto's `@schema_context` cannot hold them: Ecto copies it into
  the struct's `__meta__` before the block runs.)

  ## Repositories

  `repo "ship" do ... end` lays out one git repository, and holds nothing
  else than:

    * `document(name, Schema)` - the singleton document `Schema`, at the root
    * `collection(name, Schema)` - the directory `<name>` at the root, of
      `Schema` documents

  A repo is not an Ecto schema: `__git_repo__/1` publishes its name,
  documents and collections, which `repo?/1`, `documents/1` and
  `collections/1` read. `GitStore.get/4` reads its documents, and
  `GitStore.load/4` its collections, in the repository its `:prefix` selects.

  ## Collections

  In a `document/2` block, `collection(name, Schema)` declares a directory of
  `Schema` documents belonging to this one, `<name>` in the directory named
  after the document's file without its extension: `logbook/1.md` keeps its
  `:comments` in `logbook/1/comments`, `meta.md` in `meta/comments`. In a
  repo, it is `<name>` at the root.

  `collection_dir/2` gives it. The collection's documents have that
  directory as their source: `GitStore.build/3` makes one, `GitStore.load/4`
  reads them, and `Repo.insert/2` writes one there. An update changing a
  document's primary key moves its collections along.

  In a document, it also defines the virtual field `name`, not loaded until
  `GitStore.preload/4` loads it, as an Ecto association's. Ecto knows nothing
  else of it: it is not in `__schema__(:associations)`, and
  `Repo.preload/3`, `cast_assoc/3` and `put_assoc/4` do not handle it.
  """
  alias GitStore.Codec.Markdown
  alias GitStore.Adapter

  @api_version 1

  # A singleton's primary key, never stored.
  @singleton :__singleton__

  defmacro __using__(opts) do
    codec = Keyword.get(opts, :codec, Markdown)

    quote do
      use Ecto.Schema

      # timestamps() are UTC, with microseconds, in every model.
      @timestamps_opts [type: :utc_datetime_usec]

      import Ecto.Schema, only: [embedded_schema: 1]

      import unquote(__MODULE__),
        only: [document: 2, repo: 2, body: 1, collection: 2]

      # The source, once in a document/2 block.
      @__git_schema__ nil
      @__git_singleton__ false
      @__git_body__ nil
      @__git_autogenerate__ nil
      @__git_codec__ unquote(codec)
      @__git_version__ unquote(@api_version)
      Module.register_attribute(__MODULE__, :__git_collections__, accumulate: true)

      # The name, once in a repo/2 block, and whether the block is running.
      @__git_repo__ nil
      @__git_in_repo__ false
      Module.register_attribute(__MODULE__, :__git_documents__, accumulate: true)

      @before_compile unquote(__MODULE__)
    end
  end

  # Only a document/2 is stored: an embedded_schema has nowhere to be.
  @doc false
  defmacro __before_compile__(env) do
    cond do
      Module.get_attribute(env.module, :__git_schema__) -> git_schema_functions()
      Module.get_attribute(env.module, :__git_repo__) -> git_repo_functions()
      true -> nil
    end
  end

  defp git_schema_functions do
    quote do
      @doc false
      def __git_schema__(:body), do: @__git_body__
      def __git_schema__(:collections), do: Map.new(@__git_collections__)
      def __git_schema__(:codec), do: @__git_codec__
      def __git_schema__(:version), do: @__git_version__
      def __git_schema__(:singleton), do: @__git_singleton__
      def __git_schema__(:autogenerate), do: @__git_autogenerate__
    end
  end

  defp git_repo_functions do
    quote do
      @doc false
      def __git_repo__(:name), do: @__git_repo__
      def __git_repo__(:documents), do: Map.new(@__git_documents__)
      def __git_repo__(:collections), do: Map.new(@__git_collections__)
    end
  end

  @doc """
  Defines a document schema, with a block: `document "notes" do ... end`.
  It wraps `Ecto.Schema.schema/2`, expanding `@primary_key` first: see
  [Documents](#module-documents). `body/1` and `collection/2` declarations
  are checked as they run, in the block.

  In a `repo/2` block, `document(name, Schema)` declares the singleton
  document `Schema` of the repository, by `name`.
  """
  defmacro document(source, do: block) do
    quote do
      unquote(__MODULE__).__document__!(__MODULE__, unquote(source))

      Ecto.Schema.schema unquote(source) do
        unquote(block)
      end
    end
  end

  defmacro document(name, schema) do
    quote bind_quoted: [name: name, related: schema, schema: __MODULE__] do
      schema.__repo_document__!(__MODULE__, name, related)
    end
  end

  @doc """
  Defines the layout of a repository: see
  [Repositories](#module-repositories).
  """
  defmacro repo(name, do: block) do
    quote do
      unquote(__MODULE__).__repo__!(__MODULE__, unquote(name))
      @__git_in_repo__ true
      unquote(block)
      @__git_in_repo__ false
    end
  end

  @doc false
  def __document__!(module, source) do
    one_definition!(module)

    case Module.get_attribute(module, :primary_key) do
      :singleton ->
        Module.put_attribute(module, :primary_key, {@singleton, :boolean, default: true})
        Module.put_attribute(module, :__git_singleton__, true)

      {name, :utc_datetime, opts} when is_list(opts) ->
        opts = datetime_key!(module, name, opts)
        Module.put_attribute(module, :primary_key, {name, :utc_datetime, opts})

      nil ->
        :ok

      other ->
        Module.put_attribute(module, :primary_key, other)
    end

    Module.put_attribute(module, :__git_schema__, source)
  end

  @truncates [:second, :minute, :hour, :day]

  # The adapter generates it: Ecto must read it back, not generate it.
  defp datetime_key!(module, name, opts) do
    {autogenerate, opts} = Keyword.pop(opts, :autogenerate, false)
    {truncate, opts} = Keyword.pop(opts, :truncate)

    cond do
      autogenerate not in [true, false] ->
        raise ArgumentError,
              "a :utc_datetime primary key takes autogenerate: true or false, in #{inspect(module)}"

      truncate != nil and not autogenerate ->
        raise ArgumentError, ":truncate needs autogenerate: true, in #{inspect(module)}"

      autogenerate and (truncate || :second) not in @truncates ->
        raise ArgumentError,
              ":truncate must be one of #{inspect(@truncates)}, got: #{inspect(truncate)}"

      autogenerate ->
        Module.put_attribute(module, :__git_autogenerate__, {name, truncate || :second})
        Keyword.put(opts, :read_after_writes, true)

      true ->
        opts
    end
  end

  @doc false
  def __repo__!(module, name) do
    one_definition!(module)

    unless is_binary(name) and name != "",
      do: raise(ArgumentError, "repo/2 needs a name, got: #{inspect(name)}")

    Module.put_attribute(module, :__git_repo__, name)
  end

  defp one_definition!(module) do
    if Module.get_attribute(module, :__git_schema__) ||
         Module.get_attribute(module, :__git_repo__),
       do: raise(ArgumentError, "#{inspect(module)} already defines a document or a repo")
  end

  @doc false
  def __repo_document__!(module, name, schema) do
    unless Module.get_attribute(module, :__git_in_repo__),
      do: raise(ArgumentError, "document(name, schema) must be called in a repo/2 block")

    declare!(module, :__git_documents__, "document/2", name, schema)
  end

  @doc """
  Declares the string field `name`, holding the body of the document. See
  `body_field/1`.

  In an `embedded_schema`, it is only a string field.
  """
  defmacro body(name) do
    quote bind_quoted: [name: name, schema: __MODULE__] do
      schema.__body__!(__MODULE__, name)
      Ecto.Schema.field(name, :string)
    end
  end

  @doc """
  Declares the collection `name` of `schema` documents, in a `document/2` or
  `repo/2` block: see [Collections](#module-collections). In a document, it
  also defines its virtual field.
  """
  defmacro collection(name, schema) do
    quote bind_quoted: [name: name, related: schema, schema: __MODULE__] do
      if schema.__collection__!(__MODULE__, name, related) == :document do
        Ecto.Schema.field(name, :any,
          virtual: true,
          default: %Ecto.Association.NotLoaded{
            __field__: name,
            __owner__: __MODULE__,
            __cardinality__: :many
          }
        )
      end
    end
  end

  # Outside a document/2 block, as in an embedded_schema, the body is a plain
  # field.
  @doc false
  def __body__!(module, name) do
    if Module.get_attribute(module, :__git_schema__) do
      unless is_atom(name),
        do: raise(ArgumentError, "body/1 needs an atom, got: #{inspect(name)}")

      if Module.get_attribute(module, :__git_body__),
        do: raise(ArgumentError, ":body declared twice in #{inspect(module)}")

      Module.put_attribute(module, :__git_body__, name)
    end

    :ok
  end

  @doc false
  def __collection__!(module, name, schema) do
    cond do
      Module.get_attribute(module, :__git_in_repo__) ->
        declare!(module, :__git_collections__, "collection/2", name, schema)
        :repo

      Module.get_attribute(module, :__git_schema__) ->
        declare!(module, :__git_collections__, "collection/2", name, schema)
        :document

      true ->
        raise ArgumentError,
              "collection/2 must be called in a document/2 or repo/2 block of #{inspect(module)}"
    end
  end

  # Names are unique among a module's documents and collections.
  defp declare!(module, attribute, what, name, schema) do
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

  # A single directory name, as an atom.
  defp directory_name?(name) when is_atom(name) and name not in [nil, true, false] do
    dir = Atom.to_string(name)
    dir != "" and Path.basename(dir) == dir and not String.starts_with?(dir, ".")
  end

  defp directory_name?(_name), do: false

  @doc """
  Whether `schema` uses `GitStore.Schema` with a `document/2` block, and so is
  stored in git. An `embedded_schema` is not.
  """
  @spec git?(module()) :: boolean()
  def git?(schema), do: exports?(schema, :__git_schema__)

  @doc """
  Whether `module` is a repository layout, defined by `repo/2`.
  """
  @spec repo?(module()) :: boolean()
  def repo?(module), do: exports?(module, :__git_repo__)

  defp exports?(module, function) do
    is_atom(module) and Code.ensure_loaded?(module) and function_exported?(module, function, 1)
  end

  @doc false
  def singleton_key, do: @singleton

  @doc """
  Whether `schema` is a singleton document, with `@primary_key :singleton`.
  """
  @spec singleton?(module()) :: boolean()
  def singleton?(schema), do: git_schema(schema, :singleton, false)

  @doc """
  The primary key field the adapter generates, and its truncation:
  `{field, truncate}`, or `nil`. See [Documents](#module-documents).
  """
  @spec autogenerate(module()) :: {atom(), :second | :minute | :hour | :day} | nil
  def autogenerate(schema), do: git_schema(schema, :autogenerate, nil)

  @doc """
  The codec of `schema`, `GitStore.Codec.Markdown` if it does not use
  `GitStore.Schema`, as an embedded schema.
  """
  @spec codec(module()) :: module()
  def codec(schema), do: git_schema(schema, :codec, Markdown)

  @doc """
  The `api_version` written in, and required from, `schema`'s documents.
  """
  @spec api_version(module()) :: pos_integer()
  def api_version(schema), do: git_schema(schema, :version, @api_version)

  @doc """
  The field holding the body of `schema`'s documents, declared by `body/1`,
  `nil` if none.
  """
  @spec body_field(module()) :: atom() | nil
  def body_field(schema), do: git_schema(schema, :body, nil)

  @doc """
  The collections of a document schema or a repo, by name: their schema.
  Any other module has none.
  """
  @spec collections(module()) :: %{atom() => module()}
  def collections(module) do
    if repo?(module),
      do: module.__git_repo__(:collections),
      else: git_schema(module, :collections, %{})
  end

  @doc """
  The singleton documents of a repo, by name: their schema. Any other module
  has none.
  """
  @spec documents(module()) :: %{atom() => module()}
  def documents(module) do
    if repo?(module), do: module.__git_repo__(:documents), else: %{}
  end

  defp git_schema(schema, key, default) do
    if git?(schema), do: schema.__git_schema__(key), else: default
  end

  @doc """
  The directory of the collection `name` of `parent`, a document struct or
  a repo, relative to the repository's root: see
  [Collections](#module-collections).

  `{:error, :unsafe_path}` if the directory would leave the repository.
  Raises `ArgumentError` on an unknown collection, or a struct without its
  primary key.
  """
  @spec collection_dir(Ecto.Schema.t() | module(), atom()) ::
          {:ok, Path.t()} | {:error, :unsafe_path}
  def collection_dir(parent, name) when is_atom(parent) do
    unless repo?(parent),
      do: raise(ArgumentError, "#{inspect(parent)} is not a repo: its collections need a struct")

    collection!(parent, name)
    safe_dir(Atom.to_string(name))
  end

  def collection_dir(%schema{} = struct, name) do
    collection!(schema, name)
    safe_dir(Path.join(Path.rootname(document_path!(struct)), Atom.to_string(name)))
  end

  defp collection!(module, name) do
    unless Map.has_key?(collections(module), name),
      do: raise(ArgumentError, "#{inspect(module)} has no collection #{inspect(name)}")
  end

  # The path of the struct's document, relative to the root.
  defp document_path!(%schema{} = struct) do
    pk = Ecto.primary_key(struct)

    if Enum.any?(pk, fn {_field, value} -> is_nil(value) end),
      do: raise(ArgumentError, "#{inspect(schema)} has no primary key: it has no collections")

    schema_meta = %{schema: schema, source: Ecto.get_meta(struct, :source)}
    codec(schema).path(%{path: "/"}, schema_meta, pk) |> Path.relative_to("/")
  end

  defp safe_dir(dir) do
    with false <- ".." in Path.split(dir),
         {:ok, dir} when dir not in ["", "."] <- Path.safe_relative(dir) do
      {:ok, dir}
    else
      _ -> {:error, :unsafe_path}
    end
  end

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
    {body, document} =
      :fields
      |> schema.__schema__()
      |> List.delete(@singleton)
      |> Map.new(fn field ->
        {to_string(schema.__schema__(:field_source, field)), dump_field!(struct, field)}
      end)
      |> Map.pop(to_string(body_field(schema)))

    document = Map.put(document, "api_version", api_version(schema))

    case codec(schema).encode(document, body) do
      {:ok, string} ->
        string

      {:error, reason} ->
        raise ArgumentError, "cannot dump #{inspect(schema)}: #{inspect(reason)}"
    end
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
    if version == api_version(schema),
      do: :ok,
      else: {:error, {:unsupported_api_version, version}}
  end
end
