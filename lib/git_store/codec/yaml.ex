defmodule GitStore.Codec.Yaml do
  @moduledoc """
  Stores a document as a plain YAML file, at `<repository>/<source>/<id>.yaml`,
  `<source>` being the struct's source: see `GitStore.Schema`.

  For documents with no body and a deep structure, better read and diffed as
  YAML than as a markdown front matter. The document is one YAML mapping,
  written by the rules of `GitStore.Codec.FrontMatter.encode/2`: keys sorted
  at any depth, `nil` values left out, lists in their order.

      api_version: 1
      items:
        - id: engine
          title: Engine
      title: Before leaving

  A schema using this codec declares no body field: a body is refused when
  encoding. `api_version` is written and checked by `GitStore.Schema`, as
  with any codec.
  """
  @behaviour GitStore.Codec

  alias GitStore.Codec.FrontMatter
  alias GitStore.Schema

  @ext "yaml"
  @embedded_format :yaml

  @type error :: :body_not_supported | :invalid_yaml | {:invalid_yaml, String.t()}

  @impl GitStore.Codec
  def embedded_format, do: @embedded_format

  @impl GitStore.Codec
  def ext, do: @ext

  @impl GitStore.Codec
  def path(adapter_meta, schema_meta, fields),
    do: Schema.path(adapter_meta, schema_meta, fields, @ext)

  @doc """
  Encodes `document` as one YAML mapping. Any body but `nil` is
  `{:error, :body_not_supported}`.
  """
  @impl GitStore.Codec
  @spec encode(map(), GitStore.Codec.body()) :: {:ok, String.t()} | {:error, error()}
  def encode(document, nil) when is_map(document) do
    yaml =
      document
      |> FrontMatter.compact()
      |> FrontMatter.protect_strings()
      |> Ymlr.Encode.to_s!(sort_maps: true)

    {:ok, yaml <> "\n"}
  end

  def encode(_document, _body), do: {:error, :body_not_supported}

  @doc """
  Decodes a YAML file into its mapping, with string keys, and a `nil` body.

  Dates and times come back as strings. An empty file is `%{}`. A top level
  that is not a mapping is `{:error, :invalid_yaml}`; YAML that does not
  parse is `{:error, {:invalid_yaml, message}}`.
  """
  @impl GitStore.Codec
  @spec decode(String.t()) :: {:ok, map(), nil} | {:error, error()}
  def decode(string) do
    case YamlElixir.read_from_string(string) do
      {:ok, document} when is_map(document) -> {:ok, document, nil}
      {:ok, nil} -> {:ok, %{}, nil}
      {:ok, _} -> {:error, :invalid_yaml}
      {:error, e} -> {:error, {:invalid_yaml, Exception.message(e)}}
    end
  end
end
