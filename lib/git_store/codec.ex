defmodule GitStore.Codec do
  @moduledoc """
  Describe behaviour for git backed model codecs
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

  @callback embedded_format :: atom()

  @doc """
  The extension of a document's file, without the leading dot.
  """
  @callback ext() :: String.t()

  @callback decode(binary()) :: {:ok, document(), body()} | {:error, any()}

  @callback encode(document(), body()) :: {:ok, binary()} | {:error, any()}
end
