defmodule GitStore.Codec.FrontMatterTest do
  use ExUnit.Case, async: true

  alias GitStore.Codec.FrontMatter

  describe "encode/2" do
    test "writes sorted keys, leaves out nil values at any depth" do
      assert FrontMatter.encode(
               %{name: "Sloop", mmsi: nil, owner: %{name: "Jean", email: nil}},
               "Body\n"
             ) ==
               """
               ---
               name: Sloop
               owner:
                 name: Jean
               ---
               Body
               """
    end

    test "without body" do
      assert FrontMatter.encode(%{name: "Sloop"}) == "---\nname: Sloop\n---\n"
    end
  end

  describe "decode/1" do
    test "round-trips through encode/2" do
      matter = %{
        "message" => "Départ, vent fort\n---\nsuite",
        "speed" => 6,
        "engine" => true,
        "mmsi" => "227000000",
        "crew" => [%{"name" => "Jean"}]
      }

      assert {:ok, ^matter, "Body\n"} =
               matter |> FrontMatter.encode("Body\n") |> FrontMatter.decode()
    end

    test "round-trips strings yamerl reads as numbers when written plain" do
      matter = %{"title" => "1.", "notes" => [".5", "1.e3", "l'heure 1."]}

      assert {:ok, ^matter, nil} = matter |> FrontMatter.encode() |> FrontMatter.decode()
    end

    test "a nil body round-trips; an empty one comes back nil" do
      assert {:ok, %{"name" => "Sloop"}, nil} =
               %{name: "Sloop"} |> FrontMatter.encode() |> FrontMatter.decode()

      assert {:ok, %{"name" => "Sloop"}, nil} =
               %{name: "Sloop"} |> FrontMatter.encode("") |> FrontMatter.decode()
    end

    test "keeps the body as is" do
      assert {:ok, %{"a" => 1}, "line\n---\nmore"} =
               FrontMatter.decode("---\na: 1\n---\nline\n---\nmore")
    end

    test "empty front matter" do
      assert {:ok, %{}, "Body"} = FrontMatter.decode("---\n---\nBody")
    end

    test "no front matter" do
      assert {:error, :invalid_front_matter} = FrontMatter.decode("Body")
      assert {:error, :invalid_front_matter} = FrontMatter.decode("---\na: 1\nBody")
    end

    test "front matter that is not a map" do
      assert {:error, :invalid_front_matter} = FrontMatter.decode("---\n- a\n---\n")
    end

    test "broken YAML" do
      assert {:error, {:invalid_yaml, _}} = FrontMatter.decode("---\na: [b\n---\n")
    end
  end
end
