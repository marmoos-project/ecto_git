defmodule GitStore.Codec.FrontMatter do
  @moduledoc """
  Documents made of a YAML front matter block and a markdown body, for use with `GitStore.Codec`:

      ---
      name: GitStore
      ---
      Body
  """

  @front_matter ~r/\A---\r?\n(?:(.*?)\r?\n)?---(?:\r?\n|\z)(.*)\z/s

  @type error :: :invalid_front_matter | {:invalid_yaml, String.t()}

  @doc """
  Encodes `matter` as a front matter block followed by `body`.

  Keys are sorted, `nil` values are left out, at any depth.
  """
  @spec encode(map(), String.t() | nil) :: String.t()
  def encode(matter, body \\ nil) when is_map(matter) do
    yaml = matter |> compact() |> Ymlr.document!(sort_maps: true)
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

  defp compact(%_{} = struct), do: struct

  defp compact(map) when is_map(map) do
    for {k, v} <- map, not is_nil(v), into: %{}, do: {k, compact(v)}
  end

  defp compact(list) when is_list(list), do: Enum.map(list, &compact/1)
  defp compact(value), do: value
end
