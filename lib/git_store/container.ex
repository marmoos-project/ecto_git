defprotocol GitStore.Container do
  @moduledoc """
  What holds collections and documents: a repo module, a document schema
  module, or a document struct. See `GitStore.Schema`.

  Modules are dispatched on `Atom`, structs on `Any`: a document schema
  defined after protocol consolidation, as in a test, is still a container.
  Any other module or struct holds nothing.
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
  @spec collection_dir(t(), atom()) :: {:ok, Path.t()} | {:error, :unsafe_path}
  def collection_dir(container, name)
end

defimpl GitStore.Container, for: Atom do
  alias GitStore.Schema
  alias GitStore.Schema.Collection

  def collections(module) do
    if Schema.type(module),
      do: module.__git_schema__(:collections),
      else: %{}
  end

  def documents(module) do
    if Schema.repo?(module),
      do: module.__git_schema__(:documents),
      else: %{}
  end

  def collection_dir(module, name) do
    unless Schema.repo?(module),
      do: raise(ArgumentError, "#{inspect(module)} is not a repo: its collections need a struct")

    Collection.check!(module, name)
    Collection.safe_dir(Atom.to_string(name))
  end
end

defimpl GitStore.Container, for: Any do
  alias GitStore.Schema.Collection
  alias GitStore.Schema.Document

  def collections(%schema{}), do: GitStore.Container.collections(schema)

  def documents(%_{}), do: %{}

  def collection_dir(%schema{} = struct, name) do
    Collection.check!(schema, name)

    struct
    |> Document.path!()
    |> Path.rootname()
    |> Path.join(Atom.to_string(name))
    |> Collection.safe_dir()
  end
end
