defmodule GitStore.ReleaseScriptTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @script Path.expand("../scripts/release.sh", __DIR__)

  setup %{tmp_dir: dir} do
    File.write!(Path.join(dir, "mix.exs"), """
    defmodule GitStore.MixProject do
      @version "0.3.0"
    end
    """)

    File.write!(Path.join(dir, "CHANGELOG.md"), """
    # Changelog

    ## [Unreleased]

    ## [0.3.0] - 2027-01-10

    ### Added

    - Something.

    ## [0.1.5] - 2026-12-15

    - Something else.

    [0.3.0]: https://example.com/0.3.0
    """)

    :ok
  end

  defp run(dir, args), do: System.cmd(@script, args, cd: dir, stderr_to_stdout: true)

  defp edit!(dir, file, from, to) do
    path = Path.join(dir, file)
    content = File.read!(path)
    assert content =~ from
    File.write!(path, String.replace(content, from, to))
  end

  test "check accepts the version of mix.exs, dated in the changelog", %{tmp_dir: dir} do
    assert {"", 0} = run(dir, ["check", "v0.3.0"])
  end

  test "check refuses a tag that isn't the version of mix.exs", %{tmp_dir: dir} do
    assert {"the tag is v0.1.5, mix.exs has version 0.3.0\n", 1} = run(dir, ["check", "v0.1.5"])
    assert {_message, 1} = run(dir, ["check", "v0.3.0-rc.1"])
  end

  test "check refuses a version with no dated section", %{tmp_dir: dir} do
    edit!(dir, "CHANGELOG.md", "## [0.3.0] - 2027-01-10", "## [0.3.0]")
    assert {"CHANGELOG.md has no section" <> _, 1} = run(dir, ["check", "v0.3.0"])
  end

  test "check refuses an empty section, and another version's", %{tmp_dir: dir} do
    edit!(dir, "CHANGELOG.md", "### Added\n\n- Something.\n", "")
    assert {"CHANGELOG.md has no section" <> _, 1} = run(dir, ["check", "v0.3.0"])

    # A dot is a dot.
    edit!(dir, "CHANGELOG.md", "## [0.1.5]", "## [0.3.0.1]")
    edit!(dir, "mix.exs", "0.3.0", "0.3.0x1")
    assert {"CHANGELOG.md has no section" <> _, 1} = run(dir, ["check", "v0.3.0x1"])
  end

  test "notes prints the section, up to the next one or the links", %{tmp_dir: dir} do
    assert {"\n### Added\n\n- Something.\n\n", 0} = run(dir, ["notes", "v0.3.0"])
    assert {"\n- Something else.\n\n", 0} = run(dir, ["notes", "v0.1.5"])
  end

  test "anything else shows how to use it", %{tmp_dir: dir} do
    for args <- [[], ["check"], ["check", "0.3.0"], ["publish", "v0.3.0"]] do
      assert {"usage: " <> _, 2} = run(dir, args)
    end
  end
end
