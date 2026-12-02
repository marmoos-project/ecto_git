defmodule GitStore.Schema.Collection do
  @moduledoc """
  Declares collections, in a `GitStore.Schema.Document.document/2` or
  `GitStore.Schema.Repo.repo/2` block: directories of documents, or media
  collections. See [Collections](GitStore.Schema.html#module-collections).
  """
  alias GitStore.Container
  alias GitStore.Schema
  alias GitStore.Utils

  @doc """
  Declares the collection `name` of `schema` documents, in a `document/2` or
  `repo/2` block: see [Collections](GitStore.Schema.html#module-collections).
  In a document, it also defines its virtual field. A `schema` of
  `GitStore.Media` declares a media collection.

  Options:

    * `:dir` - the collection's directory, relative to the parent's (the
      repository's root for a repo), instead of `name`. It may hold several
      segments (`"media/photos"`), and must be safe, as
      `GitStore.Schema.validate_safe_path/1` checks, at compile time. Two
      collections of a parent cannot share a directory.
    * `:lfs_threshold` - a media collection only: the size in bytes from
      which `GitStore.Media.put/6` commits a media as an LFS pointer, its
      content kept in the repository's LFS cache (see `GitStore.Media`).
      Without it, every media is a plain file.
    * `:collision` - the sensibility of the collection's documents, instead
      of their schema's; for a media collection, instead of the default
      (`:branch` in a repo, the document's in a document). See
      [Collision sensibility](GitStore.Schema.html#module-collision-sensibility).
    * `:rekey` - a document collection only: whether a colliding `:free`
      document may be given another key, instead of its schema's
  """
  defmacro collection(name, schema, opts \\ []) do
    quote bind_quoted: [name: name, related: schema, opts: opts, collection: __MODULE__] do
      if collection.__collection__!(__MODULE__, name, related, opts) == :document do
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
  def __collection__!(module, name, schema, opts) do
    type =
      cond do
        Module.get_attribute(module, :__git_in_repo__, false) ->
          :repo

        match?({:document, _}, Module.get_attribute(module, :__git_schema__)) ->
          :document

        true ->
          raise ArgumentError,
                "collection/2 must be called in a document/2 or repo/2 block of #{inspect(module)}"
      end

    Schema.__declare__!(module, :__git_collections__, "collection/2", name, schema)
    {place, opts} = Keyword.split(opts, [:collision, :rekey])
    opts = Keyword.validate!(opts, [:dir, :lfs_threshold])
    declare_dir!(module, name, opts[:dir])
    declare_lfs_threshold!(module, name, schema, opts[:lfs_threshold])
    declare_place!(module, name, schema, place)
    type
  end

  defp declare_place!(module, name, schema, place) do
    allowed = if schema == GitStore.Media, do: [:collision], else: [:collision, :rekey]

    case Schema.__place_opts__!("collection/3 #{inspect(name)}", place, allowed) do
      [] -> :ok
      place -> Module.put_attribute(module, :__git_places__, {name, Map.new(place)})
    end
  end

  defp declare_lfs_threshold!(_module, _name, _schema, nil), do: :ok

  defp declare_lfs_threshold!(module, name, GitStore.Media, threshold)
       when is_integer(threshold) and threshold > 0,
       do: Module.put_attribute(module, :__git_lfs_thresholds__, {name, threshold})

  defp declare_lfs_threshold!(_module, name, GitStore.Media, threshold),
    do:
      raise(
        ArgumentError,
        "collection/3 :lfs_threshold of #{inspect(name)} must be a positive integer, " <>
          "got: #{inspect(threshold)}"
      )

  defp declare_lfs_threshold!(_module, name, _schema, _threshold),
    do:
      raise(
        ArgumentError,
        "collection/3 :lfs_threshold: #{inspect(name)} is not a media collection"
      )

  # The collection's directory, `name` unless `:dir` gives one: unique among
  # the module's collections.
  defp declare_dir!(module, name, dir) do
    dir =
      case dir && Utils.safe_dir(dir) do
        nil ->
          Atom.to_string(name)

        {:ok, dir} ->
          dir

        {:error, :unsafe_path} ->
          raise ArgumentError, "collection/2 :dir is unsafe: #{inspect(dir)}"
      end

    case List.keyfind(Module.get_attribute(module, :__git_collection_dirs__), dir, 1) do
      nil ->
        Module.put_attribute(module, :__git_collection_dirs__, {name, dir})

      {other, _dir} ->
        raise ArgumentError,
              "#{inspect(name)} and #{inspect(other)} share the directory #{inspect(dir)} " <>
                "in #{inspect(module)}"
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

  @doc """
  The directory of the collection `name` of `container`, relative to the
  parent's: its `:dir`, or `name`. Raises `ArgumentError` if it declares
  no such collection. See `GitStore.Schema.collection_dir/2` for the
  directory relative to the repository's root.
  """
  @spec dir!(Container.t(), atom()) :: Path.t()
  def dir!(container, name) do
    fetch!(container, name)
    Map.fetch!(Container.module(container).__git_schema__(:collection_dirs), name)
  end
end
