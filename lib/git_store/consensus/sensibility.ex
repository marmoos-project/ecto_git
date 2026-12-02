defmodule GitStore.Consensus.Sensibility do
  @moduledoc """
  How bad a collision on a path of a repository would be, should two
  writers create it each on their side: see
  [Collision sensibility](GitStore.Schema.html#module-collision-sensibility)
  for the values and how schemas declare them.

    * `:free` - unlikely (a UUID, a creation time), and resolved by giving
      one of the two documents another key
    * `:branch` - a person has to merge
    * `:forbid` - not acceptable

  They are ordered `:free < :branch < :forbid`, and the sensibility of a
  write is the highest of the paths it touches (`of_paths/2`): a
  transaction adding a log entry and changing `meta.md` is as sensitive as
  `meta.md`.

  ## Resolving a path

  `of_path/2` reads a path, relative to the repository's root, through the
  repo layout, as `GitStore.read/4` finds a document's source:

    * `meta.md`, a singleton document of the repo: its place's sensibility
      (`document(:meta, Meta, collision: ...)`), else its schema's
      (`GitStore.Schema.collision/1`)
    * `logbook/<key>.md`, a document of a collection: the collection's
      `collision:`, else its schema's. Its key may hold directories
      (`notes/2026/03.md`)
    * `logbook/<key>/comments/...`, `meta/comments/...`: the same, in the
      collections of that document, at any depth
    * a file of a media collection: the collection's `collision:`, else
      `:branch` at the repository's root, and the document's sensibility in
      a document
    * anything else (a file no schema describes, a document's directory
      outside its collections): the repo's (`repo "x", collision: ...`),
      `:branch` by default

  `rekey?/2` answers, the same way, whether a document at a path may be
  given another key on a collision; `false` for anything but a document of
  a collection.
  """
  import Kernel, except: [max: 2]

  alias GitStore.Container
  alias GitStore.Schema
  alias GitStore.Utils

  @type t :: :free | :branch | :forbid

  @order %{free: 0, branch: 1, forbid: 2}

  @doc """
  The sensibility of the path `rel`, relative to the root of a repository
  laid out by `repo_layout`: see [Resolving a path](#module-resolving-a-path).

  Raises `ArgumentError` when `repo_layout` is not a repo, or `rel` is not a
  safe path (`GitStore.Schema.validate_safe_path/1`).
  """
  @spec of_path(module(), Path.t()) :: t()
  def of_path(repo_layout, rel) do
    repo_layout |> place(rel) |> elem(0)
  end

  @doc """
  The highest sensibility of the paths `rels` (`of_path/2`): that of a
  write touching them all. `:free` for none.
  """
  @spec of_paths(module(), [Path.t()]) :: t()
  def of_paths(repo_layout, rels) do
    Schema.repo!(repo_layout)
    rels |> Enum.map(&of_path(repo_layout, &1)) |> Enum.reduce(:free, &max/2)
  end

  @doc """
  Whether a document at `rel` may be given another key when it collides,
  resolved as `of_path/2` does: its collection's `rekey:`, else its
  schema's (`GitStore.Schema.rekey?/1`). `false` for a singleton, a media
  or a path no schema describes.
  """
  @spec rekey?(module(), Path.t()) :: boolean()
  def rekey?(repo_layout, rel) do
    repo_layout |> place(rel) |> elem(1)
  end

  @doc """
  The document of a collection whose file is `rel`, resolved as `of_path/2`
  does: its schema, its collection's directory (from the repository's
  root) and its key, the file name without its extension. `nil` for
  anything else: a singleton, a media, a file under a document's
  directory, a path no schema describes.

      document(Ship, "logbook/20261111T103000Z.md")
      #=> %{schema: Entry, dir: "logbook", key: "20261111T103000Z", ext: "md"}
  """
  @spec document(module(), Path.t()) ::
          %{schema: module(), dir: Path.t(), key: String.t(), ext: String.t()} | nil
  def document(repo_layout, rel) do
    case place(repo_layout, rel) do
      {_collision, _rekey, {schema, rest}} ->
        ext = Schema.codec(schema).ext()
        dir = binary_part(rel, 0, byte_size(rel) - byte_size(rest) - 1)
        %{schema: schema, dir: dir, key: String.trim_trailing(rest, "." <> ext), ext: ext}

      _other ->
        nil
    end
  end

  @doc "Compares two sensibilities: `:lt`, `:eq` or `:gt`."
  @spec compare(t(), t()) :: :lt | :eq | :gt
  def compare(a, b) do
    case {Map.fetch!(@order, a), Map.fetch!(@order, b)} do
      {same, same} -> :eq
      {a, b} when a < b -> :lt
      _greater -> :gt
    end
  end

  @doc "The higher of two sensibilities."
  @spec max(t(), t()) :: t()
  def max(a, b), do: if(compare(a, b) == :lt, do: b, else: a)

  # {sensibility, rekey?, {schema, rest} of a collection's document} of rel.
  defp place(repo_layout, rel) do
    Schema.repo!(repo_layout)

    case Utils.safe_dir(rel) do
      {:ok, rel} ->
        in_container(repo_layout, nil, rel) || {Schema.collision(repo_layout), false, nil}

      {:error, :unsafe_path} ->
        raise ArgumentError, "unsafe path: #{inspect(rel)}"
    end
  end

  # rel, relative to the directory of `container` (a repo, or a document
  # schema whose sensibility at its place is `parent`): nil when nothing
  # there describes it.
  defp in_container(container, parent, rel) do
    in_document(container, rel) || in_collection(container, parent, rel)
  end

  # A singleton document of a repo: its file, or under its directory.
  defp in_document(container, rel) do
    places = container.__git_schema__(:places)

    Enum.find_value(Container.documents(container), fn {name, schema} ->
      source = schema.__schema__(:source)
      collision = place_collision(places, name, schema)

      cond do
        rel == "#{source}.#{Schema.codec(schema).ext()}" -> {collision, false, nil}
        under?(rel, source) -> in_container(schema, collision, strip(rel, source))
        true -> nil
      end
    end)
  end

  # The collection whose directory rel is under, the deepest when two nest.
  defp in_collection(container, parent, rel) do
    places = container.__git_schema__(:places)
    dirs = container.__git_schema__(:collection_dirs)

    dirs
    |> Enum.filter(fn {_name, dir} -> under?(rel, dir) end)
    |> Enum.max_by(fn {_name, dir} -> String.length(dir) end, fn -> nil end)
    |> case do
      nil ->
        nil

      {name, dir} ->
        schema = Map.fetch!(Container.collections(container), name)
        rest = strip(rel, dir)

        if schema == GitStore.Media,
          do: {media_collision(places, name, parent), false, nil},
          else: in_documents(places, name, schema, rest)
    end
  end

  defp media_collision(places, name, parent) do
    case places do
      %{^name => %{collision: collision}} -> collision
      _none -> parent || :branch
    end
  end

  # rest, relative to a collection of `schema` documents: a document's file,
  # or under the directory of one of them, whose key may hold directories.
  defp in_documents(places, name, schema, rest) do
    collision = place_collision(places, name, schema)
    segments = Path.split(rest)

    nested =
      Enum.find_value(1..(length(segments) - 1)//1, fn i ->
        in_container(schema, collision, segments |> Enum.drop(i) |> Path.join())
      end)

    cond do
      nested ->
        nested

      String.ends_with?(rest, "." <> Schema.codec(schema).ext()) ->
        {collision, rekey(places, name, schema), {schema, rest}}

      true ->
        nil
    end
  end

  defp place_collision(places, name, schema) do
    case places do
      %{^name => %{collision: collision}} -> collision
      _none -> Schema.collision(schema)
    end
  end

  defp rekey(places, name, schema) do
    case places do
      %{^name => %{rekey: rekey}} -> rekey
      _none -> Schema.rekey?(schema)
    end
  end

  defp under?(rel, dir), do: String.starts_with?(rel, dir <> "/")
  defp strip(rel, dir), do: String.replace_prefix(rel, dir <> "/", "")
end
