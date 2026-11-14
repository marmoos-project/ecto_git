defmodule GitStore.CollectionTest do
  use ExUnit.Case, async: true

  import Ecto.Changeset, only: [change: 2, unique_constraint: 2, unique_constraint: 3]
  import ExUnit.CaptureLog

  alias GitStore.Container
  alias GitStore.Schema
  alias GitStore.Schema.Collection

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule Trip do
    use GitStore.Schema

    @primary_key :singleton
    document "meta" do
      field(:title, :string)
      collection(:photos, GitStore.CollectionTest.Person)
    end
  end

  defmodule Voyage do
    use GitStore.Schema

    alias GitStore.CollectionTest.{Note, Person}

    repo "voyage" do
      document(:meta, Trip)
      collection(:notes, Note)
      collection(:crew, Person)
    end
  end

  defmodule Note do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "notes" do
      field(:title, :string)
      collection(:replies, GitStore.CollectionTest.Reply)
      collection(:readers, GitStore.CollectionTest.Person)
    end
  end

  defmodule Reply do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "replies" do
      body(:text)
      collection(:likes, GitStore.CollectionTest.Person)
    end
  end

  # In several parents' collections.
  defmodule Person do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "people" do
      field(:name, :string)
    end
  end

  defmodule Boat do
    use GitStore.Schema

    repo "boat" do
      collection(:crew, Person)
    end
  end

  defp compile(code) do
    Code.compile_string("""
    defmodule GitStore.CollectionTest.M#{System.unique_integer([:positive])} do
      use GitStore.Schema
      #{code}
    end
    """)
  end

  defp write(dir, rel, content) do
    path = Path.join(dir, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp note(dir, rel, title), do: write(dir, rel, "---\napi_version: 1\ntitle: #{title}\n---\n")

  defp titles({:ok, structs}), do: Enum.map(structs, & &1.title)

  defp subjects(dir) do
    {log, 0} = System.cmd("git", ["log", "--format=%s"], cd: dir)
    String.split(log, "\n", trim: true)
  end

  defp files(dir, sub) do
    dir
    |> Path.join(sub)
    |> Path.join("**/*.*")
    |> Path.wildcard()
    |> Enum.map(&Path.relative_to(&1, dir))
  end

  describe "collection/2" do
    test "declares collections, by name" do
      assert Schema.collections(Voyage) == %{notes: Note, crew: Person}
      assert Schema.collections(Note) == %{replies: Reply, readers: Person}
      assert Schema.collections(Person) == %{}
      assert Note.__git_schema__(:collections) == %{replies: Reply, readers: Person}
    end

    test "defines a virtual field, not loaded" do
      assert %Ecto.Association.NotLoaded{__field__: :replies, __cardinality__: :many} =
               %Note{}.replies

      assert :replies in Note.__schema__(:virtual_fields)
      refute :replies in Note.__schema__(:fields)
      assert Note.__schema__(:associations) == []
    end

    test "is not in the document" do
      refute Schema.dump(%Note{id: "a", title: "Out"}) =~ "replies"
    end

    test ":dir overrides the directory, relative to the parent's" do
      [{module, _}] =
        compile("""
        @primary_key {:id, :string, autogenerate: false}
        document "x" do
          collection(:a, Foo, dir: "media/./photos")
          collection(:b, Foo)
        end
        """)

      assert module.__git_schema__(:collection_dirs) == %{a: "media/photos", b: "b"}
      assert Schema.collection_dir(struct(module, id: "1"), :a) == "x/1/media/photos"
      assert Collection.dir!(module, :b) == "b"

      [{repo, _}] = compile(~s|repo "r" do\ncollection(:a, Foo, dir: "docs")\nend|)
      assert Schema.collection_dir(repo, :a) == "docs"
    end

    test "an unsafe :dir raises" do
      for dir <- [~s|"../a"|, ~s|"/a"|, ~s|"a/.git"|, ~s|""|, ~s|"."|, ":a"] do
        assert_raise ArgumentError, ~r/:dir is unsafe/, fn ->
          compile(~s|document "x" do\ncollection(:a, Foo, dir: #{dir})\nend|)
        end
      end
    end

    test "two collections cannot share a directory" do
      for code <- [
            ~s|collection(:a, Foo, dir: "b")\ncollection(:b, Bar)|,
            ~s|collection(:a, Foo, dir: "c")\ncollection(:b, Bar, dir: "c")|
          ] do
        assert_raise ArgumentError, ~r/:b and :a share the directory/, fn ->
          compile(~s|document "x" do\n#{code}\nend|)
        end
      end
    end

    test "an unknown option raises" do
      assert_raise ArgumentError, ~r/unknown keys \[:nope\]/, fn ->
        compile(~s|document "x" do\ncollection(:a, Foo, nope: 1)\nend|)
      end
    end

    test "declared twice raises" do
      assert_raise ArgumentError, ~r/:a declared twice/, fn ->
        compile(~s|document "x" do\ncollection(:a, Foo)\ncollection(:a, Bar)\nend|)
      end
    end

    test "needs a directory name" do
      for name <- [~s|"a"|, ~s|:"a/b"|, ~s|:".git"|, ":..", "nil"] do
        assert_raise ArgumentError, ~r/collection\/2 needs a directory name/, fn ->
          compile(~s|document "x" do\ncollection(#{name}, Foo)\nend|)
        end
      end
    end

    test "needs a schema module" do
      for schema <- [~s|"Foo"|, "nil", "1"] do
        assert_raise ArgumentError, ~r/collection\/2 needs a schema module/, fn ->
          compile(~s|document "x" do\ncollection(:a, #{schema})\nend|)
        end
      end
    end

    test "takes computed arguments" do
      [{module, _}] = compile(~s|document "x" do\nname = :a\ncollection(name, Foo)\nend|)
      assert Schema.collections(module) == %{a: Foo}
    end

    test "body/1 declared twice raises, and is a plain field elsewhere" do
      assert_raise ArgumentError, ~r/:body declared twice/, fn ->
        compile(~s|document "x" do\nbody(:a)\nbody(:b)\nend|)
      end

      [{module, _}] = compile(~s|embedded_schema do\nbody(:a)\nend|)
      refute function_exported?(module, :__git_schema__, 1)
      assert :a in module.__schema__(:fields)
    end

    test "outside a document/2 block raises" do
      assert_raise ArgumentError, ~r/must be called in a document\/2 or repo\/2 block/, fn ->
        compile(~s|collection(:a, Foo)|)
      end
    end

    test "an inline embed's are its own" do
      compile(~s|document "x" do\nembeds_one(:e, E) do\nfield(:body, :string)\nend\nend|)
    end
  end

  describe "Collection.fetch!/2" do
    test "the collection's schema, of a repo, a document schema or struct" do
      assert Collection.fetch!(Voyage, :notes) == Note
      assert Collection.fetch!(Note, :replies) == Reply
      assert Collection.fetch!(%Note{id: "a"}, :readers) == Person
    end

    test "raises on an unknown collection" do
      assert_raise ArgumentError, ~r/CollectionTest.Note has no collection :nope/, fn ->
        Collection.fetch!(%Note{}, :nope)
      end
    end
  end

  describe "Container" do
    test "module/1 and prefix/1, of a module or a struct" do
      note = Ecto.put_meta(%Note{id: "a"}, prefix: "b")

      assert Container.module(Voyage) == Voyage
      assert Container.module(note) == Note
      assert Container.prefix(Voyage) == nil
      assert Container.prefix(note) == "b"
    end
  end

  describe "cast_parent/3" do
    test "puts the collection's source and the parent's prefix" do
      note = Ecto.put_meta(%Note{id: "a"}, prefix: "b")
      reply = Schema.cast_parent(%Reply{}, :replies, note)

      assert Ecto.get_meta(reply, :source) == "notes/a/replies"
      assert Ecto.get_meta(reply, :prefix) == "b"

      note = Schema.cast_parent(%Note{}, :notes, Voyage)
      assert Ecto.get_meta(note, :source) == "notes"
      assert Ecto.get_meta(note, :prefix) == nil
    end

    test "raises on a struct of another schema" do
      assert_raise ArgumentError, ~r/Note.replies holds .*Reply, not .*Person/, fn ->
        Schema.cast_parent(%Person{}, :replies, %Note{id: "a"})
      end
    end
  end

  describe "collection_dir/2" do
    test "of a repo, at the root" do
      assert Schema.collection_dir(Voyage, :notes) == "notes"
    end

    test "of a document, named after its file" do
      assert Schema.collection_dir(%Trip{}, :photos) == "meta/photos"
      assert Schema.collection_dir(%Note{id: "a"}, :replies) == "notes/a/replies"

      note = Ecto.put_meta(%Note{id: "2026/a"}, source: "x/notes")
      assert Schema.collection_dir(note, :replies) == "x/notes/2026/a/replies"
    end

    test "is not checked: a primary key may leave the repository" do
      assert Schema.collection_dir(%Note{id: "../.."}, :replies) == "notes/../../replies"
    end

    test "raises on an unknown collection or a missing primary key" do
      assert_raise ArgumentError, ~r/has no collection :nope/, fn ->
        Schema.collection_dir(Voyage, :nope)
      end

      assert_raise ArgumentError, ~r/has no primary key/, fn ->
        Schema.collection_dir(%Note{}, :replies)
      end
    end
  end

  describe "with a repository" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      start_supervised!({Repo, path: dir})
      %{dir: dir}
    end

    test "build/3 puts the document in the collection", %{dir: dir} do
      note = GitStore.build(Voyage, :notes, id: "a", title: "A")
      assert %Note{id: "a", title: "A"} = note
      assert Ecto.get_meta(note, :source) == "notes"

      replies = note |> Repo.insert!() |> GitStore.build(:replies, %{id: "r", text: "Hi"})
      assert Ecto.get_meta(replies, :source) == "notes/a/replies"
      Repo.insert!(replies)

      assert File.read!(Path.join(dir, "notes/a/replies/r.md")) =~ "Hi"
    end

    test "build/3 keeps the parent's prefix, and raises on an unknown collection" do
      note = Ecto.put_meta(%Note{id: "a"}, prefix: "p")
      assert Ecto.get_meta(GitStore.build(note, :replies), :prefix) == "p"
      assert Ecto.get_meta(GitStore.build(Voyage, :crew), :prefix) == nil

      assert_raise ArgumentError, ~r/has no collection :nope/, fn ->
        GitStore.build(note, :nope)
      end
    end

    test "a schema's members are in several collections", %{dir: dir} do
      Repo.insert!(GitStore.build(Voyage, :crew, id: "pat", name: "Pat"))
      Repo.insert!(GitStore.build(Boat, :crew, id: "pat", name: "Pat"), prefix: "b")
      Repo.insert!(GitStore.build(%Note{id: "a"}, :readers, id: "pat", name: "Pat"))

      assert File.exists?(Path.join(dir, "crew/pat.md"))
      assert File.exists?(Path.join(dir, "b/crew/pat.md"))
      assert File.exists?(Path.join(dir, "notes/a/readers/pat.md"))
    end

    test "a singleton's collections are named after its file", %{dir: dir} do
      trip = Repo.insert!(GitStore.build(Voyage, :meta, title: "Out"))
      Repo.insert!(GitStore.build(trip, :photos, id: "p", name: "Cape"))

      assert File.exists?(Path.join(dir, "meta.md"))
      assert File.exists?(Path.join(dir, "meta/photos/p.md"))
    end

    test "update and delete stay in the collection", %{dir: dir} do
      note = Repo.insert!(GitStore.build(Voyage, :notes, id: "a", title: "A"))
      Repo.update!(change(note, title: "B"))
      assert GitStore.read(Repo, Note, "notes/a.md") |> elem(1) |> Map.get(:title) == "B"

      Repo.delete!(note)
      refute File.exists?(Path.join(dir, "notes/a.md"))
    end

    test "a unique constraint is named after the schema's source" do
      note = GitStore.build(Voyage, :notes, id: "a")
      Repo.insert!(note)

      assert {:error, changeset} =
               note |> change(title: "again") |> unique_constraint(:id) |> Repo.insert()

      assert changeset.errors[:id]
    end

    test "read/4 sets the source from the document's location", %{dir: dir} do
      write(dir, "notes/a/replies/r.md", "---\napi_version: 1\nid: r\n---\nHi\n")
      write(dir, "elsewhere/x.md", "---\napi_version: 1\nid: y\n---\n")
      write(dir, "notes/2026/b.md", "---\napi_version: 1\nid: 2026/b\n---\n")

      assert {:ok, reply} = GitStore.read(Repo, Reply, "notes/a/replies/r.md")
      assert Ecto.get_meta(reply, :source) == "notes/a/replies"
      write(dir, "meta.md", "---\napi_version: 1\n---\n")
      {:ok, trip} = GitStore.read(Repo, Trip, "meta.md")
      assert Ecto.get_meta(trip, :source) == "meta"
      {:ok, note} = GitStore.read(Repo, Note, "notes/2026/b.md")
      assert Ecto.get_meta(note, :source) == "notes"
      # Its primary key does not give its file name.
      {:ok, other} = GitStore.read(Repo, Reply, "elsewhere/x.md")
      assert Ecto.get_meta(other, :source) == "replies"
    end

    test "write/2 writes at the struct's source", %{dir: dir} do
      reply = %Note{id: "a"} |> GitStore.build(:replies, id: "r", text: "Hi")
      assert {:ok, "notes/a/replies/r.md"} = GitStore.write(Repo, reply)
      assert File.exists?(Path.join(dir, "notes/a/replies/r.md"))
    end

    test "changing the primary key moves the collections, in one commit", %{dir: dir} do
      note = Repo.insert!(GitStore.build(Voyage, :notes, id: "a", title: "A"))
      Repo.insert!(GitStore.build(note, :replies, id: "r1", text: "One"))
      Repo.insert!(GitStore.build(note, :replies, id: "r2", text: "Two"))

      Repo.update!(change(note, id: "b"), message: "rename")

      assert files(dir, "notes") == [
               "notes/b.md",
               "notes/b/replies/r1.md",
               "notes/b/replies/r2.md"
             ]

      assert hd(subjects(dir)) == "rename"
      {:ok, moved} = GitStore.read(Repo, Note, "notes/b.md")
      assert {:ok, [_, _]} = GitStore.load(Repo, moved, :replies)
    end

    test "a moved collection's target holding files is a conflict", %{dir: dir} do
      note = Repo.insert!(GitStore.build(Voyage, :notes, id: "a"))
      Repo.insert!(GitStore.build(note, :replies, id: "r", text: "One"))
      write(dir, "notes/b/replies/x.md", "taken")

      assert {:error, changeset} =
               note
               |> change(id: "b")
               |> unique_constraint(:id, name: "notes_replies_index")
               |> Repo.update()

      assert changeset.errors[:id]
      assert File.exists?(Path.join(dir, "notes/a.md"))
      assert File.exists?(Path.join(dir, "notes/a/replies/r.md"))
    end

    test "a rollback puts the collections back", %{dir: dir} do
      note = Repo.insert!(GitStore.build(Voyage, :notes, id: "a"))
      Repo.insert!(GitStore.build(note, :replies, id: "r", text: "One"))

      {:error, :undo} =
        Repo.transaction(fn ->
          Repo.update!(change(note, id: "b"))
          Repo.rollback(:undo)
        end)

      assert files(dir, "notes") == ["notes/a.md", "notes/a/replies/r.md"]
    end

    test "delete does not cascade", %{dir: dir} do
      note = Repo.insert!(GitStore.build(Voyage, :notes, id: "a"))
      Repo.insert!(GitStore.build(note, :replies, id: "r", text: "One"))
      Repo.delete!(note)

      assert files(dir, "notes") == ["notes/a/replies/r.md"]
    end
  end

  describe "GitStore.load/4" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      start_supervised!({Repo, path: dir})

      for {id, title} <- [{"1", "One"}, {"3", "Three"}, {"2", "Two"}],
          do: note(dir, "notes/#{id}.md", title)

      %{dir: dir}
    end

    test "reads a repo's collection, sorted by file name" do
      assert {:ok, [%Note{title: "One"} = one, _, _]} =
               result = GitStore.load(Repo, Voyage, :notes)

      assert titles(result) == ["One", "Two", "Three"]
      assert Ecto.get_meta(one, :source) == "notes"
    end

    test "reads a struct's collection, in its directory", %{dir: dir} do
      write(dir, "notes/a/replies/r.md", "---\napi_version: 1\n---\nHi\n")

      assert {:ok, [%Reply{text: "Hi\n"} = reply]} = GitStore.load(Repo, %Note{id: "a"}, :replies)
      assert Ecto.get_meta(reply, :source) == "notes/a/replies"
    end

    test "only reads files with the codec's extension", %{dir: dir} do
      write(dir, "notes/readme.txt", "not a note")
      File.mkdir_p!(Path.join(dir, "notes/sub.md"))
      note(dir, "notes/sub/4.md", "Four")

      assert {:ok, [_, _, _]} = GitStore.load(Repo, Voyage, :notes)
    end

    test "a missing directory is an empty collection" do
      assert {:ok, []} = GitStore.load(Repo, Voyage, :crew)
      assert {:ok, []} = GitStore.load(Repo, %Note{id: "a"}, :replies)
    end

    test ":order, :offset and :limit" do
      assert titles(GitStore.load(Repo, Voyage, :notes, order: :desc)) == ["Three", "Two", "One"]
      assert titles(GitStore.load(Repo, Voyage, :notes, offset: 1)) == ["Two", "Three"]
      assert titles(GitStore.load(Repo, Voyage, :notes, limit: 2)) == ["One", "Two"]

      assert titles(GitStore.load(Repo, Voyage, :notes, order: :desc, offset: 1, limit: 1)) ==
               ["Two"]

      assert titles(GitStore.load(Repo, Voyage, :notes, offset: 5)) == []
      assert titles(GitStore.load(Repo, Voyage, :notes, limit: 0)) == []
    end

    test "stops at a file that cannot be read, and warns", %{dir: dir} do
      write(dir, "notes/2.md", "---\napi_version: 0\n---\n")

      log =
        capture_log(fn ->
          assert {:error, {"notes/2.md", {:unsupported_api_version, 0}}} =
                   GitStore.load(Repo, Voyage, :notes)
        end)

      assert log =~ "cannot load notes/2.md"
    end

    test "with :ignore_errors, skips it, and warns", %{dir: dir} do
      write(dir, "notes/2.md", "no front matter")

      log =
        capture_log(fn ->
          assert titles(GitStore.load(Repo, Voyage, :notes, ignore_errors: true)) ==
                   ["One", "Three"]
        end)

      assert log =~ "cannot load notes/2.md"
    end

    test "an unknown collection, or a document schema, raises" do
      assert_raise ArgumentError, ~r/has no collection :nope/, fn ->
        GitStore.load(Repo, Voyage, :nope)
      end

      assert_raise ArgumentError, ~r/is not a repo: its collections need a struct/, fn ->
        GitStore.load(Repo, Note, :replies)
      end
    end

    test "invalid options raise" do
      for opts <- [[order: :up], [offset: -1], [limit: :all], [ignore_errors: :yes], [unknown: 1]] do
        assert_raise ArgumentError, fn -> GitStore.load(Repo, Voyage, :notes, opts) end
      end
    end
  end

  describe "GitStore.preload/4" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      start_supervised!({Repo, path: dir})
      note = Repo.insert!(GitStore.build(Voyage, :notes, id: "a", title: "A"))
      reply = Repo.insert!(GitStore.build(note, :replies, id: "r", text: "Hi"))
      Repo.insert!(GitStore.build(reply, :likes, id: "sam", name: "Sam"))
      Repo.insert!(GitStore.build(note, :readers, id: "pat", name: "Pat"))
      %{note: note}
    end

    test "puts collections in their virtual fields, nested", %{note: note} do
      assert {:ok, %Note{} = note} = GitStore.preload(Repo, note, [:readers, replies: :likes])

      assert [%Person{name: "Pat"}] = note.readers
      assert [%Reply{text: "Hi", likes: [%Person{name: "Sam"}]}] = note.replies
    end

    test "a list, nil, and a single collection", %{note: note} do
      assert {:ok, [%Note{readers: [_]}, %Note{readers: [_]}]} =
               GitStore.preload(Repo, [note, note], :readers)

      assert {:ok, nil} = GitStore.preload(Repo, nil, :readers)
      assert {:ok, []} = GitStore.preload(Repo, [], :readers)
    end

    test "passes options to every load", %{note: note} do
      Repo.insert!(GitStore.build(note, :readers, id: "sam", name: "Sam"))

      assert {:ok, %Note{readers: [%Person{name: "Sam"}]}} =
               GitStore.preload(Repo, note, :readers, order: :desc, limit: 1)
    end

    test "errors name the collections", %{note: note, tmp_dir: dir} do
      File.write!(Path.join(dir, "notes/a/replies/r/likes/bad.md"), "no front matter")

      capture_log(fn ->
        assert {:error,
                {:replies, {:likes, {"notes/a/replies/r/likes/bad.md", :invalid_front_matter}}}} =
                 GitStore.preload(Repo, note, replies: :likes)
      end)
    end

    test "invalid preloads and :prefix raise", %{note: note} do
      assert_raise ArgumentError, ~r/no :prefix/, fn ->
        GitStore.preload(Repo, note, :readers, prefix: "t")
      end

      assert_raise ArgumentError, ~r/invalid preload/, fn ->
        GitStore.preload(Repo, note, "readers")
      end

      assert_raise ArgumentError, ~r/has no collection :nope/, fn ->
        GitStore.preload(Repo, note, :nope)
      end
    end
  end
end
