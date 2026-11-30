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
  `1.`, `.5` or `1.e3` as floats: a plain `- 1.` comes back as `1.0`. A
  string Ymlr writes plain that does not decode to itself is written
  single-quoted. Map keys are left as they are.

  The distinct plain strings are decoded together, in one parse, as the
  elements of a block sequence (`- <string>` per line): one parse per string
  costs about 0.4 ms, seconds for a document of thousands of strings. A plain
  string has no line break, so it is one element on its own line; should the
  sequence not parse, or not give one element per string, each string is
  decoded on its own. So is one starting like a document marker (`---`,
  `...`), which reads as itself inside a sequence but not on its own: the
  output is the same as decoding each string on its own.
  """
  @spec protect_strings(term()) :: term()
  def protect_strings(term) do
    misread = term |> plain_strings(MapSet.new()) |> MapSet.to_list() |> misread()
    quote_misread(term, misread)
  end

  defp plain_strings(%_{}, acc), do: acc
  defp plain_strings(map, acc) when is_map(map), do: map |> Map.values() |> plain_strings(acc)
  defp plain_strings(list, acc) when is_list(list), do: Enum.reduce(list, acc, &plain_strings/2)

  defp plain_strings(string, acc) when is_binary(string),
    do: if(plain?(string), do: MapSet.put(acc, string), else: acc)

  defp plain_strings(_value, acc), do: acc

  defp plain?(string), do: IO.iodata_to_binary(Ymlr.Encode.string(string, 0)) == string

  # The strings of `strings` that do not decode to themselves. One that
  # starts like a document marker (`---`, `...`) means something else on its
  # own than inside a sequence: it is decoded on its own, as 0.1.1 did.
  defp misread(strings) do
    {markers, rest} = Enum.split_with(strings, &String.starts_with?(&1, ["---", "..."]))
    MapSet.union(misread_each(markers), misread_together(rest))
  end

  defp misread_together([]), do: MapSet.new()

  defp misread_together(strings) do
    yaml = IO.iodata_to_binary(Enum.map(strings, &["- ", &1, ?\n]))
    count = length(strings)

    case YamlElixir.read_from_string(yaml) do
      {:ok, values} when is_list(values) and length(values) == count ->
        for {string, value} <- Enum.zip(strings, values),
            value != string,
            into: MapSet.new(),
            do: string

      _other ->
        misread_each(strings)
    end
  end

  defp misread_each(strings) do
    for string <- strings,
        YamlElixir.read_from_string(string) != {:ok, string},
        into: MapSet.new(),
        do: string
  end

  defp quote_misread(%_{} = struct, _misread), do: struct

  defp quote_misread(map, misread) when is_map(map),
    do: Map.new(map, fn {k, v} -> {k, quote_misread(v, misread)} end)

  defp quote_misread(list, misread) when is_list(list),
    do: Enum.map(list, &quote_misread(&1, misread))

  defp quote_misread(string, misread) when is_binary(string) do
    if MapSet.member?(misread, string),
      do: %__MODULE__.Quoted{string: string},
      else: string
  end

  defp quote_misread(value, _misread), do: value
end
