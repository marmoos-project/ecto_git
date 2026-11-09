defmodule GitStore.GitmodulesTest do
  use ExUnit.Case, async: true

  alias GitStore.Gitmodules

  describe "parse/1" do
    test "reads what git submodule add writes" do
      assert {:ok, %{"ship" => %{"path" => "ship", "url" => "../9a71"}}} =
               Gitmodules.parse(~s([submodule "ship"]\n\tpath = ship\n\turl = ../9a71\n))
    end

    test "keys are case-insensitive, the last value wins, a key alone is true" do
      assert {:ok, %{"a" => %{"path" => "b", "shallow" => "true"}}} =
               Gitmodules.parse(~s([submodule "a"]\nPath = a\npath = b\nshallow\n))
    end

    test "quotes, escapes, comments and whitespace" do
      string = """
      # comment
      ; comment
      [submodule "with \\"quote\\""]  # comment
        url = "  spaced  # not a comment" # a comment
        path = a  b  ; comment
        branch = tab\\tescaped \\\\ back
      """

      assert {:ok,
              %{
                ~s(with "quote") => %{
                  "url" => "  spaced  # not a comment",
                  "path" => "a  b",
                  "branch" => "tab\tescaped \\ back"
                }
              }} = Gitmodules.parse(string)
    end

    test "skips other sections and keys outside a submodule" do
      assert {:ok, %{"a" => %{"path" => "a"}}} =
               Gitmodules.parse(
                 ~s(orphan = 1\n[core]\nbare = false\n[submodule "a"]\npath = a\n[other "x"]\npath = z\n)
               )
    end

    test "an empty file is no submodule" do
      assert {:ok, %{}} = Gitmodules.parse("")
    end

    test "invalid lines" do
      for {line, string} <- [
            {2, ~s([submodule "a"]\n= value\n)},
            {2, ~s([submodule "a"]\npath = "unterminated\n)},
            {2, ~s([submodule "a"]\npath = bad \\q escape\n)},
            {2, ~s([submodule "a"]\npath = continued \\\n)},
            {1, ~s([submodule "a"\n)}
          ] do
        assert {:error, {:invalid_line, ^line, _}} = Gitmodules.parse(string), string
      end
    end
  end

  describe "dump/1" do
    test "sorted by name, path and url first" do
      modules = %{
        "z" => %{"url" => "../z", "path" => "z", "branch" => "main"},
        "a" => %{"url" => "../a", "path" => "a"}
      }

      assert Gitmodules.dump(modules) ==
               ~s([submodule "a"]\n\tpath = a\n\turl = ../a\n) <>
                 ~s([submodule "z"]\n\tpath = z\n\turl = ../z\n\tbranch = main\n)
    end

    test "round-trips through parse/1" do
      modules = %{
        ~s(we"ird\\name) => %{
          "path" => "a b",
          "url" => " lead # and ; trail ",
          "branch" => "tab\t, newline\n, quote\", backslash\\, backspace\b"
        }
      }

      assert {:ok, ^modules} = modules |> Gitmodules.dump() |> Gitmodules.parse()
    end

    test "an invalid key or name raises" do
      assert_raise ArgumentError, ~r/invalid .gitmodules key/, fn ->
        Gitmodules.dump(%{"a" => %{"bad key" => "x"}})
      end

      assert_raise ArgumentError, ~r/invalid submodule name/, fn ->
        Gitmodules.dump(%{"a\nb" => %{"path" => "x"}})
      end
    end
  end

  describe "with git" do
    @describetag :tmp_dir

    defp git_config(file, args) do
      {output, 0} = System.cmd("git", ["config", "--file", file | args], stderr_to_stdout: true)
      output
    end

    test "git reads what dump/1 writes", %{tmp_dir: dir} do
      modules = %{
        ~s(we"ird) => %{"path" => "a b", "url" => " lead # trail ", "branch" => "t\tq\"b\\"}
      }

      :ok = Gitmodules.write(dir, modules)
      file = Path.join(dir, ".gitmodules")

      assert git_config(file, ["--get", ~s(submodule.we"ird.path)]) == "a b\n"
      assert git_config(file, ["--get", ~s(submodule.we"ird.url)]) == " lead # trail \n"
      assert git_config(file, ["--get", ~s(submodule.we"ird.branch)]) == "t\tq\"b\\\n"
    end

    test "read/1 reads what git writes", %{tmp_dir: dir} do
      file = Path.join(dir, ".gitmodules")
      git_config(file, ["submodule.ship.path", "ship"])
      git_config(file, ["submodule.ship.url", "../9a71"])
      git_config(file, ["submodule.odd.path", "odd"])
      git_config(file, ["submodule.odd.url", " x # y\t\"z\\ "])

      assert {:ok,
              %{
                "ship" => %{"path" => "ship", "url" => "../9a71"},
                "odd" => %{"path" => "odd", "url" => " x # y\t\"z\\ "}
              }} = Gitmodules.read(dir)
    end

    test "read/1 of a repository without .gitmodules", %{tmp_dir: dir} do
      assert {:ok, %{}} = Gitmodules.read(dir)
    end
  end

  describe "url/1 and id/1" do
    test "a sibling repository" do
      assert Gitmodules.url("9a71") == "../9a71"
      assert {:ok, "9a71"} = Gitmodules.id("../9a71")
    end

    test "anything that could leave the root is refused" do
      for url <- [
            "../../x",
            "../a/b",
            "../",
            "../.",
            "../..",
            "../.git",
            "./x",
            "x",
            "/abs",
            "https://host/x.git",
            "file:///etc"
          ] do
        assert :error = Gitmodules.id(url), url
      end

      assert_raise ArgumentError, fn -> Gitmodules.url("a/b") end
    end
  end

  describe "put/3, delete/2 and links/1" do
    test "put/3 names the submodule after its path" do
      assert %{"ship" => %{"path" => "ship", "url" => "../s1"}} =
               Gitmodules.put(%{}, "ship", "s1")
    end

    test "put/3 replaces the submodule at its path, keeping its other keys" do
      modules = %{"old" => %{"path" => "ship", "url" => "../s1", "branch" => "main"}}

      assert Gitmodules.put(modules, "ship", "s2") == %{
               "ship" => %{"path" => "ship", "url" => "../s2", "branch" => "main"}
             }
    end

    test "put/3 refuses an unsafe path" do
      for path <- ["../x", "/x", ".git", "a/.git/b", "a/./b", "a//b", "a/", ""] do
        assert_raise ArgumentError, ~r/invalid submodule path/, fn ->
          Gitmodules.put(%{}, path, "s1")
        end
      end
    end

    test "delete/2 removes by path" do
      modules = %{"old" => %{"path" => "ship", "url" => "../s1"}}
      assert Gitmodules.delete(modules, "ship") == %{}
      assert Gitmodules.delete(modules, "other") == modules
    end

    test "links/1 gives the repository id by path" do
      modules =
        %{}
        |> Gitmodules.put("ship", "s1")
        |> Gitmodules.put("voyages/v1", "v1")

      assert {:ok, %{"ship" => "s1", "voyages/v1" => "v1"}} = Gitmodules.links(modules)
    end

    test "links/1 checks every submodule" do
      for {modules, error} <- [
            {%{"a" => %{"url" => "../a"}}, {:missing_key, "a", "path"}},
            {%{"a" => %{"path" => "a"}}, {:missing_key, "a", "url"}},
            {%{"a" => %{"path" => "../a", "url" => "../a"}}, {:invalid_path, "a", "../a"}},
            {%{"a" => %{"path" => "a", "url" => "../../a"}}, {:invalid_url, "a", "../../a"}},
            {%{
               "a" => %{"path" => "x", "url" => "../a"},
               "b" => %{"path" => "x", "url" => "../b"}
             }, {:duplicate_path, "x"}}
          ] do
        assert {:error, ^error} = Gitmodules.links(modules)
      end
    end
  end
end
