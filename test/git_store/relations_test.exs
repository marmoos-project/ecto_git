defmodule GitStore.RelationsTest do
  use ExUnit.Case, async: true

  alias GitStore.Schema

  defmodule Person do
    use GitStore.Schema

    @primary_key {:path, "meta"}
    schema "/" do
      field(:name, :string)
      has_many(:boats, GitStore.RelationsTest.Boat, layout: :submodule)
    end
  end

  defmodule Boat do
    use GitStore.Schema

    alias GitStore.RelationsTest.{Person, Trip}

    @primary_key {:path, "meta"}
    schema "/" do
      field(:name, :string)
      belongs_to(:owner, Person, layout: :submodule, path: "people/owner")
      has_many(:trips, Trip, layout: :submodule, inverse: :boat)
    end
  end

  defmodule Trip do
    use GitStore.Schema

    alias GitStore.RelationsTest.{Boat, Entry}

    @primary_key {:path, "meta"}
    schema "/" do
      belongs_to(:boat, Boat, layout: :submodule)
      has_many(:log, Entry, layout: :dir, path: "journal")
    end
  end

  defmodule Entry do
    use GitStore.Schema

    alias GitStore.RelationsTest.Trip

    @primary_key {:id, :string, autogenerate: false}
    schema "journal" do
      belongs_to(:trip, Trip, layout: :dir, field: :folder)
      field(:text, :string)
    end
  end

  defp compile(body) do
    name = "GitStore.RelationsTest.M#{System.unique_integer([:positive])}"

    Code.compile_string("""
    defmodule #{name} do
      use GitStore.Schema
      #{body}
    end
    """)
  end

  defp root(block), do: compile(~s|@primary_key {:path, "meta"}\nschema "/" do\n#{block}\nend|)

  describe "has_many/3 and belongs_to/3" do
    test "declare relations, by name" do
      assert Schema.relations(Boat) == %{
               owner: %{
                 cardinality: :one,
                 layout: :submodule,
                 schema: Person,
                 path: "people/owner",
                 path_key: nil,
                 inverse: nil
               },
               trips: %{
                 cardinality: :many,
                 layout: :submodule,
                 schema: Trip,
                 path: "trips",
                 path_key: nil,
                 inverse: :boat
               }
             }

      assert %{
               log: %{cardinality: :many, layout: :dir, schema: Entry, path: "journal"},
               boat: %{cardinality: :one, layout: :submodule, path: "boat"}
             } = Schema.relations(Trip)

      assert Schema.relations(Entry) == %{
               trip: %{
                 cardinality: :one,
                 layout: :dir,
                 schema: Trip,
                 path: nil,
                 path_key: nil,
                 inverse: nil
               }
             }
    end

    test "are not Ecto associations, and define a virtual field, not loaded" do
      for schema <- [Person, Boat, Trip, Entry] do
        assert schema.__schema__(:associations) == []
      end

      assert Boat.__schema__(:fields) == [:path, :name]
      assert Trip.__schema__(:virtual_fields) == [:boat, :log]

      assert %Trip{
               log: %Ecto.Association.NotLoaded{__field__: :log, __cardinality__: :many},
               boat: %Ecto.Association.NotLoaded{__owner__: Trip, __cardinality__: :one}
             } = %Trip{}

      assert %Entry{trip: %Ecto.Association.NotLoaded{}} = %Entry{}
    end

    test "belongs_to/3 with layout: :dir defines the directory field" do
      assert Schema.dir_field(Entry) == :folder
      assert Entry.__schema__(:primary_key) == [:id, :folder]
      assert %Entry{}.folder == "journal"
      assert Schema.dir_field(Trip) == nil
    end
  end

  describe "declaration errors" do
    test "a layout is required" do
      for call <- ["has_many(:a, Foo)", "belongs_to(:a, Foo, path: \"a\")"] do
        assert_raise ArgumentError, ~r/needs layout: :dir or :submodule, got: nil/, fn ->
          root(call)
        end
      end

      assert_raise ArgumentError, ~r/got: :table/, fn ->
        root("has_many(:a, Foo, layout: :table)")
      end
    end

    test "options depend on the kind and layout" do
      for {call, key} <- [
            {"has_many(:a, Foo, layout: :dir, field: :f)", ":field"},
            {"has_many(:a, Foo, layout: :dir, foreign_key: :f)", ":foreign_key"},
            {"belongs_to(:a, Foo, layout: :dir, path: \"a\")", ":path"},
            {"belongs_to(:a, Foo, layout: :submodule, field: :f)", ":field"}
          ] do
        assert_raise ArgumentError, ~r/does not take \[#{key}\]/, fn -> root(call) end
      end
    end

    test "arguments must be literal" do
      assert_raise ArgumentError, ~r/needs literal options/, fn ->
        root("opts = [layout: :dir]\nhas_many(:a, Foo, opts)")
      end

      assert_raise ArgumentError, ~r/needs a literal atom/, fn ->
        root("name = :a\nhas_many(name, Foo, layout: :dir)")
      end

      assert_raise ArgumentError, ~r/needs a schema module/, fn ->
        root(~s|has_many(:a, "Foo", layout: :dir)|)
      end

      assert_raise ArgumentError, ~r/takes a name, a schema and options/, fn ->
        root("has_many(:a)")
      end
    end

    test "a relation name is used once, whatever declares it" do
      assert_raise ArgumentError, ~r/relation :a defined twice/, fn ->
        root(
          ~s|has_many(:a, Foo, layout: :dir)\nbelongs_to(:a, Bar, layout: :submodule, path: "b")|
        )
      end
    end

    test "relation paths do not overlap" do
      for block <- [
            ~s|has_many(:a, Foo, layout: :dir)\nbelongs_to(:b, Foo, layout: :submodule, path: "a")|,
            ~s|has_many(:a, Foo, layout: :dir, path: "x")\nhas_many(:b, Foo, layout: :submodule, path: "x/y")|,
            ~s|has_many(:a, Foo, layout: :submodule, path: "x/y")\nhas_many(:b, Foo, layout: :dir, path: "x")|
          ] do
        assert_raise ArgumentError, ~r/relations :a and :b overlap/, fn -> root(block) end
      end
    end

    test "a relation path is relative, normalised, and outside .git" do
      for path <- ["../x", "/x", "", ".git", "a/./b", "a/"] do
        assert_raise ArgumentError, ~r/invalid relation path/, fn ->
          root(~s|has_many(:a, Foo, layout: :submodule, path: #{inspect(path)})|)
        end
      end
    end

    test "a document is in one directory" do
      assert_raise ArgumentError, ~r/:dir declared twice/, fn ->
        compile(
          ~s|schema "x" do\nbelongs_to(:a, Foo, layout: :dir)\nbelongs_to(:b, Bar, layout: :dir, field: :f)\nend|
        )
      end
    end

    test "a :submodule relation is declared at the root of a repository" do
      for module <- [
            ~s|schema "x" do\nhas_many(:a, Foo, layout: :submodule)\nend|,
            ~s|@primary_key {:id, :string, autogenerate: false}\nschema "/" do\nbelongs_to(:a, Foo, layout: :submodule)\nend|
          ] do
        assert_raise ArgumentError, ~r/must be the root of its repository/, fn ->
          compile(module)
        end
      end

      assert [{_, _}] = compile(~s|schema "x" do\nhas_many(:a, Foo, layout: :dir)\nend|)
    end

    test "an inline embed's block is not rewritten" do
      [{module, _} | _] =
        compile(~s|schema "x" do\nembeds_one :e, E do\nfield(:has_many, :string)\nend\nend|)

      assert Schema.relations(module) == %{}
    end
  end

  describe "inverse/2" do
    test "the :inverse option" do
      assert {:ok, :boat} = Schema.inverse(Boat, :trips)
    end

    test "inferred from the only relation back, same layout, other cardinality" do
      assert {:ok, :trips} = Schema.inverse(Trip, :boat)
      assert {:ok, :owner} = Schema.inverse(Person, :boats)
      assert {:ok, :boats} = Schema.inverse(Boat, :owner)
      assert {:ok, :trip} = Schema.inverse(Trip, :log)
      assert {:ok, :log} = Schema.inverse(Entry, :trip)
    end

    test "none" do
      [{module, _}] =
        root("has_many(:a, GitStore.RelationsTest.Person, layout: :submodule)")

      assert {:ok, nil} = Schema.inverse(module, :a)
    end

    test "a related module that is not a schema" do
      [{module, _}] = root("has_many(:a, Nope, layout: :submodule)")
      assert {:error, {:not_a_schema, Nope}} = Schema.inverse(module, :a)
      assert {:error, [a: {:not_a_schema, Nope}]} = Schema.check_inverses(module)
    end

    test "ambiguous, or invalid" do
      suffix = System.unique_integer([:positive])

      Code.compile_string("""
      defmodule GitStore.RelationsTest.A#{suffix} do
        use GitStore.Schema
        @primary_key {:path, "meta"}
        schema "/" do
          has_many(:x, GitStore.RelationsTest.B#{suffix}, layout: :submodule)
          has_many(:y, GitStore.RelationsTest.B#{suffix}, layout: :submodule, inverse: :nope)
        end
      end

      defmodule GitStore.RelationsTest.B#{suffix} do
        use GitStore.Schema
        @primary_key {:path, "meta"}
        schema "/" do
          belongs_to(:p, GitStore.RelationsTest.A#{suffix}, layout: :submodule)
          belongs_to(:q, GitStore.RelationsTest.A#{suffix}, layout: :submodule, inverse: :x)
          # Another layout is not an inverse.
          belongs_to(:r, GitStore.RelationsTest.A#{suffix}, layout: :dir)
        end
      end
      """)

      a = Module.concat(GitStore.RelationsTest, "A#{suffix}")
      b = Module.concat(GitStore.RelationsTest, "B#{suffix}")

      assert {:error, {:ambiguous_inverse, [:p, :q]}} = Schema.inverse(a, :x)
      assert {:error, {:invalid_inverse, :nope}} = Schema.inverse(a, :y)
      assert {:error, {:ambiguous_inverse, [:x, :y]}} = Schema.inverse(b, :p)
      assert {:ok, :x} = Schema.inverse(b, :q)
      assert {:ok, nil} = Schema.inverse(b, :r)

      assert {:error, [x: {:ambiguous_inverse, [:p, :q]}, y: {:invalid_inverse, :nope}]} =
               Schema.check_inverses(a)

      assert {:error, [p: {:ambiguous_inverse, [:x, :y]}, q: {:not_mutual, ^a, :x}]} =
               Schema.check_inverses(b)
    end

    test "an unknown relation raises" do
      assert_raise ArgumentError, ~r/has no relation :nope/, fn -> Schema.inverse(Boat, :nope) end
    end
  end

  describe "check_inverses/1" do
    test "mutual inverses" do
      for schema <- [Person, Boat, Trip, Entry], do: assert(:ok = Schema.check_inverses(schema))
    end

    test "every model's relations point back" do
      {:ok, modules} = :application.get_key(:git_store, :modules)

      for module <- modules,
          Code.ensure_loaded?(module),
          function_exported?(module, :__schema__, 1) do
        assert Schema.check_inverses(module) == :ok, inspect(module)
      end
    end
  end
end
