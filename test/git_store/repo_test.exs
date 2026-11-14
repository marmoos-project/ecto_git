defmodule GitStore.RepoTest do
  use ExUnit.Case, async: true

  import Ecto.Changeset, only: [change: 2]

  alias GitStore.Schema
  alias GitStore.Test.{LogEntry, Trip, Voyage}

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule NotSingleton do
    use GitStore.Schema

    repo "odd" do
      document(:entry, LogEntry)
    end
  end

  defp compile(code) do
    Code.compile_string("""
    defmodule GitStore.RepoTest.M#{System.unique_integer([:positive])} do
      use GitStore.Schema
      #{code}
    end
    """)
  end

  describe "repo/2" do
    test "__git_schema__/1 answers the keys common to documents and repos" do
      for module <- [Voyage, Trip],
          key <- [:type, :collections, :collection_dirs, :documents, :singleton] do
        module.__git_schema__(key)
      end

      assert Voyage.__git_schema__(:singleton) == false
      assert Trip.__git_schema__(:documents) == %{}
    end

    test "declares documents and collections, by name" do
      assert Schema.type(Voyage) == :repo
      assert Schema.type(Trip) == :document
      assert Voyage.__git_schema__(:name) == "voyage"
      assert Schema.documents(Voyage) == %{meta: Trip}
      assert Schema.collections(Voyage) == %{logbook: LogEntry}
      assert Schema.documents(Trip) == %{}
    end

    test "is not an Ecto schema" do
      refute function_exported?(Voyage, :__schema__, 1)
    end

    test "a name is declared once, among documents and collections" do
      assert_raise ArgumentError, ~r/:a declared twice/, fn ->
        compile(~s|repo "r" do\ndocument(:a, Foo)\ncollection(:a, Bar)\nend|)
      end
    end

    test "needs a name, a directory name and a schema module" do
      assert_raise ArgumentError, ~r/repo\/2 needs a name/, fn ->
        compile(~s|repo :r do\nend|)
      end

      assert_raise ArgumentError, ~r/document\/2 needs a directory name/, fn ->
        compile(~s|repo "r" do\ndocument("a", Foo)\nend|)
      end

      assert_raise ArgumentError, ~r/document\/2 needs a schema module/, fn ->
        compile(~s|repo "r" do\ndocument(:a, "Foo")\nend|)
      end
    end

    test "document(name, schema) is only in a repo" do
      assert_raise ArgumentError, ~r/must be called in a repo\/2 block/, fn ->
        compile(~s|document(:a, Foo)|)
      end

      assert_raise ArgumentError, ~r/must be called in a repo\/2 block/, fn ->
        compile(~s|repo "r" do\nend\ndocument(:a, Foo)|)
      end
    end

    test "a module defines one document or one repo" do
      assert_raise ArgumentError, ~r/already defines a document or a repo/, fn ->
        compile(~s|repo "r" do\nend\ndocument "x" do\nend|)
      end

      assert_raise ArgumentError, ~r/already defines a document or a repo/, fn ->
        compile(~s|repo "r" do\nend\nrepo "s" do\nend|)
      end
    end
  end

  describe "with a repository" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      root = Path.join(dir, "repos")
      start_supervised!({Repo, path: root, flat: true})
      %{root: root}
    end

    test "build/3 and get/4 write and read a singleton at the root", %{root: root} do
      trip = GitStore.build(Voyage, :meta, name: "Out", description: "To the cape\n")
      assert %Trip{name: "Out"} = trip

      inserted = Repo.insert!(trip, prefix: "v")
      assert File.read!(Path.join(root, "v/meta.md")) =~ "name: Out"
      refute File.read!(Path.join(root, "v/meta.md")) =~ "singleton"

      Repo.update!(change(inserted, name: "Back"))

      assert {:ok, %Trip{name: "Back", description: "To the cape\n"} = read} =
               GitStore.get(Repo, Voyage, :meta, prefix: "v")

      assert Ecto.get_meta(read, :prefix) == "v"
      assert Ecto.get_meta(read, :source) == "meta"

      Repo.delete!(read)
      refute File.exists?(Path.join(root, "v/meta.md"))
    end

    test "a singleton is unique in its repository" do
      Repo.insert!(GitStore.build(Voyage, :meta), prefix: "v")

      assert_raise Ecto.ConstraintError, fn ->
        Repo.insert!(GitStore.build(Voyage, :meta), prefix: "v")
      end
    end

    test "build/3 and load/4 of a repo's collection", %{root: root} do
      entry = Repo.insert!(GitStore.build(Voyage, :logbook, message: "Cape"), prefix: "v")

      assert File.exists?(Path.join(root, "v/logbook/#{entry.id}.md"))

      assert {:ok, [%LogEntry{message: "Cape"}]} =
               GitStore.load(Repo, Voyage, :logbook, prefix: "v")
    end

    test "get/4 of a missing document" do
      assert {:error, :enoent} = GitStore.get(Repo, Voyage, :meta, prefix: "v")
    end

    test "get/4 raises on an unknown document, or one that is not a singleton" do
      assert_raise ArgumentError, ~r/has no document :nope/, fn ->
        GitStore.get(Repo, Voyage, :nope, prefix: "v")
      end

      assert_raise ArgumentError, ~r/is not a singleton document/, fn ->
        GitStore.get(Repo, NotSingleton, :entry, prefix: "v")
      end
    end
  end
end
