defmodule GitStore.Gitmodules do
  @moduledoc """
  Reads and writes a repository's `.gitmodules`, where its submodules are
  declared.

  A relation stored as a submodule is never checked out: its `url` names a
  repository next to this one, `../<id>`, `id` being the repository's Ecto
  prefix (see `GitStore.Adapter.repository/2`). As a relative URL,
  git resolves it against the superproject's remote, so a server holding the
  repositories side by side resolves it too.

  The modules are a map, by submodule name, of their keys (lower case) and
  values. `put/3` names a submodule after its path, as `git submodule add`
  does. `.gitmodules` is a git config file: this module reads what git writes
  there (quoted values, escapes, comments, case-insensitive keys) and writes
  what git reads. Sections other than `submodule` are skipped, so they are
  lost on a write; so are comments.
  """

  alias GitStore.Adapter

  @file_name ".gitmodules"

  @typedoc "Submodules, by name: their keys and values."
  @type t :: %{String.t() => %{String.t() => String.t()}}

  @type parse_error :: {:invalid_line, pos_integer(), String.t()}

  @type link_error ::
          {:missing_key, String.t(), String.t()}
          | {:invalid_path, String.t(), String.t()}
          | {:invalid_url, String.t(), String.t()}
          | {:duplicate_path, String.t()}

  @doc "The file name, relative to the repository."
  @spec file_name() :: String.t()
  def file_name, do: @file_name

  @doc """
  Reads the `.gitmodules` of the repository at `dir`; a missing file is no
  submodule.
  """
  @spec read(Path.t()) :: {:ok, t()} | {:error, File.posix() | parse_error()}
  def read(dir) do
    case File.read(Path.join(dir, @file_name)) do
      {:ok, string} -> parse(string)
      {:error, :enoent} -> {:ok, %{}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Writes `modules` as the `.gitmodules` of the repository at `dir`. It is
  neither staged nor committed.
  """
  @spec write(Path.t(), t()) :: :ok | {:error, File.posix()}
  def write(dir, modules) do
    File.write(Path.join(dir, @file_name), dump(modules))
  end

  @doc """
  The URL of the repository `id`, next to this one: `../<id>`.

  Raises `ArgumentError` if `id` is not a repository prefix.
  """
  @spec url(String.t()) :: String.t()
  def url(id) do
    if Adapter.prefix?(id),
      do: "../" <> id,
      else: raise(ArgumentError, "invalid repository id: #{inspect(id)}")
  end

  @doc """
  The id of the repository at `url`, if it is `../<id>`, `id` a repository
  prefix: anything else could reach outside the repositories' root.
  """
  @spec id(String.t()) :: {:ok, String.t()} | :error
  def id("../" <> id) do
    if Adapter.prefix?(id), do: {:ok, id}, else: :error
  end

  def id(_url), do: :error

  @doc """
  Declares the submodule at `path`, linked to the repository `id`, named after
  its path. Replaces one already at `path`, under any name, keeping its other
  keys.

  Raises `ArgumentError` on an unsafe path or an invalid id.
  """
  @spec put(t(), Path.t(), String.t()) :: t()
  def put(modules, path, id) do
    unless path?(path), do: raise(ArgumentError, "invalid submodule path: #{inspect(path)}")

    {keys, modules} =
      case name_at(modules, path) do
        nil -> {%{}, modules}
        name -> Map.pop(modules, name)
      end

    Map.put(modules, path, Map.merge(keys, %{"path" => path, "url" => url(id)}))
  end

  @doc "Removes the submodule at `path`, whatever its name."
  @spec delete(t(), Path.t()) :: t()
  def delete(modules, path) do
    case name_at(modules, path) do
      nil -> modules
      name -> Map.delete(modules, name)
    end
  end

  defp name_at(modules, path) do
    Enum.find_value(modules, fn {name, keys} -> if keys["path"] == path, do: name end)
  end

  @doc """
  The links `modules` declare: the repository id, by submodule path.

  Every submodule must have a `path`, relative and inside the repository, and
  a `url` that `id/1` accepts, and no two may share a path. `.gitmodules` may
  come from a remote, so this is checked before following any link.
  """
  @spec links(t()) :: {:ok, %{Path.t() => String.t()}} | {:error, link_error()}
  def links(modules) do
    modules
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{}}, fn {name, keys}, {:ok, links} ->
      case link(name, keys) do
        {:ok, {path, _id}} when is_map_key(links, path) ->
          {:halt, {:error, {:duplicate_path, path}}}

        {:ok, {path, id}} ->
          {:cont, {:ok, Map.put(links, path, id)}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp link(name, keys) do
    with {:ok, path} <- fetch_key(name, keys, "path"),
         {:ok, url} <- fetch_key(name, keys, "url"),
         {:path, true} <- {:path, path?(path)},
         {:ok, id} <- id(url) do
      {:ok, {path, id}}
    else
      {:path, false} -> {:error, {:invalid_path, name, keys["path"]}}
      :error -> {:error, {:invalid_url, name, keys["url"]}}
      error -> error
    end
  end

  defp fetch_key(name, keys, key) do
    case keys do
      %{^key => value} -> {:ok, value}
      _ -> {:error, {:missing_key, name, key}}
    end
  end

  @doc """
  Whether `path` is a safe submodule path: relative, normalised, not empty,
  and not in `.git`, where git refuses a submodule.
  """
  @spec path?(String.t()) :: boolean()
  def path?(path) do
    with {:ok, ^path} <- Path.safe_relative(path),
         [_ | _] = segments <- Path.split(path),
         ^path <- Path.join(segments),
         false <- ".git" in segments or "." in segments or String.contains?(path, <<0>>) do
      true
    else
      _ -> false
    end
  end

  ## Format

  @doc """
  Parses a `.gitmodules`. A key outside a `submodule` section is skipped; one
  given twice keeps its last value, as git reads it.
  """
  @spec parse(String.t()) :: {:ok, t()} | {:error, parse_error()}
  def parse(string) do
    string
    |> String.split(~r/\r?\n/)
    |> Enum.with_index(1)
    |> Enum.reduce_while({%{}, nil}, fn {line, number}, {modules, section} ->
      case parse_line(line) do
        :blank ->
          {:cont, {modules, section}}

        {:submodule, name} ->
          {:cont, {Map.put_new(modules, name, %{}), name}}

        :other_section ->
          {:cont, {modules, nil}}

        {:key, _key, _value} when section == nil ->
          {:cont, {modules, nil}}

        {:key, key, value} ->
          {:cont, {Map.update!(modules, section, &Map.put(&1, key, value)), section}}

        :error ->
          {:halt, {:error, {:invalid_line, number, line}}}
      end
    end)
    |> case do
      {:error, _} = error -> error
      {modules, _section} -> {:ok, modules}
    end
  end

  @blank ~r/^\s*(?:[#;].*)?$/
  @submodule ~r/^\s*\[\s*submodule\s+"((?:[^"\\]|\\.)*)"\s*\]\s*(?:[#;].*)?$/i
  @section ~r/^\s*\[[^\]"]*(?:"(?:[^"\\]|\\.)*")?\s*\]\s*(?:[#;].*)?$/
  @key ~r/^\s*([A-Za-z][A-Za-z0-9-]*)\s*(?:=(.*))?$/

  defp parse_line(line) do
    cond do
      Regex.match?(@blank, line) ->
        :blank

      match = Regex.run(@submodule, line, capture: :all_but_first) ->
        {:submodule, unescape_name(hd(match))}

      Regex.match?(@section, line) ->
        :other_section

      match = Regex.run(@key, line, capture: :all_but_first) ->
        case match do
          # A key alone is a true boolean.
          [key] ->
            {:key, String.downcase(key), "true"}

          [key, value] ->
            with {:ok, value} <- parse_value(value), do: {:key, String.downcase(key), value}
        end

      true ->
        :error
    end
  end

  defp unescape_name(name), do: String.replace(name, ~r/\\(.)/, "\\1")

  # Outside quotes, a comment ends the value and surrounding whitespace is
  # dropped; inside, everything up to the closing quote is kept. Escapes work
  # in both.
  defp parse_value(value), do: parse_value(value, false, "", "")

  # `acc` is the value so far, `pending` the unquoted whitespace not yet known
  # to be inside it.
  defp parse_value("", false, acc, _pending), do: {:ok, acc}
  defp parse_value("", true, _acc, _pending), do: :error

  defp parse_value(<<"\\", c, rest::binary>>, quoted, acc, pending) do
    case escape(c) do
      nil -> :error
      char -> parse_value(rest, quoted, acc <> pending <> char, "")
    end
  end

  # A line continuation: not written by git in .gitmodules.
  defp parse_value("\\", _quoted, _acc, _pending), do: :error

  defp parse_value(<<"\"", rest::binary>>, quoted, acc, pending),
    do: parse_value(rest, not quoted, acc <> pending, "")

  defp parse_value(<<c, _rest::binary>>, false, acc, _pending) when c in [?#, ?;],
    do: {:ok, acc}

  defp parse_value(<<c, rest::binary>>, false, acc, pending) when c in [?\s, ?\t] do
    if acc == "",
      do: parse_value(rest, false, acc, ""),
      else: parse_value(rest, false, acc, pending <> <<c>>)
  end

  defp parse_value(<<c::utf8, rest::binary>>, quoted, acc, pending),
    do: parse_value(rest, quoted, acc <> pending <> <<c::utf8>>, "")

  defp parse_value(_invalid, _quoted, _acc, _pending), do: :error

  defp escape(?n), do: "\n"
  defp escape(?t), do: "\t"
  defp escape(?b), do: "\b"
  defp escape(?"), do: "\""
  defp escape(?\\), do: "\\"
  defp escape(_c), do: nil

  @doc """
  Writes `modules` as a `.gitmodules`: by name, `path` then `url` then the
  other keys, each sorted, so that the file only changes with them.

  Raises `ArgumentError` on a key git would not read.
  """
  @spec dump(t()) :: String.t()
  def dump(modules) do
    modules
    |> Enum.sort()
    |> Enum.map_join(fn {name, keys} ->
      ~s([submodule "#{escape_name(name)}"]\n) <>
        (keys
         |> Enum.sort_by(fn {key, _value} -> {key_order(key), key} end)
         |> Enum.map_join(fn {key, value} -> "\t#{key!(key)} = #{dump_value(value)}\n" end))
    end)
  end

  defp key_order("path"), do: 0
  defp key_order("url"), do: 1
  defp key_order(_key), do: 2

  defp key!(key) do
    if Regex.match?(~r/^[A-Za-z][A-Za-z0-9-]*$/, key),
      do: key,
      else: raise(ArgumentError, "invalid .gitmodules key: #{inspect(key)}")
  end

  defp escape_name(name) do
    if String.contains?(name, ["\n", <<0>>]),
      do: raise(ArgumentError, "invalid submodule name: #{inspect(name)}")

    String.replace(name, ~r/["\\]/, "\\\\\\0")
  end

  # Quoted when unquoted whitespace would be dropped or a character would
  # start a comment.
  defp dump_value(value) do
    escaped =
      value
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")
      |> String.replace("\t", "\\t")
      |> String.replace("\b", "\\b")

    if value != String.trim(value) or String.contains?(value, ["#", ";"]),
      do: ~s("#{escaped}"),
      else: escaped
  end
end
