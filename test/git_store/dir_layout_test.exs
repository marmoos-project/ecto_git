defmodule GitStore.DirLayoutTest do
  use ExUnit.Case, async: true

  import Ecto.Changeset, only: [change: 2]
  import ExUnit.CaptureLog

  alias GitStore.Codec.FrontMatter
  alias GitStore.Schema

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule Trip do
    use GitStore.Schema

    alias GitStore.DirLayoutTest.{Entry, Note}

    @primary_key {:path, "meta"}
    schema "/" do
      field(:title, :string)

      has_many(:notes, Note, layout: :dir)
      has_many(:log, Entry, layout: :dir, path: "journal")
    end
  end

  defmodule Note do
    use GitStore.Schema

    alias GitStore.DirLayoutTest.{Reply, Trip}

    @primary_key {:id, :string, autogenerate: false}
    schema "notes" do
      belongs_to(:trip, Trip, layout: :dir)

      field(:title, :string)
      body(:text)

      has_many(:replies, Reply, layout: :dir)
    end
  end

  defmodule Reply do
    use GitStore.Schema

    alias GitStore.DirLayoutTest.Note

    @primary_key {:id, :string, autogenerate: false}
    schema "replies" do
      belongs_to(:note, Note, layout: :dir, field: :folder)

      field(:text, :string)
    end
  end

  defmodule Entry do
    use GitStore.Schema

    alias GitStore.DirLayoutTest.Trip

    schema "journal" do
      belongs_to(:trip, Trip, layout: :dir)

      field(:text, :string)
    end
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({Repo, path: dir})
    %{dir: dir}
  end

  defp write(dir, rel, content) do
    path = Path.join(dir, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp note(dir, rel, title), do: write(dir, rel, "---\napi_version: 1\ntitle: #{title}\n---\n")

  defp titles({:ok, structs}), do: Enum.map(structs, & &1.title)

  describe "has_many/3" do
    test "declares relations, by name" do
      assert %{
               notes: %{cardinality: :many, layout: :dir, schema: Note, path: "notes"},
               log: %{cardinality: :many, layout: :dir, schema: Entry, path: "journal"}
             } = Schema.relations(Trip)

      assert %{note: %{cardinality: :one, layout: :dir, schema: Note, path: nil}} =
               Schema.relations(Reply)

      assert %{relations: %{notes: %{schema: Note, path: "notes", layout: :dir}}} =
               Schema.context(Trip)
    end

    test "defines a virtual field, not loaded" do
      refute :notes in Trip.__schema__(:fields)
      assert %Trip{notes: %Ecto.Association.NotLoaded{__cardinality__: :many}} = %Trip{}
    end

    test "a relation defined twice raises" do
      assert_raise ArgumentError, ~r/relation :a defined twice/, fn ->
        Code.compile_string("""
        defmodule GitStore.DirLayoutTest.Twice do
          use GitStore.Schema

          schema "twice" do
            has_many(:a, Note, layout: :dir)
            has_many(:a, Reply, layout: :dir, path: "b")
          end
        end
        """)
      end
    end
  end

  describe "declarations" do
    defp compile(body) do
      Code.compile_string("""
      defmodule GitStore.DirLayoutTest.M#{System.unique_integer([:positive])} do
        use GitStore.Schema
        #{body}
      end
      """)
    end

    test "body/1 is a plain field in an embedded schema" do
      [{module, _}] = compile("embedded_schema do\nbody(:text)\nend")
      assert :text in module.__schema__(:fields)
      assert Schema.body_field(module) == nil
    end

    test "body/1 and the directory field are declared once" do
      assert_raise ArgumentError, ~r/:body declared twice/, fn ->
        compile(~s|schema "x" do\nbody(:a)\nbody(:b)\nend|)
      end

      assert_raise ArgumentError, ~r/:dir declared twice/, fn ->
        compile(
          ~s|schema "x" do\nbelongs_to(:a, Foo, layout: :dir)\nbelongs_to(:b, Foo, layout: :dir, field: :d)\nend|
        )
      end
    end

    test "need literal arguments" do
      assert_raise ArgumentError, ~r/needs a literal atom/, fn ->
        compile(~s|schema "x" do\nname = :a\nbody(name)\nend|)
      end

      assert_raise ArgumentError, ~r/needs literal options/, fn ->
        compile(~s|schema "x" do\nopts = [layout: :dir]\nhas_many(:a, Foo, opts)\nend|)
      end

      assert_raise ArgumentError, ~r/takes at most one options list/, fn ->
        compile(~s|schema "x" do\nhas_many(:a, Foo, [layout: :dir], 1)\nend|)
      end
    end

    test "an inline embed's are its own" do
      [{module, _} | _] =
        compile(~s|schema "x" do\nembeds_one :e, E do\nbody(:text)\nend\nend|)

      assert Schema.body_field(module) == nil
    end
  end

  describe "belongs_to/3" do
    test "adds a string field to the primary key, defaulting to the source" do
      assert Schema.dir_field(Note) == :dir
      assert %{dir: :dir, body: :text} = Schema.context(Note)
      assert Note.__schema__(:primary_key) == [:id, :dir]
      assert Note.__schema__(:type, :dir) == :string
      assert %Note{}.dir == "notes"
    end

    test "takes the field's name" do
      assert Schema.dir_field(Reply) == :folder
      assert %Reply{}.folder == "replies"
      assert Schema.dir_field(Trip) == nil
    end

    test "works with the default primary key" do
      assert Entry.__schema__(:primary_key) == [:path, :dir]
    end
  end

  describe "path/4" do
    test "the directory replaces the source, and is not in the file name" do
      meta = %{schema: Note, source: "notes"}

      assert Schema.path(%{path: "/r"}, meta, [id: "a", dir: "x/notes"], "md") ==
               "/r/x/notes/a.md"
    end

    test "a nil or missing directory falls back to the source" do
      meta = %{schema: Note, source: "notes"}

      assert Schema.path(%{path: "/r"}, meta, [id: "a", dir: nil], "md") == "/r/notes/a.md"
      assert Schema.path(%{path: "/r"}, meta, [id: "a"], "md") == "/r/notes/a.md"
    end

    test "the root is an empty directory" do
      meta = %{schema: Note, source: "notes"}
      assert Schema.path(%{path: "/r"}, meta, [id: "a", dir: ""], "md") == "/r/a.md"
    end
  end

  test "dump/1 leaves the directory out of the document" do
    {:ok, matter, _body} =
      %Note{id: "a", dir: "x/notes", title: "A"} |> Schema.dump() |> FrontMatter.decode()

    assert %{"id" => "a", "title" => "A"} = matter
    refute Map.has_key?(matter, "dir")
  end

  describe "the adapter" do
    test "writes in the directory, without storing it", %{dir: dir} do
      Repo.insert!(%Note{id: "a", dir: "x/notes", title: "A"})

      {:ok, matter, _} = dir |> Path.join("x/notes/a.md") |> File.read!() |> FrontMatter.decode()
      refute Map.has_key?(matter, "dir")
    end

    test "defaults to the source", %{dir: dir} do
      Repo.insert!(%Note{id: "a", title: "A"})
      assert File.exists?(Path.join(dir, "notes/a.md"))
    end

    test "updates and deletes in the directory", %{dir: dir} do
      note = Repo.insert!(%Note{id: "a", dir: "x/notes", title: "A"})

      note = note |> change(title: "B") |> Repo.update!()
      assert {:ok, %Note{title: "B", dir: "x/notes"}} = GitStore.read(Repo, Note, "x/notes/a.md")

      Repo.delete!(note)
      refute File.exists?(Path.join(dir, "x/notes/a.md"))
    end

    test "changing the directory moves the document", %{dir: dir} do
      note = Repo.insert!(%Note{id: "a", dir: "x/notes", title: "A"})
      note |> change(dir: "y/notes") |> Repo.update!()

      refute File.exists?(Path.join(dir, "x/notes/a.md"))
      assert {:ok, %Note{title: "A", dir: "y/notes"}} = GitStore.read(Repo, Note, "y/notes/a.md")
    end

    test "a directory leaving the repository is refused" do
      assert_raise ArgumentError, ~r/unsafe path/, fn ->
        Repo.insert(%Note{id: "a", dir: "../notes"})
      end
    end
  end

  describe "GitStore.read/3" do
    test "sets the directory from the document's location", %{dir: dir} do
      note(dir, "x/notes/a.md", "A")
      note(dir, "b.md", "B")

      assert {:ok, %Note{id: nil, dir: "x/notes", title: "A"}} =
               GitStore.read(Repo, Note, "x/notes/a.md")

      assert {:ok, %Note{dir: ""}} = GitStore.read(Repo, Note, "b.md")
    end

    test "does not read relations", %{dir: dir} do
      write(dir, "meta.md", "---\napi_version: 1\ntitle: Trip\n---\n")
      note(dir, "notes/a.md", "A")

      assert {:ok, %Trip{title: "Trip"} = trip} = GitStore.read(Repo, Trip, "meta.md")
      assert %Ecto.Association.NotLoaded{} = trip.notes
    end
  end

  describe "GitStore.write/2" do
    test "writes in the directory", %{dir: dir} do
      assert {:ok, "x/notes/a.md"} = GitStore.write(Repo, %Note{id: "a", dir: "x/notes"})
      assert {:ok, "notes/b.md"} = GitStore.write(Repo, %Note{id: "b", dir: nil})
      assert File.exists?(Path.join(dir, "notes/b.md"))
    end
  end

  describe "GitStore.load/4" do
    setup %{dir: dir} do
      for {id, title} <- [{"1", "One"}, {"3", "Three"}, {"2", "Two"}],
          do: note(dir, "notes/#{id}.md", title)

      :ok
    end

    test "reads a schema's relation, at the root, sorted by file name" do
      assert {:ok, [%Note{id: nil, dir: "notes", title: "One"}, _, _]} =
               result = GitStore.load(Repo, Trip, :notes)

      assert titles(result) == ["One", "Two", "Three"]
    end

    test "reads a struct's relation, in its document's directory", %{dir: dir} do
      write(dir, "x/notes/replies/r.md", "---\napi_version: 1\ntext: Hi\n---\n")

      assert {:ok, [%Reply{text: "Hi", folder: "x/notes/replies"}]} =
               GitStore.load(Repo, %Note{id: "a", dir: "x/notes"}, :replies)

      assert {:ok, [_, _, _]} = GitStore.load(Repo, %Trip{}, :notes)
    end

    test "uses the relation's path" do
      assert {:ok, []} = GitStore.load(Repo, Trip, :log)
    end

    test "only reads files with the codec's extension", %{dir: dir} do
      write(dir, "notes/readme.txt", "not a note")
      File.mkdir_p!(Path.join(dir, "notes/sub.md"))
      note(dir, "notes/sub/4.md", "Four")

      assert {:ok, [_, _, _]} = GitStore.load(Repo, Trip, :notes)
    end

    test "a missing directory is an empty relation" do
      assert {:ok, []} = GitStore.load(Repo, %Note{id: "a"}, :replies)
    end

    test ":order, :offset and :limit" do
      assert titles(GitStore.load(Repo, Trip, :notes, order: :desc)) == ["Three", "Two", "One"]
      assert titles(GitStore.load(Repo, Trip, :notes, offset: 1)) == ["Two", "Three"]
      assert titles(GitStore.load(Repo, Trip, :notes, limit: 2)) == ["One", "Two"]

      assert titles(GitStore.load(Repo, Trip, :notes, order: :desc, offset: 1, limit: 1)) == [
               "Two"
             ]

      assert titles(GitStore.load(Repo, Trip, :notes, offset: 5)) == []
      assert titles(GitStore.load(Repo, Trip, :notes, limit: 0)) == []
    end

    test "stops at a file that cannot be read, and warns", %{dir: dir} do
      write(dir, "notes/2.md", "---\napi_version: 0\n---\n")

      log =
        capture_log(fn ->
          assert {:error, {"notes/2.md", {:unsupported_api_version, 0}}} =
                   GitStore.load(Repo, Trip, :notes)
        end)

      assert log =~ "cannot load notes/2.md"
    end

    test "with :ignore_errors, skips it, and warns", %{dir: dir} do
      write(dir, "notes/2.md", "no front matter")

      log =
        capture_log(fn ->
          assert titles(GitStore.load(Repo, Trip, :notes, ignore_errors: true)) == [
                   "One",
                   "Three"
                 ]
        end)

      assert log =~ "cannot load notes/2.md"
    end

    test "an unknown relation raises" do
      assert_raise ArgumentError, ~r/has no relation :crew/, fn ->
        GitStore.load(Repo, Trip, :crew)
      end
    end

    test "invalid options raise" do
      for opts <- [
            [order: :up],
            [offset: -1],
            [limit: :all],
            [ignore_errors: :yes],
            [unknown: 1]
          ] do
        assert_raise ArgumentError, fn -> GitStore.load(Repo, Trip, :notes, opts) end
      end
    end
  end
end
