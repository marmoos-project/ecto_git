defmodule GitStore.LFS.Pointer do
  @moduledoc """
  The git LFS pointer file, spec v1: what a repository holds instead of a
  large media's content.

      version https://git-lfs.github.com/spec/v1
      oid sha256:4d7a214614ab2935c943f9e0ff69d22eadbb8f32b1258daaa5e2ca24d17e2393
      size 12345

  Keys after `version` are sorted, each line ends with a newline. A file is
  a pointer only if it is under 1024 bytes and parses.
  """

  @version "https://git-lfs.github.com/spec/v1"
  @max_bytes 1024

  @typedoc "An LFS object: the lowercase hex SHA-256 of its content, and its size."
  @type t :: %{oid: String.t(), size: non_neg_integer()}

  @doc "The pointer to the object `oid` of `size` bytes."
  @spec encode(String.t(), non_neg_integer()) :: String.t()
  def encode(oid, size), do: "version #{@version}\noid sha256:#{oid}\nsize #{size}\n"

  @doc "The object `data` points to, if it is a pointer."
  @spec parse(binary()) :: {:ok, t()} | :error
  def parse(data) when is_binary(data) and byte_size(data) < @max_bytes do
    with ["version " <> @version | lines] <- String.split(data, "\n", trim: true),
         %{"oid" => "sha256:" <> oid, "size" => size} <- fields(lines),
         true <- oid =~ ~r/\A[0-9a-f]{64}\z/,
         {size, ""} when size >= 0 <- Integer.parse(size) do
      {:ok, %{oid: oid, size: size}}
    else
      _not_a_pointer -> :error
    end
  end

  def parse(_data), do: :error

  @doc "Whether a file of `size` bytes may be a pointer: under 1024 bytes."
  @spec candidate?(non_neg_integer()) :: boolean()
  def candidate?(size), do: size < @max_bytes

  defp fields(lines) do
    Enum.reduce_while(lines, %{}, fn line, acc ->
      case String.split(line, " ", parts: 2) do
        [key, value] -> {:cont, Map.put(acc, key, value)}
        _other -> {:halt, :error}
      end
    end)
  end
end
