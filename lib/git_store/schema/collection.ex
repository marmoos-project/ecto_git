defmodule GitStore.Schema.Collection do
  @moduledoc """
  Declares collections, in a `GitStore.Schema.Document.document/2` or
  `GitStore.Schema.Repo.repo/2` block: directories of documents, or media
  collections. See [Collections](GitStore.Schema.html#module-collections).
  """
  alias GitStore.Container
  alias GitStore.Schema

  @doc """
  Declares the collection `name` of `schema` documents, in a `document/2` or
  `repo/2` block: see [Collections](GitStore.Schema.html#module-collections).
  In a document, it also defines its virtual field. A `schema` of
  `GitStore.Media` declares a media collection.
  """
  defmacro collection(name, schema) do
    quote bind_quoted: [name: name, related: schema, collection: __MODULE__] do
      if collection.__collection__!(__MODULE__, name, related) == :document do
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

  @doc false
  def __collection__!(module, name, schema) do
    cond do
      Module.get_attribute(module, :__git_in_repo__, false) ->
        Schema.__declare__!(module, :__git_collections__, "collection/2", name, schema)
        :repo

      match?({:document, _}, Module.get_attribute(module, :__git_schema__)) ->
        Schema.__declare__!(module, :__git_collections__, "collection/2", name, schema)
        :document

      true ->
        raise ArgumentError,
              "collection/2 must be called in a document/2 or repo/2 block of #{inspect(module)}"
    end
  end

  @doc """
  The schema of the collection `name` of `container`, a repo, a document
  schema or struct: a document schema, or `GitStore.Media`. Raises
  `ArgumentError` if it declares no such collection.
  """
  @spec fetch!(Container.t(), atom()) :: module()
  def fetch!(container, name) do
    case Container.collections(container) do
      %{^name => schema} ->
        schema

      _ ->
        raise ArgumentError,
              "#{inspect(Container.module(container))} has no collection #{inspect(name)}"
    end
  end
end
