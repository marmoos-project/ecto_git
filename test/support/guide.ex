defmodule GitStore.Test.Guide do
  @moduledoc """
  Runs a guide as its reader would, in the current directory, block by block:

    * `elixir` blocks are evaluated in order, keeping variables, aliases and
      imports from one to the next. A guide checks itself with matches:
      `{:ok, note} = ...`
    * `console` blocks run each line that starts with `$ ` in a shell, and
      compare what it prints to the lines below it

  Other blocks, and those right after a `<!-- not run -->` line, are skipped.
  """

  @block ~r/^```(elixir|console)\n(.*?)^```$/ms
  @skip "<!-- not run -->\n"

  @doc """
  Runs the guide at `path`. Raises `ExUnit.AssertionError`, naming the guide
  and the line, at the first block that fails. Returns how many blocks ran.
  """
  @spec run!(Path.t(), String.t()) :: non_neg_integer()
  def run!(path, content) do
    {_binding, _env, count} =
      for block <- blocks(content), reduce: {[], Code.env_for_eval(file: path), 0} do
        {binding, env, count} ->
          {binding, env} = run_block(block, path, binding, env)
          {binding, env, count + 1}
      end

    count
  end

  defp blocks(content) do
    for [{start, _}, {lang_start, lang_length}, {code_start, code_length}] <-
          Regex.scan(@block, content, return: :index),
        before = binary_part(content, 0, start),
        not String.ends_with?(before, @skip) do
      %{
        lang: binary_part(content, lang_start, lang_length),
        code: binary_part(content, code_start, code_length),
        # Of the block's first line, after the fence.
        line: length(String.split(before, "\n")) + 1
      }
    end
  end

  defp run_block(%{lang: "elixir"} = block, path, binding, env) do
    block.code
    |> Code.string_to_quoted!(file: path, line: block.line)
    |> expressions()
    |> Enum.reduce({binding, env}, fn expression, {binding, env} ->
      eval(expression, path, binding, env)
    end)
  end

  defp run_block(%{lang: "console"} = block, path, binding, env) do
    for {command, expected, line} <- commands(block) do
      {output, status} = System.cmd("sh", ["-c", command], stderr_to_stdout: true)

      if status != 0 or trim(output) != trim(expected) do
        fail(path, line, """
        $ #{command}

        The guide shows:

        #{trim(expected)}

        It printed (exit status #{status}):

        #{trim(output)}
        """)
      end
    end

    {binding, env}
  end

  defp expressions({:__block__, _meta, expressions}), do: expressions
  defp expressions(expression), do: [expression]

  defp eval(expression, path, binding, env) do
    {_value, binding, env} = Code.eval_quoted_with_env(expression, binding, env)
    {binding, env}
  rescue
    error -> fail(path, line(expression), Exception.format(:error, error, __STACKTRACE__))
  end

  # A pipe or a match has the line of its operator: the first one counts.
  defp line(expression) do
    {_expression, line} =
      Macro.prewalk(expression, nil, fn
        {_form, meta, _args} = node, line -> {node, min(line, meta[:line])}
        node, line -> {node, line}
      end)

    line
  end

  # `[{command, expected output, line}]`
  defp commands(%{code: code, line: first}) do
    code
    |> String.split("\n")
    |> Enum.with_index(first)
    |> Enum.chunk_while(
      nil,
      fn
        {"$ " <> command, line}, nil -> {:cont, {command, [], line}}
        {"$ " <> command, line}, chunk -> {:cont, chunk, {command, [], line}}
        {output, _line}, {command, lines, line} -> {:cont, {command, [output | lines], line}}
      end,
      &{:cont, &1, nil}
    )
    |> Enum.map(fn {command, lines, line} ->
      {command, lines |> Enum.reverse() |> Enum.join("\n"), line}
    end)
  end

  defp trim(output), do: String.trim_trailing(output)

  defp fail(path, line, message) do
    raise ExUnit.AssertionError, message: "#{path}:#{line}: #{message}"
  end
end
