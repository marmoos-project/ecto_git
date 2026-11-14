defprotocol GitStore.Container do
  @moduledoc """
  What holds collections and documents: a repo module, a document schema
  module, or a document struct. See `GitStore.Schema`.

  Modules are dispatched on `Atom`, structs on `Any`: a document schema
  defined after protocol consolidation, as in a test, is still a container.
  Any other module or struct is not one, and is not checked for: it raises
  `UndefinedFunctionError`.
  """
  @fallback_to_any true

  @doc "The collections declared in `container`, by name: their schema."
  @spec collections(t()) :: %{atom() => module()}
  def collections(container)

  @doc "The singleton documents declared in `container`, by name: their schema."
  @spec documents(t()) :: %{atom() => module()}
  def documents(container)

  @doc """
  The directory of the collection `name` of `container`, relative to the
  repository's root. See `GitStore.Schema.collection_dir/2`.
  """
  @spec collection_dir(t(), atom()) :: Path.t()
  def collection_dir(container, name)

  @doc "The module of `container`: itself, or the struct's."
  @spec module(t()) :: module()
  def module(container)

  @doc """
  The prefix of `container`, the repository it is in (see
  `GitStore.Adapter.repository/2`): a struct's, `nil` for a module.
  """
  @spec prefix(t()) :: String.t() | nil
  def prefix(container)
end

defimpl GitStore.Container, for: Atom do
  alias GitStore.Schema
  alias GitStore.Schema.Collection

  def collections(module), do: module.__git_schema__(:collections)

  def documents(module), do: module.__git_schema__(:documents)

  def collection_dir(module, name) do
    unless Schema.type(module) == :repo,
      do: raise(ArgumentError, "#{inspect(module)} is not a repo: its collections need a struct")

    Collection.fetch!(module, name)
    Atom.to_string(name)
  end

  def module(module), do: module

  def prefix(_module), do: nil
end

defimpl GitStore.Container, for: Any do
  alias GitStore.Schema.Collection
  alias GitStore.Schema.Document

  def collections(%schema{}), do: GitStore.Container.collections(schema)

  def documents(%_{}), do: %{}

  def collection_dir(%schema{} = struct, name) do
    Collection.fetch!(schema, name)

    struct
    |> Document.path!()
    |> Path.rootname()
    |> Path.join(Atom.to_string(name))
  end

  def module(%module{}), do: module

  def prefix(%_{} = struct), do: Ecto.get_meta(struct, :prefix)
end
