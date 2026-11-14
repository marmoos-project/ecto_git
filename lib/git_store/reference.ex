defmodule GitStore.Reference do
  @moduledoc """
  A reference, in a document, to another git repository, laid out by a repo
  (see `GitStore.Schema.repo/2`):

      document "meta" do
        field :ship, GitStore.Reference, repo: Ship
      end

  The value is a `URI`, where the repository is: `https://host/ship.git`,
  `file:///srv/ship`, a relative `../ship`... It casts from a `URI` or a
  string.

  It is stored as a map naming the repo, `__git_schema__(:name)`, and the URI:

      ship:
        schema: ship
        uri: https://host/ship.git

  Loading a reference to another repo, or one that is not such a map, is an
  error: the document does not load.

  Options:

    * `:repo` - the repo module, required. It is compiled first.
  """
  use Ecto.ParameterizedType

  alias GitStore.Schema

  @type params :: %{repo: module(), name: String.t()}

  @impl true
  def init(opts) do
    repo = Keyword.get(opts, :repo) || raise ArgumentError, "#{inspect(__MODULE__)} needs a :repo"

    unless match?({:module, _}, Code.ensure_compiled(repo)) and Schema.repo?(repo) do
      raise ArgumentError,
            "#{inspect(__MODULE__)} :repo must be a repo (GitStore.Schema.repo/2), " <>
              "got: #{inspect(repo)}"
    end

    %{repo: repo, name: repo.__git_schema__(:name)}
  end

  @impl true
  def type(_params), do: :map

  @impl true
  def cast(nil, _params), do: {:ok, nil}
  def cast(%URI{} = uri, _params), do: validate(URI.to_string(uri))
  def cast(uri, _params) when is_binary(uri), do: validate(uri)
  def cast(_value, _params), do: :error

  @impl true
  def load(nil, _loader, _params), do: {:ok, nil}

  def load(%{} = value, _loader, %{name: name}) do
    case {get(value, :schema), get(value, :uri)} do
      {^name, uri} when is_binary(uri) -> validate(uri)
      _ -> :error
    end
  end

  def load(_value, _loader, _params), do: :error

  @impl true
  def dump(nil, _dumper, _params), do: {:ok, nil}

  def dump(%URI{} = uri, _dumper, %{name: name}) do
    {:ok, %{"schema" => name, "uri" => URI.to_string(uri)}}
  end

  def dump(_value, _dumper, _params), do: :error

  @impl true
  def equal?(%URI{} = a, %URI{} = b, _params), do: URI.to_string(a) == URI.to_string(b)
  def equal?(a, b, _params), do: a == b

  @impl true
  def embed_as(_format, _params), do: :dump

  @impl true
  def format(%{repo: repo}), do: "#GitStore.Reference<#{inspect(repo)}>"

  # Stored with string keys; dumped, before encoding, possibly with atoms.
  defp get(map, key), do: Map.get(map, Atom.to_string(key), Map.get(map, key))

  defp validate(""), do: :error

  defp validate(uri) do
    case URI.new(uri) do
      {:ok, uri} -> {:ok, uri}
      {:error, _part} -> :error
    end
  end
end
