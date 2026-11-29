defmodule GitStore.Codec.FrontMatter do
  @moduledoc """
  Documents made of a YAML front matter block and a markdown body, for use with `GitStore.Codec`:

      ---
      name: GitStore
      ---
      Body
  """

  defmodule Quoted do
    @moduledoc false
    # A string written single-quoted: plain, it would not read back as itself.
    # Only strings Ymlr writes plain are wrapped, so it has no line break or
    # unprintable character.
    defstruct [:string]

    defimpl Ymlr.Encoder do
      def encode(%{string: string}, _indent_level, _opts),
        do: [?', String.replace(string, "'", "''"), ?']
    end
  end

  @front_matter ~r/\A---\r?\n(?:(.*?)\r?\n)?---(?:\r?\n|\z)(.*)\z/s

  @type error :: :invalid_front_matter | {:invalid_yaml, String.t()}

  @doc """
  Encodes `matter` as a front matter block followed by `body`.

  Keys are sorted, `nil` values are left out, at any depth.
  """
  @spec encode(map(), String.t() | nil) :: String.t()
  def encode(matter, body \\ nil) when is_map(matter) do
    yaml = matter |> compact() |> protect_strings() |> Ymlr.document!(sort_maps: true)
    yaml <> "---\n" <> (body || "")
  end

  @doc """
  Decodes a document into its front matter, with string keys, and its body.

  Dates and times come back as strings. An empty body comes back as `nil`,
  as `encode/2` writes a `nil` body: a document without a body round-trips.
  """
  @spec decode(String.t()) :: {:ok, map(), String.t() | nil} | {:error, error()}
  def decode(string) do
    with [_, yaml, body] <- Regex.run(@front_matter, string),
         {:ok, matter} <- YamlElixir.read_from_string(yaml) do
      body = if body == "", do: nil, else: body

      case matter do
        matter when is_map(matter) -> {:ok, matter, body}
        # A front matter block with nothing in it.
        nil -> {:ok, %{}, body}
        _ -> {:error, :invalid_front_matter}
      end
    else
      {:error, %YamlElixir.ParsingError{} = e} -> {:error, {:invalid_yaml, Exception.message(e)}}
      _ -> {:error, :invalid_front_matter}
    end
  end

  @doc """
  Leaves out `nil` values of maps, at any depth, through maps and lists.

  Structs are kept as they are. Shared with `GitStore.Codec.Yaml`, which
  writes documents by the same rules.
  """
  @spec compact(term()) :: term()
  def compact(%_{} = struct), do: struct

  def compact(map) when is_map(map) do
    for {k, v} <- map, not is_nil(v), into: %{}, do: {k, compact(v)}
  end

  def compact(list) when is_list(list), do: Enum.map(list, &compact/1)
  def compact(value), do: value

  @doc """
  Quotes, at any depth, the strings Ymlr would write plain but the decoder
  would not read back as that string.

  Ymlr only quotes what looks like a YAML 1.2 number, while yamerl also reads
  `1.`, `.5` or `1.e3` as floats: a plain `- 1.` comes back as `1.0`. Each
  string Ymlr writes plain is decoded on its own; one that does not decode to
  itself is written single-quoted. Map keys are left as they are.
  """
  @spec protect_strings(term()) :: term()
  def protect_strings(%_{} = struct), do: struct

  def protect_strings(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {k, protect_strings(v)} end)

  def protect_strings(list) when is_list(list), do: Enum.map(list, &protect_strings/1)

  def protect_strings(string) when is_binary(string) do
    if plain?(string) and YamlElixir.read_from_string(string) != {:ok, string},
      do: %__MODULE__.Quoted{string: string},
      else: string
  end

  def protect_strings(value), do: value

  defp plain?(string), do: IO.iodata_to_binary(Ymlr.Encode.string(string, 0)) == string
end
