defmodule GitStore.GuidesTest do
  # Not async: a guide runs in its own current directory, which is global,
  # and they all define `Notebook.*`.
  use ExUnit.Case, async: false

  alias GitStore.Test.Guide

  @guides ["README.md" | Path.wildcard("guides/*.md")]

  setup %{tmp_dir: tmp_dir} do
    root = File.cwd!()
    modules = loaded()
    File.cd!(tmp_dir)

    on_exit(fn ->
      File.cd!(root)
      modules = loaded() -- modules
      Enum.each(modules, &stop/1)

      for module <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)
  end

  for guide <- @guides do
    @external_resource guide
    @content File.read!(guide)

    @tag :tmp_dir
    test guide do
      assert Guide.run!(unquote(guide), @content) > 0
    end
  end

  defp loaded do
    for {module, _file} <- :code.all_loaded(),
        match?("Elixir.Notebook" <> _, Atom.to_string(module)),
        do: module
  end

  # It was linked to the test's process, so it may be stopping already.
  defp stop(name) do
    if pid = Process.whereis(name) do
      ref = Process.monitor(pid)
      Process.exit(pid, :shutdown)

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      end
    end
  end
end
