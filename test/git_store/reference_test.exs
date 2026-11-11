defmodule GitStore.ReferenceTest do
  use ExUnit.Case, async: true

  import Ecto.Changeset, only: [cast: 3]

  alias GitStore.{Reference, Schema}
  alias GitStore.Codec.FrontMatter
  alias GitStore.Test.Voyage

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule Ship do
    use GitStore.Schema

    repo "ship" do
    end
  end

  defmodule Crew do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "crew" do
      field(:name, :string)
      field(:voyage, Reference, repo: Voyage)
      field(:ship, Reference, repo: Ship)
    end
  end

  defp type(field), do: Crew.__schema__(:type, field)

  defp compile(opts) do
    Code.compile_string("""
    defmodule GitStore.ReferenceTest.M#{System.unique_integer([:positive])} do
      use GitStore.Schema
      @primary_key {:id, :string, autogenerate: false}
      document "x" do
        field(:ref, GitStore.Reference#{opts})
      end
    end
    """)
  end

  describe "init/1" do
    test "keeps the repo and its name" do
      assert {:parameterized, {Reference, %{repo: Voyage, name: "voyage"}}} = type(:voyage)
      assert Ecto.Type.type(type(:voyage)) == :map
    end

    test "needs a repo" do
      assert_raise ArgumentError, ~r/needs a :repo/, fn -> compile("") end

      assert_raise ArgumentError, ~r/:repo must be a repo/, fn ->
        compile(", repo: GitStore.Test.Trip")
      end

      assert_raise ArgumentError, ~r/:repo must be a repo/, fn ->
        compile(", repo: GitStore.ReferenceTest.Missing")
      end
    end
  end

  describe "cast" do
    test "a string or a URI" do
      assert {:ok, %URI{scheme: "https", host: "host", path: "/v.git"}} =
               Ecto.Type.cast(type(:voyage), "https://host/v.git")

      assert {:ok, %URI{path: "../v"}} = Ecto.Type.cast(type(:voyage), "../v")

      assert {:ok, %URI{scheme: "file"}} =
               Ecto.Type.cast(type(:voyage), URI.new!("file:///srv/v"))

      assert {:ok, nil} = Ecto.Type.cast(type(:voyage), nil)
    end

    test "anything else is invalid" do
      for value <- ["", "http://a b", 1, %{}] do
        assert :error = Ecto.Type.cast(type(:voyage), value), inspect(value)
      end
    end

    test "in a changeset" do
      changeset = cast(%Crew{}, %{voyage: "https://host/v.git", ship: 1}, [:voyage, :ship])

      assert changeset.changes.voyage == URI.new!("https://host/v.git")
      assert {"is invalid", _} = changeset.errors[:ship]
    end
  end

  describe "dump and load" do
    test "dump names the repo" do
      assert {:ok, %{"schema" => "voyage", "uri" => "https://host/v.git"}} =
               Ecto.Type.dump(type(:voyage), URI.new!("https://host/v.git"))

      assert {:ok, nil} = Ecto.Type.dump(type(:voyage), nil)
      assert :error = Ecto.Type.dump(type(:voyage), "https://host/v.git")
    end

    test "load takes string or atom keys" do
      uri = URI.new!("https://host/v.git")

      assert {:ok, ^uri} =
               Ecto.Type.load(type(:voyage), %{
                 "schema" => "voyage",
                 "uri" => "https://host/v.git"
               })

      assert {:ok, ^uri} =
               Ecto.Type.load(type(:voyage), %{schema: "voyage", uri: "https://host/v.git"})

      assert {:ok, nil} = Ecto.Type.load(type(:voyage), nil)
    end

    test "load refuses another repo, or anything else" do
      for value <- [
            %{"schema" => "ship", "uri" => "https://host/s.git"},
            %{"schema" => "voyage"},
            %{"schema" => "voyage", "uri" => ""},
            %{"schema" => "voyage", "uri" => 1},
            "https://host/v.git"
          ] do
        assert :error = Ecto.Type.load(type(:voyage), value), inspect(value)
      end
    end

    test "equal? compares the URIs" do
      assert Ecto.Type.equal?(type(:voyage), URI.new!("../v"), URI.new!("../v"))
      refute Ecto.Type.equal?(type(:voyage), URI.new!("../v"), URI.new!("../w"))
      assert Ecto.Type.equal?(type(:voyage), nil, nil)
    end
  end

  describe "in a document" do
    test "round trips through Schema.dump/1 and load/2" do
      crew = %Crew{id: "pat", voyage: URI.new!("../v"), ship: URI.new!("https://host/s.git")}
      document = Schema.dump(crew)

      assert {:ok, matter, _} = FrontMatter.decode(document)
      assert matter["voyage"] == %{"schema" => "voyage", "uri" => "../v"}
      assert matter["ship"] == %{"schema" => "ship", "uri" => "https://host/s.git"}

      assert {:ok, %Crew{voyage: voyage, ship: ship}} = Schema.load(Crew, document)
      assert voyage == crew.voyage
      assert ship == crew.ship
    end

    test "a reference to another repo does not load" do
      document = "---\napi_version: 1\nid: pat\nvoyage:\n  schema: ship\n  uri: ../s\n---\n"
      assert {:error, {:invalid_data, _}} = Schema.load(Crew, document)
    end

    @tag :tmp_dir
    test "is written and read by the adapter", %{tmp_dir: dir} do
      start_supervised!({Repo, path: dir})

      crew = Repo.insert!(%Crew{id: "pat", voyage: URI.new!("../v")})
      assert File.read!(Path.join(dir, "crew/pat.md")) =~ "schema: voyage"

      Repo.update!(Ecto.Changeset.change(crew, ship: URI.new!("../s")))

      assert {:ok, %Crew{voyage: %URI{path: "../v"}, ship: %URI{path: "../s"}}} =
               GitStore.read(Repo, Crew, "crew/pat.md")
    end
  end
end
