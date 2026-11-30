defmodule GitStore.Codec.YamlTest do
  use ExUnit.Case, async: true

  alias GitStore.Codec.Yaml
  alias GitStore.Test.LogEntry

  test "ext, embedded format and path" do
    assert Yaml.ext() == "yaml"
    assert Yaml.embedded_format() == :yaml

    schema_meta = %{schema: LogEntry, source: "catalogs"}
    assert Yaml.path(%{path: "/repo"}, schema_meta, id: "1") == "/repo/catalogs/1.yaml"
  end

  describe "encode/2" do
    test "one mapping, keys sorted and nil left out at any depth, lists in order" do
      document = %{
        "title" => "Before leaving",
        "note" => nil,
        "groups" => [
          %{"title" => "Engine", "id" => "engine", "hint" => nil},
          %{"title" => "Deck", "id" => "deck", "items" => ["b", "a"]}
        ]
      }

      assert Yaml.encode(document, nil) ==
               {:ok,
                """
                groups:
                  - id: engine
                    title: Engine
                  - id: deck
                    items:
                      - b
                      - a
                    title: Deck
                title: Before leaving
                """}
    end

    test "refuses a body" do
      assert {:error, :body_not_supported} = Yaml.encode(%{"a" => 1}, "Body")
      assert {:error, :body_not_supported} = Yaml.encode(%{"a" => 1}, "")
    end
  end

  describe "decode/1" do
    test "round-trips nested maps and lists through encode/2" do
      document = %{
        "title" => "Départ\n---\nsuite",
        "count" => 6,
        "enabled" => true,
        "mmsi" => "227000000",
        "on" => "2026-01-01",
        "groups" => [%{"id" => "a", "items" => [%{"id" => "b", "tags" => ["x", "y"]}]}],
        "owner" => %{"name" => "Jean", "boat" => %{"name" => "Sloop"}}
      }

      assert {:ok, content} = Yaml.encode(document, nil)
      assert {:ok, ^document, nil} = Yaml.decode(content)
    end

    test "round-trips strings yamerl reads as numbers when written plain" do
      strings = ["1.", ".5", "1.e3", "1_000", "8", "1.0", "it's 1.", "Touche"]
      document = %{"ignored" => strings, "page" => "12."}

      assert {:ok, content} = Yaml.encode(document, nil)
      assert content =~ "- '1.'\n"
      assert content =~ "- Touche\n"
      assert {:ok, ^document, nil} = Yaml.decode(content)
    end

    test "quotes what a string decoded on its own would not read back, checking all at once" do
      strings =
        ~w(--- ... 1. .5 Touche ?x -x x:y = << .NaN 2026-11-30 12:00:00 1:2 1.) ++
          ["--- x", "... x", "a  b", "il est 1."]

      document = %{"strings" => strings, "nested" => [%{"page" => "12."}, %{"page" => "Touche"}]}

      assert {:ok, content} = Yaml.encode(document, nil)

      quoted =
        for string <- strings,
            String.contains?(content, "- '#{string}'\n"),
            uniq: true,
            do: string

      decoded_alone =
        for string <- strings,
            YamlElixir.read_from_string(string) != {:ok, string},
            uniq: true,
            do: string

      assert quoted == decoded_alone
      assert "---" in quoted and "1." in quoted
      assert {:ok, ^document, nil} = Yaml.decode(content)
    end

    test "dates and times come back as strings" do
      assert {:ok, %{"on" => "2026-01-01", "at" => "12:00:00"}, nil} =
               Yaml.decode("on: 2026-01-01\nat: 12:00:00\n")
    end

    test "an empty file is an empty mapping" do
      assert {:ok, %{}, nil} = Yaml.decode("")
      assert {:ok, %{}, nil} = Yaml.decode("# nothing\n")
    end

    test "a top level that is not a mapping is refused" do
      assert {:error, :invalid_yaml} = Yaml.decode("- a\n- b\n")
      assert {:error, :invalid_yaml} = Yaml.decode("text\n")
    end

    test "broken YAML" do
      assert {:error, {:invalid_yaml, _}} = Yaml.decode("a: [b\n")
    end
  end
end
