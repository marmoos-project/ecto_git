defmodule GitStore.Schema.Document do
  @moduledoc """
  Declares a document schema, stored in git, and its body. See
  [Documents](GitStore.Schema.html#module-documents).
  """
  alias GitStore.Schema

  @api_version 1

  # A singleton's primary key, never stored.
  @singleton :__singleton__

  @doc """
  Defines a document schema, with a block: `document "notes" do ... end`.
  It wraps `Ecto.Schema.schema/2`, expanding `@primary_key` first: see
  [Documents](GitStore.Schema.html#module-documents). `body/1` and
  `collection/2` declarations are checked as they run, in the block.

  In a `repo/2` block, `document(name, Schema)` declares the singleton
  document `Schema` of the repository, by `name`.
  """
  defmacro document(source, do: block) do
    quote do
      @before_compile unquote(__MODULE__)

      @__git_singleton__ false
      @__git_body__ nil
      @__git_version__ unquote(@api_version)

      unquote(__MODULE__).__document__!(__MODULE__, unquote(source))

      Ecto.Schema.schema unquote(source) do
        unquote(block)
      end
    end
  end

  defmacro document(name, schema) do
    quote bind_quoted: [name: name, related: schema, repo: GitStore.Schema.Repo] do
      repo.__document__!(__MODULE__, name, related, [])
    end
  end

  @doc """
  In a `repo/2` block, declares the singleton document `Schema` by `name`,
  with options:

    * `:collision` - its sensibility there, instead of its schema's: see
      [Collision sensibility](GitStore.Schema.html#module-collision-sensibility)
  """
  defmacro document(name, schema, opts) do
    quote bind_quoted: [name: name, related: schema, opts: opts, repo: GitStore.Schema.Repo] do
      repo.__document__!(__MODULE__, name, related, opts)
    end
  end

  @doc """
  Declares the string field `name`, holding the body of the document. See
  `GitStore.Schema.body_field/1`.

  In an `embedded_schema`, it is only a string field.
  """
  defmacro body(name) do
    quote bind_quoted: [name: name, document: __MODULE__] do
      document.__body__!(__MODULE__, name)
      Ecto.Schema.field(name, :string)
    end
  end

  @doc """
  The `api_version` written in, and required from, the document `schema`'s
  documents.
  """
  @spec api_version(module()) :: pos_integer()
  def api_version(schema), do: schema.__git_schema__(:version)

  @doc false
  # The hidden primary key of a singleton document: see
  # [Documents](GitStore.Schema.html#module-documents).
  @spec __singleton_key__() :: atom()
  def __singleton_key__, do: @singleton

  @doc false
  # One clause per key of `__git_schema__/1`, each a literal: credo counts
  # them as branches.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defmacro __before_compile__(_env) do
    quote do
      @doc false
      def __git_schema__(:type), do: :document
      def __git_schema__(:body), do: @__git_body__
      def __git_schema__(:collections), do: Map.new(@__git_collections__)
      def __git_schema__(:collection_dirs), do: Map.new(@__git_collection_dirs__)
      def __git_schema__(:lfs_thresholds), do: Map.new(@__git_lfs_thresholds__)
      def __git_schema__(:documents), do: %{}
      def __git_schema__(:codec), do: @__git_codec__
      def __git_schema__(:version), do: @__git_version__
      def __git_schema__(:singleton), do: @__git_singleton__
      def __git_schema__(:collision), do: @__git_collision__
      def __git_schema__(:rekey), do: @__git_rekey__
      def __git_schema__(:places), do: Map.new(@__git_places__)
    end
  end

  @doc false
  def __document__!(module, source) do
    Schema.__define__!(module, :document, source)

    case Module.get_attribute(module, :primary_key) do
      :singleton ->
        Module.put_attribute(
          module,
          :primary_key,
          {@singleton, :boolean, default: true}
        )

        Module.put_attribute(module, :__git_singleton__, true)

      nil ->
        :ok

      other ->
        Module.put_attribute(module, :primary_key, other)
    end
  end

  # Outside a document/2 block, as in an embedded_schema, the body is a plain
  # field.
  @doc false
  def __body__!(module, name) do
    if match?({:document, _}, Module.get_attribute(module, :__git_schema__)) do
      unless is_atom(name),
        do: raise(ArgumentError, "body/1 needs an atom, got: #{inspect(name)}")

      if Module.get_attribute(module, :__git_body__),
        do: raise(ArgumentError, ":body declared twice in #{inspect(module)}")

      Module.put_attribute(module, :__git_body__, name)
    end

    :ok
  end

  @doc false
  # The path of the struct's document, relative to the repository's root.
  def path!(%schema{} = struct) do
    pk = Ecto.primary_key(struct)

    if Enum.any?(pk, fn {_field, value} -> is_nil(value) end),
      do: raise(ArgumentError, "#{inspect(schema)} has no primary key: it has no collections")

    schema_meta = %{schema: schema, source: Ecto.get_meta(struct, :source)}
    # Not normalized: a `..` stays, for validate_safe_path/1 to see.
    Schema.codec(schema).path(%{path: ""}, schema_meta, pk)
  end
end
