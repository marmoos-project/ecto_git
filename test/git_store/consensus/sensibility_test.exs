defmodule GitStore.Consensus.SensibilityTest do
  use ExUnit.Case, async: true

  alias GitStore.Consensus.Sensibility
  alias GitStore.Schema

  defmodule Comment do
    use GitStore.Schema

    @primary_key {:id, :binary_id, autogenerate: true}
    document "comments" do
      body(:text)
    end
  end

  defmodule Meta do
    use GitStore.Schema

    @primary_key :singleton
    document "meta" do
      field(:name, :string)
      collection(:comments, Comment)
      collection(:photos, GitStore.Media)
    end
  end

  defmodule Settings do
    use GitStore.Schema, codec: GitStore.Codec.Yaml

    @primary_key :singleton
    document "settings" do
      field(:on, :boolean)
    end
  end

  defmodule Entry do
    use GitStore.Schema

    @primary_key {:id, :binary_id, autogenerate: true}
    document "logbook" do
      body(:message)
      collection(:comments, Comment, collision: :branch, rekey: false)
      collection(:photos, GitStore.Media, dir: "media/photos")
      collection(:scans, GitStore.Media, collision: :free)
    end
  end

  # Its id is the caller's: a section id, which may hold directories.
  defmodule Section do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "sections" do
      field(:title, :string)
      collection(:comments, Comment)
    end
  end

  defmodule Note do
    use GitStore.Schema

    @primary_key {:at, GitStore.Timestamp, autogenerate: true, truncate: :second}
    document "notes" do
      body(:text)
    end
  end

  # Ecto's own default key, which the adapter generates.
  defmodule Unset do
    use GitStore.Schema

    document "unset" do
      field(:x, :string)
    end
  end

  # A Timestamp key the caller gives.
  defmodule Given do
    use GitStore.Schema

    @primary_key {:at, GitStore.Timestamp, truncate: :second}
    document "given" do
      field(:x, :string)
    end
  end

  # Ids referred to elsewhere: never rekeyed, and to be merged by hand.
  defmodule Persona do
    use GitStore.Schema, collision: :branch, rekey: false

    @primary_key {:id, :binary_id, autogenerate: true}
    document "personas" do
      field(:name, :string)
    end
  end

  defmodule Ship do
    use GitStore.Schema

    repo "ship" do
      document(:meta, Meta)
      document(:settings, Settings, collision: :branch)
      collection(:logbook, Entry)
      collection(:sections, Section)
      collection(:free_sections, Section, collision: :free, rekey: true)
      collection(:notes, Note)
      collection(:personas, Persona)
      collection(:docs, GitStore.Media)
      collection(:charts, GitStore.Media, collision: :forbid)
    end
  end

  defmodule Strict do
    use GitStore.Schema

    repo "strict", collision: :forbid do
      collection(:logbook, Entry)
    end
  end

  describe "GitStore.Schema.collision/1 and rekey?/1" do
    test "inferred defaults" do
      assert Schema.collision(Meta) == :forbid
      assert Schema.collision(Entry) == :free
      assert Schema.collision(Note) == :free
      assert Schema.collision(Unset) == :free
      assert Schema.collision(Section) == :branch
      assert Schema.collision(Given) == :branch

      assert Schema.rekey?(Entry)
      assert Schema.rekey?(Note)
      assert Schema.rekey?(Unset)
      refute Schema.rekey?(Section)
      refute Schema.rekey?(Given)
      refute Schema.rekey?(Meta)
    end

    test "the schema's declaration, published by __git_schema__/1" do
      assert Schema.collision(Persona) == :branch
      refute Schema.rekey?(Persona)
      assert Persona.__git_schema__(:collision) == :branch
      assert Persona.__git_schema__(:rekey) == false
      assert Entry.__git_schema__(:collision) == nil
      assert Entry.__git_schema__(:rekey) == nil
    end

    test "a repo's, for what no schema describes" do
      assert Schema.collision(Ship) == :branch
      assert Schema.collision(Strict) == :forbid
      assert Ship.__git_schema__(:places).settings == %{collision: :branch}
    end
  end

  describe "of_path/2" do
    test "singleton documents: the schema's, or the place's" do
      assert Sensibility.of_path(Ship, "meta.md") == :forbid
      assert Sensibility.of_path(Ship, "settings.yaml") == :branch
    end

    test "documents of a collection: the schema's, or the place's for that place only" do
      assert Sensibility.of_path(Ship, "logbook/0b5c.md") == :free
      assert Sensibility.of_path(Ship, "notes/20261111T103000Z.md") == :free
      assert Sensibility.of_path(Ship, "personas/1.md") == :branch
      assert Sensibility.of_path(Ship, "sections/s1.md") == :branch
      assert Sensibility.of_path(Ship, "free_sections/s1.md") == :free
      # A key holding directories.
      assert Sensibility.of_path(Ship, "sections/2026/03.md") == :branch
    end

    test "nested collections, under a document of a collection or a singleton" do
      assert Sensibility.of_path(Ship, "meta/comments/c.md") == :free
      assert Sensibility.of_path(Ship, "sections/s1/comments/c.md") == :free
      assert Sensibility.of_path(Ship, "sections/2026/03/comments/c.md") == :free
      # Entry overrides its comments.
      assert Sensibility.of_path(Ship, "logbook/1/comments/c.md") == :branch
    end

    test "medias: :branch at the root, the document's in a document, else the place's" do
      assert Sensibility.of_path(Ship, "docs/manual.pdf") == :branch
      assert Sensibility.of_path(Ship, "docs/a/b.pdf") == :branch
      assert Sensibility.of_path(Ship, "charts/c.png") == :forbid
      assert Sensibility.of_path(Ship, "meta/photos/p.jpg") == :forbid
      assert Sensibility.of_path(Ship, "logbook/1/media/photos/p.jpg") == :free
      assert Sensibility.of_path(Ship, "logbook/1/scans/s.png") == :free
      assert Sensibility.of_path(Strict, "logbook/1/media/photos/p.jpg") == :free
    end

    test "a path no schema describes: the repo's" do
      for rel <- ["README", "other/x.md", "logbook/1/stray.txt", "logbook/1", "meta.yaml"] do
        assert Sensibility.of_path(Ship, rel) == :branch, rel
        assert Sensibility.of_path(Strict, rel) == :forbid, rel
      end
    end

    test "an unsafe path or a non-repo raises" do
      assert_raise ArgumentError, fn -> Sensibility.of_path(Ship, "../x.md") end
      assert_raise ArgumentError, fn -> Sensibility.of_path(Ship, ".git/config") end
      assert_raise ArgumentError, fn -> Sensibility.of_path(Entry, "x.md") end
    end
  end

  describe "of_paths/2" do
    test "the highest" do
      assert Sensibility.of_paths(Ship, ["logbook/1.md", "meta.md"]) == :forbid
      assert Sensibility.of_paths(Ship, ["logbook/1.md", "logbook/1/scans/a.png"]) == :free
      assert Sensibility.of_paths(Ship, ["logbook/1.md", "docs/a.pdf"]) == :branch
      assert Sensibility.of_paths(Ship, []) == :free
    end

    test "order" do
      assert Sensibility.compare(:free, :branch) == :lt
      assert Sensibility.compare(:forbid, :branch) == :gt
      assert Sensibility.compare(:branch, :branch) == :eq
      assert Sensibility.max(:forbid, :free) == :forbid
    end
  end

  describe "rekey?/2" do
    test "a collection's documents: the place's, else the schema's" do
      assert Sensibility.rekey?(Ship, "logbook/1.md")
      assert Sensibility.rekey?(Ship, "free_sections/s1.md")
      refute Sensibility.rekey?(Ship, "sections/s1.md")
      refute Sensibility.rekey?(Ship, "personas/1.md")
      refute Sensibility.rekey?(Ship, "logbook/1/comments/c.md")
      assert Sensibility.rekey?(Ship, "meta/comments/c.md")
    end

    test "anything else is not rekeyed" do
      for rel <- ["meta.md", "docs/a.pdf", "logbook/1/scans/s.png", "README"] do
        refute Sensibility.rekey?(Ship, rel), rel
      end
    end
  end

  describe "declarations are checked at compile time" do
    defp compile(source), do: Code.compile_string(source)

    test "invalid values and options" do
      for {source, message} <- [
            {"use GitStore.Schema, collision: :maybe", ~r/:collision: invalid value :maybe/},
            {"use GitStore.Schema, rekey: :yes", ~r/:rekey: invalid value :yes/},
            {"use GitStore.Schema, colision: :free", ~r/unknown option :colision/},
            {"""
             use GitStore.Schema
             repo "r", rekey: true do end
             """, ~r/repo\/3: unknown option :rekey/},
            {"""
             use GitStore.Schema
             repo "r" do
               document(:meta, GitStore.Consensus.SensibilityTest.Meta, rekey: false)
             end
             """, ~r/document\/3: unknown option :rekey/},
            {"""
             use GitStore.Schema
             repo "r" do
               collection(:docs, GitStore.Media, rekey: false)
             end
             """, ~r/collection\/3 :docs: unknown option :rekey/},
            {"""
             use GitStore.Schema
             repo "r" do
               collection(:logbook, GitStore.Consensus.SensibilityTest.Entry, collision: 1)
             end
             """, ~r/:collision: invalid value 1/}
          ] do
        name = "M#{System.unique_integer([:positive])}"

        assert_raise ArgumentError, message, fn ->
          compile("defmodule GitStore.Consensus.SensibilityTest.#{name} do\n#{source}\nend")
        end
      end
    end
  end
end
