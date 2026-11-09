defmodule GitStore.Codec.Markdown do
  @moduledoc """
  Stores a model as a markdown document with a YAML front matter, at
  `<repository>/<dir>/<id>.md`, `<dir>` being the schema's
  `GitStore.Schema.dir_field/1`, or its source.
  """
  @behaviour GitStore.Codec

  alias GitStore.Codec.FrontMatter
  alias GitStore.Schema

  @ext "md"
  @embedded_format :yaml

  @impl GitStore.Codec
  def embedded_format, do: @embedded_format

  @impl GitStore.Codec
  def ext, do: @ext

  @impl GitStore.Codec
  def path(adapter_meta, schema_meta, fields),
    do: Schema.path(adapter_meta, schema_meta, fields, @ext)

  @impl GitStore.Codec
  def decode(string), do: FrontMatter.decode(string)

  @impl GitStore.Codec
  def encode(document, body), do: {:ok, FrontMatter.encode(document, body)}
end
