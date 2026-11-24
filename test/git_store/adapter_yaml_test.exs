defmodule GitStore.AdapterYamlTest do
  use ExUnit.Case, async: true

  import Ecto.Changeset, only: [change: 2]

  alias GitStore.Schema

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule Item do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field(:id, :string)
      field(:title, :string)
    end
  end

  defmodule Catalog do
    use GitStore.Schema, codec: GitStore.Codec.Yaml

    @primary_key {:id, :string, autogenerate: false}
    document "catalogs" do
      field(:title, :string)
      field(:note, :string)
      embeds_many(:items, Item)
    end
  end

  defmodule Note do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "notes" do
      field(:title, :string)
      body(:text)
    end
  end

  defmodule Checklist do
    use GitStore.Schema

    repo "checklist" do
      collection(:catalogs, Catalog)
      collection(:notes, Note)
    end
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({Repo, path: dir})
    %{dir: dir}
  end

  defp catalog(id, title) do
    Schema.cast_parent(
      %Catalog{id: id, title: title, items: [%Item{id: "b", title: "B"}, %Item{id: "a"}]},
      :catalogs,
      Checklist
    )
  end

  defp clean?(dir) do
    {output, 0} = System.cmd("git", ["-C", dir, "status", "--porcelain"])
    output == ""
  end

  test "insert, get, update and delete a YAML document", %{dir: dir} do
    path = Path.join(dir, "catalogs/deck.yaml")
    entry = Repo.insert!(catalog("deck", "Deck"))

    assert File.read!(path) == """
           api_version: 1
           id: deck
           items:
             - id: b
               title: B
             - id: a
           title: Deck
           """

    refute File.exists?(Path.join(dir, "catalogs/deck.md"))
    assert clean?(dir)

    assert {:ok, %Catalog{title: "Deck", items: [%Item{id: "b", title: "B"}, %Item{id: "a"}]}} =
             GitStore.read(Repo, Catalog, "catalogs/deck.yaml")

    entry = Repo.update!(change(entry, title: "Pont", note: "Checked daily"))

    assert {:ok, %Catalog{title: "Pont", note: "Checked daily"}} =
             GitStore.read(Repo, Catalog, "catalogs/deck.yaml")

    assert File.read!(path) =~ ~r/^note: Checked daily$/m

    Repo.update!(change(entry, note: nil))
    refute File.read!(path) =~ "note:"

    Repo.delete!(entry)
    refute File.exists?(path)
    assert clean?(dir)
  end

  test "api_version is checked", %{dir: dir} do
    Repo.insert!(catalog("deck", "Deck"))
    path = Path.join(dir, "catalogs/deck.yaml")
    File.write!(path, String.replace(File.read!(path), "api_version: 1", "api_version: 2"))

    assert {:error, {:unsupported_api_version, 2}} =
             GitStore.read(Repo, Catalog, "catalogs/deck.yaml")
  end

  test "a YAML collection is listed beside a markdown one", %{dir: dir} do
    Repo.insert!(catalog("deck", "Deck"))
    Repo.insert!(catalog("engine", "Engine"))

    Repo.insert!(
      Schema.cast_parent(%Note{id: "one", title: "One", text: "Hi\n"}, :notes, Checklist)
    )

    # A markdown file among the catalogs is not one of them.
    File.write!(Path.join(dir, "catalogs/readme.md"), "---\napi_version: 1\n---\n")

    assert {:ok, [%Catalog{title: "Deck"} = deck, %Catalog{title: "Engine"}]} =
             GitStore.load(Repo, Checklist, :catalogs)

    assert Ecto.get_meta(deck, :source) == "catalogs"
    assert {:ok, [%Note{title: "One", text: "Hi\n"}]} = GitStore.load(Repo, Checklist, :notes)
  end
end
