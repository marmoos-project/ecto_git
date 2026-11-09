defmodule GitStore.PreloadTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias GitStore.Gitmodules

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule Person do
    use GitStore.Schema

    @primary_key {:path, "meta"}
    schema "/" do
      field(:name, :string)
      has_many(:boats, GitStore.PreloadTest.Boat, layout: :submodule)
    end
  end

  defmodule Boat do
    use GitStore.Schema

    alias GitStore.PreloadTest.{Person, Trip}

    @primary_key {:path, "meta"}
    schema "/" do
      field(:name, :string)
      belongs_to(:owner, Person, layout: :submodule)
      has_many(:trips, Trip, layout: :submodule, inverse: :boat)
    end
  end

  defmodule Trip do
    use GitStore.Schema

    alias GitStore.PreloadTest.{Boat, Entry}

    @primary_key {:path, "meta"}
    schema "/" do
      field(:title, :string)
      belongs_to(:boat, Boat, layout: :submodule)
      has_many(:log, Entry, layout: :dir, path: "journal")
    end
  end

  defmodule Entry do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    schema "journal" do
      belongs_to(:trip, GitStore.PreloadTest.Trip, layout: :dir)
      field(:text, :string)
    end
  end

  # A parent without a fixed path.
  defmodule Folder do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    schema "folders" do
      has_many(:items, GitStore.PreloadTest.Item, layout: :dir)
    end
  end

  defmodule Item do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    schema "items" do
      belongs_to(:folder, Folder, layout: :dir)
    end
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "repos")
    start_supervised!({Repo, path: root, flat: true})

    person = Repo.insert!(%Person{name: "Pat"}, prefix: "p")
    boat = Repo.insert!(%Boat{name: "Boaty"}, prefix: "b")
    trip = Repo.insert!(%Trip{title: "Out"}, prefix: "t")
    entry = Repo.insert!(%Entry{id: "e1", text: "Left"}, prefix: "t")

    link(root, "p", "boats/b", "b")
    link(root, "b", "owner", "p")
    link(root, "b", "trips/t", "t")
    link(root, "t", "boat", "b")

    %{root: root, person: person, boat: boat, trip: trip, entry: entry}
  end

  # .gitmodules is all load/4 reads: no need for GitStore.link/5's gitlinks.
  defp link(root, prefix, path, id) do
    dir = Path.join(root, prefix)
    {:ok, modules} = Gitmodules.read(dir)
    :ok = Gitmodules.write(dir, Gitmodules.put(modules, path, id))
  end

  describe "load/4, layout: :submodule" do
    test "has_many reads the linked repositories' root documents", %{boat: boat, root: root} do
      Repo.insert!(%Trip{title: "Back"}, prefix: "u")
      link(root, "b", "trips/u", "u")

      assert {:ok, [%Trip{title: "Out"} = t, %Trip{title: "Back"} = u]} =
               GitStore.load(Repo, boat, :trips)

      assert Ecto.get_meta(t, :prefix) == "t"
      assert Ecto.get_meta(u, :prefix) == "u"

      assert {:ok, [%Trip{title: "Back"}]} =
               GitStore.load(Repo, boat, :trips, order: :desc, limit: 1)

      assert {:ok, [%Trip{title: "Back"}]} = GitStore.load(Repo, boat, :trips, offset: 1)
    end

    test "has_many: a link not fetched is an error, or skipped", %{boat: boat, root: root} do
      link(root, "b", "trips/u", "u")

      log =
        capture_log(fn ->
          assert {:error, {"trips/u", {:not_fetched, "u"}}} = GitStore.load(Repo, boat, :trips)

          assert {:ok, [%Trip{title: "Out"}]} =
                   GitStore.load(Repo, boat, :trips, ignore_errors: true)
        end)

      assert log =~ "cannot load trips/u"
    end

    test "has_many: no link is an empty relation", %{trip: trip} do
      Repo.insert!(%Boat{name: "Alone"}, prefix: "lonely")
      {:ok, alone} = GitStore.read(Repo, Boat, "meta.md", prefix: "lonely")

      assert {:ok, []} = GitStore.load(Repo, alone, :trips)
      assert {:ok, nil} = GitStore.load(Repo, alone, :owner)
      assert {:ok, [%Entry{}]} = GitStore.load(Repo, trip, :log)
    end

    test "belongs_to reads the linked repository's root document", %{trip: trip, boat: boat} do
      assert {:ok, %Boat{name: "Boaty"} = loaded} = GitStore.load(Repo, trip, :boat)
      assert Ecto.get_meta(loaded, :prefix) == "b"
      assert {:ok, %Person{name: "Pat"}} = GitStore.load(Repo, boat, :owner)
    end

    test "belongs_to: a link not fetched is an error", %{trip: trip, root: root} do
      link(root, "t", "boat", "gone")
      assert {:error, {"boat", {:not_fetched, "gone"}}} = GitStore.load(Repo, trip, :boat)
    end

    test "an unsafe .gitmodules is an error", %{trip: trip, root: root} do
      File.write!(
        Path.join(root, "t/.gitmodules"),
        ~s([submodule "boat"]\npath = boat\nurl = ../../x\n)
      )

      assert {:error, {".gitmodules", {:invalid_url, "boat", "../../x"}}} =
               GitStore.load(Repo, trip, :boat)
    end

    test "belongs_to needs a struct" do
      assert_raise ArgumentError, ~r/is a belongs_to relation: it needs a struct/, fn ->
        GitStore.load(Repo, Trip, :boat)
      end
    end
  end

  describe "load/4, belongs_to with layout: :dir" do
    test "reads the document whose directory holds this one", %{entry: entry} do
      assert {:ok, %Trip{title: "Out"} = trip} = GitStore.load(Repo, entry, :trip)
      assert Ecto.get_meta(trip, :prefix) == "t"
    end

    test "nil when the document is not in such a directory, or there is no parent", %{
      entry: entry
    } do
      assert {:ok, nil} = GitStore.load(Repo, %{entry | dir: "elsewhere"}, :trip)

      orphan = Repo.insert!(%Entry{id: "e2"}, prefix: "orphan")
      assert {:error, {"meta.md", :enoent}} = GitStore.load(Repo, orphan, :trip)
    end

    test "a parent not at a fixed path raises" do
      assert_raise ArgumentError, ~r/Folder is not at a fixed path: id has no default/, fn ->
        GitStore.load(Repo, Ecto.put_meta(%Item{id: "i", dir: "items"}, prefix: "t"), :folder)
      end
    end
  end

  describe "preload/4" do
    test "puts relations in their virtual fields, nested", %{trip: trip} do
      assert %Ecto.Association.NotLoaded{} = trip.boat

      assert {:ok, %Trip{} = trip} = GitStore.preload(Repo, trip, [:log, boat: [owner: :boats]])

      assert [%Entry{id: "e1", trip: %Ecto.Association.NotLoaded{}}] = trip.log
      assert %Boat{name: "Boaty", trips: %Ecto.Association.NotLoaded{}} = trip.boat
      assert %Person{name: "Pat", boats: [%Boat{name: "Boaty"}]} = trip.boat.owner
    end

    test "a list, nil, and a single relation", %{trip: trip, root: root} do
      Repo.insert!(%Trip{title: "Back"}, prefix: "u")
      {:ok, back} = GitStore.read(Repo, Trip, "meta.md", prefix: "u")

      assert {:ok, [%Trip{title: "Out", boat: %Boat{}}, %Trip{title: "Back", boat: nil}]} =
               GitStore.preload(Repo, [trip, back], :boat)

      assert {:ok, nil} = GitStore.preload(Repo, nil, :boat)
      assert {:ok, []} = GitStore.preload(Repo, [], :boat)
      assert File.dir?(Path.join(root, "u"))
    end

    test "passes options to every load", %{boat: boat, root: root} do
      Repo.insert!(%Trip{title: "Back"}, prefix: "u")
      link(root, "b", "trips/u", "u")

      assert {:ok, %Boat{trips: [%Trip{title: "Back"}]}} =
               GitStore.preload(Repo, boat, :trips, order: :desc, limit: 1)
    end

    test "errors name the relations", %{person: person, root: root} do
      link(root, "b", "trips/u", "u")

      capture_log(fn ->
        assert {:error, {:boats, {:trips, {"trips/u", {:not_fetched, "u"}}}}} =
                 GitStore.preload(Repo, person, boats: :trips)
      end)
    end

    test "invalid preloads and :prefix raise", %{trip: trip} do
      assert_raise ArgumentError, ~r/no :prefix/, fn ->
        GitStore.preload(Repo, trip, :boat, prefix: "t")
      end

      assert_raise ArgumentError, ~r/invalid preload/, fn ->
        GitStore.preload(Repo, trip, "boat")
      end

      assert_raise ArgumentError, ~r/has no relation :nope/, fn ->
        GitStore.preload(Repo, trip, :nope)
      end
    end
  end
end
