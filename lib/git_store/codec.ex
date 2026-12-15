defmodule GitStore.Codec do
  @moduledoc """
  How a document is written to its file and read back, as a behaviour.

  `GitStore.Codec.Markdown` and `GitStore.Codec.Yaml` are its
  implementations. A schema names its codec with
  `use GitStore.Schema, codec: MyCodec`.
  """
  alias Ecto.Adapter.Schema

  @type body() :: binary() | nil

  @typedoc """
  A document's fields, by name. Names are strings: they are read from files,
  which must not create atoms.
  """
  @type document() :: %{optional(String.t()) => term()}

  @doc """
  The absolute path of a document, from its primary key in `fields`.
  """
  @callback path(Schema.adapter_meta(), Schema.schema_meta(), Schema.fields()) :: Path.t()

  @doc """
  The format that `Ecto.embedded_load/3` is given to load what `c:decode/1`
  returns.
  """
  @callback embedded_format :: atom()

  @doc """
  The extension of a document's file, without the leading dot.
  """
  @callback ext() :: String.t()

  @doc """
  The fields and the body in the content of a file. `nil` is no body.
  """
  @callback decode(binary()) :: {:ok, document(), body()} | {:error, any()}

  @doc """
  The content of a document's file, from its fields and its body.
  """
  @callback encode(document(), body()) :: {:ok, binary()} | {:error, any()}
end
