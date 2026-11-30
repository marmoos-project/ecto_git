defmodule GitStore.SchemaTest do
  use ExUnit.Case, async: true

  alias GitStore.Codec.FrontMatter
  alias GitStore.Codec.Markdown
  alias GitStore.Schema
  alias GitStore.Test.{LogEntry, Trip}

  defmodule Typed do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "typed" do
      field(:amount, :decimal)
      field(:data, :binary)
      field(:at, :utc_datetime)
      field(:named, :string, source: :name)
      embeds_one(:item, Typed.Item)
    end
  end

  defmodule Typed.Item do
    use Ecto.Schema

    embedded_schema do
      field(:amount, :decimal)
    end
  end

  defmodule Book do
    use GitStore.Schema

    @primary_key :singleton
    document "book" do
      body(:description)
      embeds_many(:logbook, LogEntry)
    end
  end

  defmodule Plain do
    use GitStore.Schema, codec: GitStore.Codec.Yaml

    @primary_key {:id, :string, autogenerate: false}
    document "plain" do
      field(:kind, Ecto.Enum, values: [:check, :step])
      field(:tags, {:array, :string})
      field(:on, :date)
      field(:at, :naive_datetime)
      field(:at_utc, :utc_datetime_usec)
      field(:count, :integer)
      field(:ratio, :float)
      field(:flag, :boolean)
      field(:extra, :map)
      embeds_many(:items, Plain.Item)
    end
  end

  defmodule Plain.Item do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field(:id, :string)
      field(:text, :string)
      field(:done, :boolean)
    end
  end

  defmodule Bare do
    use GitStore.Schema

    document "bare" do
    end
  end

  defmodule Dated do
    use GitStore.Schema

    @primary_key {:at, :utc_datetime, autogenerate: false}
    document "dated" do
      field(:title, :string)
    end
  end

  defmodule Custom do
    use GitStore.Schema, codec: GitStore.SchemaTest

    document "custom" do
      body(:text)
    end
  end

  describe "__git_schema__/1" do
    test "defaults to a markdown document, at the current api version" do
      assert Schema.type(LogEntry) == :document
      assert LogEntry.__git_schema__(:codec) == Markdown
      assert LogEntry.__git_schema__(:version) == 1
      assert Schema.Document.api_version(LogEntry) == 1
    end

    test "takes the options of use" do
      assert Custom.__git_schema__(:codec) == __MODULE__
    end

    test "an Ecto schema has none" do
      refute function_exported?(Typed.Item, :__git_schema__, 1)
    end
  end

  describe "the primary key" do
    test "defaults to Ecto's" do
      assert Bare.__schema__(:primary_key) == [:id]
      assert Bare.__schema__(:autogenerate_id) == {:id, :id, :id}
    end

    test "a DateTime key is a file name in the ISO 8601 basic format" do
      assert Schema.path(
               %{path: "/r"},
               %{schema: Dated, source: "dated"},
               [at: ~U[2026-11-11 10:30:00Z]],
               "md"
             ) ==
               "/r/dated/20261111T103000Z.md"
    end

    test ":singleton is a hidden key, for a document at the root" do
      assert Schema.singleton?(Trip)
      refute Schema.singleton?(LogEntry)
      assert Trip.__schema__(:primary_key) == [:__singleton__]
      assert Trip.__schema__(:source) == "meta"

      assert Schema.path(%{path: "/r"}, %{schema: Trip, source: "meta"}, [], "md") ==
               "/r/meta.md"
    end

    test "a singleton's key is not in the document" do
      refute Schema.dump(%Trip{name: "Out"}) =~ "singleton"

      assert {:ok, %Trip{name: "Out", __singleton__: true}} =
               Schema.load(Trip, Schema.dump(%Trip{name: "Out"}))
    end

    test "any other is left to Ecto" do
      assert Typed.__schema__(:primary_key) == [:id]
      assert Typed.__schema__(:type, :id) == :string
    end
  end

  test "body/1 declares the body field" do
    assert Schema.body_field(LogEntry) == :message
    assert Schema.body_field(Custom) == :text
    assert Schema.body_field(Typed) == nil
  end

  describe "codec/1" do
    test "is the schema's, Markdown by default" do
      assert Schema.codec(Custom) == __MODULE__
      assert Schema.codec(LogEntry) == Markdown
    end
  end

  describe "document!/1 and repo!/1" do
    test "give back a module of their type" do
      assert Schema.document!(LogEntry) == LogEntry
      assert Schema.repo!(GitStore.Test.Voyage) == GitStore.Test.Voyage
    end

    test "raise on anything else" do
      for module <- [Typed.Item, nil, NoSuchModule, GitStore.Test.Voyage] do
        assert_raise ArgumentError, ~r/is not a document/, fn -> Schema.document!(module) end
      end

      for module <- [Typed.Item, nil, NoSuchModule, LogEntry] do
        assert_raise ArgumentError, ~r/is not a repo/, fn -> Schema.repo!(module) end
      end
    end
  end

  describe "validate_safe_path/1" do
    test "a relative path inside the repository, normalized" do
      for {path, rel} <- [
            {"a.md", "a.md"},
            {"notes/2026/a.md", "notes/2026/a.md"},
            {"./notes//a.md", "notes/a.md"},
            {".gitignore", ".gitignore"}
          ],
          do: assert(Schema.validate_safe_path(path) == {:ok, rel}, path)
    end

    test "refuses leaving the repository, or entering .git" do
      for path <- [
            "../meta.md",
            "a/../../x",
            "a/../b",
            "/etc/passwd",
            ".git/config",
            "a/.GIT/x",
            "",
            ".",
            nil
          ],
          do: assert(Schema.validate_safe_path(path) == {:error, :unsafe_path}, inspect(path))
    end
  end

  describe "the body field" do
    test "is written as the document body" do
      document = Schema.dump(%LogEntry{message: "Rounding the cape"})

      assert {:ok, matter, "Rounding the cape"} = FrontMatter.decode(document)
      refute Map.has_key?(matter, "message")
    end

    test "is read back by load/2" do
      document = Schema.dump(%LogEntry{message: "Rounding the cape"})

      assert {:ok, %LogEntry{message: "Rounding the cape"}} =
               Schema.load(LogEntry, document)
    end

    test "stays in the front matter of an embed" do
      book = %Book{description: "To the cape", logbook: [%LogEntry{message: "Rounding it"}]}
      document = Schema.dump(book)

      assert {:ok, %{"logbook" => [%{"message" => "Rounding it"}]}, "To the cape"} =
               FrontMatter.decode(document)

      assert {:ok,
              %Book{description: "To the cape", logbook: [%LogEntry{message: "Rounding it"}]}} =
               Schema.load(Book, document)
    end
  end

  describe "api_version" do
    test "is written by dump/1" do
      assert {:ok, %{"api_version" => 1}, _} =
               %LogEntry{id: "1"} |> Schema.dump() |> FrontMatter.decode()
    end

    test "must match the schema's" do
      assert {:error, {:unsupported_api_version, 2}} =
               Schema.load(LogEntry, "---\napi_version: 2\n---\n")

      assert {:error, {:unsupported_api_version, nil}} = Schema.load(LogEntry, "---\n---\n")
    end
  end

  test "load/2 gives the codec's error, and invalid data" do
    assert {:error, :invalid_front_matter} = Schema.load(LogEntry, "Body")

    assert {:error, {:invalid_data, _}} =
             Schema.load(LogEntry, "---\napi_version: 1\ninserted_at: yesterday\n---\n")
  end

  test "a document round trips through dump/1 and load/2" do
    entry = %LogEntry{
      id: "1",
      message: "Rounding the cape",
      inserted_at: ~U[2026-11-06 10:00:00.000000Z]
    }

    assert {:ok, loaded} =
             entry |> Schema.dump() |> then(&Schema.load(LogEntry, &1))

    assert Map.drop(loaded, [:__meta__]) == Map.drop(entry, [:__meta__])
  end

  describe "to_document/1" do
    # What the codec reads back of dump/1, the body left out.
    defp read_back(struct) do
      {:ok, document, _body} = Schema.codec(struct.__struct__).decode(Schema.dump(struct))
      document
    end

    test "is what decode/1 reads back of dump/1, for a plain YAML document" do
      plain = %Plain{
        id: "1",
        kind: :step,
        tags: [
          "1.",
          ".5",
          "1.e3",
          "it's 1.",
          "Touche",
          "",
          "two\nlines",
          "a: b",
          "# not a comment"
        ],
        on: ~D[2026-11-30],
        at: ~N[2026-11-30 10:00:00],
        at_utc: ~U[2026-11-30 10:00:00.123456Z],
        count: 3,
        ratio: 1.5,
        flag: false,
        extra: %{level: :high, missing: nil, list: [nil, true, "12."]},
        items: [%Plain.Item{id: "a", text: "Binômes"}, %Plain.Item{id: "b", done: true}]
      }

      assert Schema.to_document(plain) == read_back(plain)

      assert %{"kind" => "step", "items" => [%{"id" => "a", "text" => "Binômes"} | _]} =
               Schema.to_document(plain)
    end

    test "leaves out the body, as decode/1 gives it apart" do
      entry = %LogEntry{
        id: "1",
        message: "Rounding the cape",
        inserted_at: ~U[2026-11-06 10:00:00.000000Z]
      }

      book = %Book{description: "To the cape", logbook: [entry]}

      for struct <- [entry, book, %Typed{id: "1", amount: Decimal.new("1.50"), named: "Jo"}] do
        assert Schema.to_document(struct) == read_back(struct)
      end

      refute Map.has_key?(Schema.to_document(entry), "message")
    end

    test "refuses what the dumpers refuse" do
      assert_raise ArgumentError, ~r/cannot dump/, fn ->
        Schema.to_document(%Typed{id: "1", data: <<0, 255>>})
      end
    end
  end

  describe "dump/1 uses the adapter's dumpers" do
    test "and writes what Repo.insert/2 writes" do
      typed = %Typed{
        id: "1",
        amount: Decimal.new("1.50"),
        at: ~U[2026-11-07 10:00:00Z],
        named: "Jo",
        item: %Typed.Item{id: "i", amount: Decimal.new("2.5")}
      }

      assert {:ok, document, nil} = typed |> Schema.dump() |> FrontMatter.decode()

      assert %{
               "amount" => "1.50",
               "at" => "2026-11-07T10:00:00Z",
               "name" => "Jo",
               "item" => %{"id" => "i", "amount" => "2.5"}
             } = document

      refute Map.has_key?(document, "named")

      assert {:ok, loaded} = typed |> Schema.dump() |> then(&Schema.load(Typed, &1))
      assert Map.drop(loaded, [:__meta__]) == Map.drop(typed, [:__meta__])
    end

    test "and refuses what they refuse" do
      assert_raise ArgumentError, ~r/cannot dump .* as :binary in .*Typed.data/, fn ->
        Schema.dump(%Typed{id: "1", data: <<0, 255>>})
      end
    end
  end
end
