defmodule GitStore.MediaTest do
  use ExUnit.Case, async: true

  alias GitStore.Media

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule Boat do
    use GitStore.Schema

    @primary_key :singleton
    document "meta" do
      field(:name, :string)
      collection(:medias, GitStore.Media)
    end
  end

  defmodule Entry do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "logbook" do
      field(:title, :string)
      collection(:photos, GitStore.Media)
      collection(:notes, GitStore.MediaTest.Entry)
    end
  end

  defmodule Ship do
    use GitStore.Schema

    repo "ship" do
      document(:meta, GitStore.MediaTest.Boat)
      collection(:medias, GitStore.Media)
      collection(:logbook, GitStore.MediaTest.Entry)
    end
  end

  @moduletag :tmp_dir

  # Not valid UTF-8.
  @jpeg <<0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10, ?J, ?F, ?I, ?F, 0, 0xC3, 0x28>>

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "repos")
    start_supervised!({Repo, path: root, flat: true})
    boat = Repo.insert!(%Boat{name: "B"}, prefix: "b")
    source = Path.join(dir, "cape.jpg")
    File.write!(source, @jpeg)
    %{root: root, repo_dir: Path.join(root, "b"), boat: boat, source: source, dir: dir}
  end

  defp git(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    output
  end

  defp subjects(dir), do: dir |> git(["log", "--format=%s"]) |> String.split("\n", trim: true)

  defp committed(dir, rel) do
    case System.cmd("git", ["-C", dir, "cat-file", "blob", "HEAD:#{rel}"], stderr_to_stdout: true) do
      {data, 0} -> data
      _ -> nil
    end
  end

  defp source(dir, name, content) do
    path = Path.join(dir, name)
    File.write!(path, content)
    path
  end

  describe "put/6" do
    test "copies and commits the file", %{boat: boat, source: source, repo_dir: repo_dir} do
      assert {:ok, media} = Media.put(Repo, boat, :medias, "2026/cape.jpg", source)

      full_path = Path.join(repo_dir, "meta/medias/2026/cape.jpg")

      assert media == %Media{
               path: "2026/cape.jpg",
               full_path: full_path,
               content_type: "image/jpeg",
               size: byte_size(@jpeg)
             }

      assert File.read!(full_path) == @jpeg
      assert committed(repo_dir, "meta/medias/2026/cape.jpg") == @jpeg
      assert hd(subjects(repo_dir)) == "add meta/medias/2026/cape.jpg"
      assert git(repo_dir, ["status", "--porcelain"]) == ""
    end

    test "takes a commit message", %{boat: boat, source: source, repo_dir: repo_dir} do
      assert {:ok, _} = Media.put(Repo, boat, :medias, "cape.jpg", source, message: "photo")
      assert hd(subjects(repo_dir)) == "photo"
    end

    test "an unknown extension is application/octet-stream", %{boat: boat, dir: dir} do
      source = source(dir, "track.zzz", "data")

      assert {:ok, %Media{content_type: "application/octet-stream"}} =
               Media.put(Repo, boat, :medias, "track.zzz", source)
    end

    test "does not replace a file unless asked", ctx do
      %{boat: boat, source: source, repo_dir: repo_dir, dir: dir} = ctx
      {:ok, _} = Media.put(Repo, boat, :medias, "cape.jpg", source)
      other = source(dir, "other.jpg", "other")

      assert Media.put(Repo, boat, :medias, "cape.jpg", other) == {:error, :eexist}
      assert committed(repo_dir, "meta/medias/cape.jpg") == @jpeg

      assert {:ok, %Media{size: 5}} =
               Media.put(Repo, boat, :medias, "cape.jpg", other, overwrite: true)

      assert committed(repo_dir, "meta/medias/cape.jpg") == "other"
      assert hd(subjects(repo_dir)) == "update meta/medias/cape.jpg"
    end

    test "a missing source", %{boat: boat, dir: dir} do
      assert Media.put(Repo, boat, :medias, "x.jpg", Path.join(dir, "missing")) ==
               {:error, :enoent}

      assert Media.put(Repo, boat, :medias, "x.jpg", dir) == {:error, :enoent}
    end

    test "in a repo's collection", %{source: source, repo_dir: repo_dir} do
      {:ok, media} = Media.put(Repo, Ship, :medias, "cape.jpg", source, prefix: "b")
      assert media.full_path == Path.join(repo_dir, "medias/cape.jpg")
      assert committed(repo_dir, "medias/cape.jpg") == @jpeg
      assert {:ok, ^media} = Media.get(Repo, Ship, :medias, "cape.jpg", prefix: "b")
      assert {:ok, [^media]} = Media.list(Repo, Ship, :medias, prefix: "b")
      assert Media.delete(Repo, Ship, :medias, "cape.jpg", prefix: "b") == :ok
      assert committed(repo_dir, "medias/cape.jpg") == nil
    end

    test "in a document's collection", %{source: source, repo_dir: repo_dir} do
      entry = Repo.insert!(GitStore.build(Ship, :logbook, id: "1"), prefix: "b")
      {:ok, media} = Media.put(Repo, entry, :photos, "cape.jpg", source)
      assert media.path == "cape.jpg"
      assert media.full_path == Path.join(repo_dir, "logbook/1/photos/cape.jpg")
      assert committed(repo_dir, "logbook/1/photos/cape.jpg") == @jpeg
    end
  end

  describe "paths" do
    test "unsafe paths are refused", %{boat: boat, source: source, repo_dir: repo_dir} do
      for path <- ["../meta.md", "/etc/passwd", "a/../../x", ".git/config", "a/.GIT/x", "", "."] do
        assert Media.put(Repo, boat, :medias, path, source) == {:error, :unsafe_path}, path
        assert Media.get(Repo, boat, :medias, path) == {:error, :unsafe_path}, path
        assert Media.delete(Repo, boat, :medias, path) == {:error, :unsafe_path}, path
      end

      assert committed(repo_dir, "meta.md") =~ "name: B"
    end

    test "an unsafe collection directory is refused", %{source: source} do
      for id <- ["a/.git", "a/.GIT/b"] do
        entry = %Entry{id: id} |> Ecto.put_meta(prefix: "b")
        assert Media.put(Repo, entry, :photos, "x.jpg", source) == {:error, :unsafe_path}, id
        assert Media.list(Repo, entry, :photos) == {:error, :unsafe_path}, id
      end
    end

    test "an unknown collection, or one of documents, raises", %{boat: boat, source: source} do
      assert_raise ArgumentError, ~r/no media collection :photos/, fn ->
        Media.put(Repo, boat, :photos, "x.jpg", source)
      end

      assert_raise ArgumentError, ~r/no media collection :logbook/, fn ->
        Media.list(Repo, Ship, :logbook)
      end
    end
  end

  describe "get/5 and list/4" do
    setup %{boat: boat, dir: dir} do
      for path <- ["b.png", "a.pdf", "2026/11/c.jpg", "2026/d.mp3"] do
        {:ok, _} = Media.put(Repo, boat, :medias, path, source(dir, Path.basename(path), path))
      end

      :ok
    end

    test "get/5", %{boat: boat, repo_dir: repo_dir} do
      assert {:ok, %Media{path: "2026/d.mp3", content_type: "audio/mpeg", size: 10}} =
               Media.get(Repo, boat, :medias, "2026/d.mp3")

      assert Media.get(Repo, boat, :medias, "missing.jpg") == {:error, :enoent}
      assert Media.get(Repo, boat, :medias, "2026") == {:error, :enoent}

      File.ln_s!(Path.join(repo_dir, "meta.md"), Path.join(repo_dir, "meta/medias/link.md"))
      assert Media.get(Repo, boat, :medias, "link.md") == {:error, :enoent}
    end

    test "lists the files, in subdirectories too, by path", %{boat: boat, repo_dir: repo_dir} do
      File.ln_s!(Path.join(repo_dir, "meta.md"), Path.join(repo_dir, "meta/medias/link.md"))

      assert {:ok, media} = Media.list(Repo, boat, :medias)
      assert Enum.map(media, & &1.path) == ["2026/11/c.jpg", "2026/d.mp3", "a.pdf", "b.png"]
      assert %Media{content_type: "application/pdf", size: 5} = Enum.at(media, 2)
    end

    test "order, offset and limit", %{boat: boat} do
      paths = fn opts ->
        {:ok, media} = Media.list(Repo, boat, :medias, opts)
        Enum.map(media, & &1.path)
      end

      assert paths.(order: :desc, limit: 2) == ["b.png", "a.pdf"]
      assert paths.(offset: 1, limit: 2) == ["2026/d.mp3", "a.pdf"]
      assert paths.(offset: 9) == []
      assert_raise ArgumentError, fn -> Media.list(Repo, boat, :medias, order: :up) end
      assert_raise ArgumentError, fn -> Media.list(Repo, boat, :medias, limit: -1) end
    end

    test "a missing directory is empty", %{boat: boat} do
      assert Media.list(Repo, Ship, :medias, prefix: "b") == {:ok, []}
    end
  end

  describe "delete/5" do
    test "removes, commits and prunes directories", %{boat: boat, source: source} = ctx do
      {:ok, _} = Media.put(Repo, boat, :medias, "2026/11/cape.jpg", source)

      assert Media.delete(Repo, boat, :medias, "2026/11/cape.jpg") == :ok
      assert committed(ctx.repo_dir, "meta/medias/2026/11/cape.jpg") == nil
      assert hd(subjects(ctx.repo_dir)) == "delete meta/medias/2026/11/cape.jpg"
      refute File.exists?(Path.join(ctx.repo_dir, "meta/medias"))
    end

    test "a missing file", %{boat: boat, repo_dir: repo_dir} do
      count = length(subjects(repo_dir))
      assert Media.delete(Repo, boat, :medias, "missing.jpg") == {:error, :enoent}
      assert length(subjects(repo_dir)) == count
    end
  end

  describe "transactions" do
    test "a document and a media in one commit", %{boat: boat, source: source, repo_dir: repo_dir} do
      count = length(subjects(repo_dir))

      {:ok, _} =
        Repo.transaction(
          fn ->
            Repo.update!(Ecto.Changeset.change(boat, name: "C"))
            {:ok, _} = Media.put(Repo, boat, :medias, "cape.jpg", source)
          end,
          message: "both"
        )

      assert subjects(repo_dir) |> length() == count + 1
      assert hd(subjects(repo_dir)) == "both"
      assert committed(repo_dir, "meta/medias/cape.jpg") == @jpeg
    end

    test "a rollback removes a new file and restores a replaced one", ctx do
      %{boat: boat, source: source, repo_dir: repo_dir, dir: dir} = ctx
      {:ok, _} = Media.put(Repo, boat, :medias, "cape.jpg", source)
      other = source(dir, "other.jpg", "other")

      assert {:error, :undo} =
               Repo.transaction(fn ->
                 {:ok, _} = Media.put(Repo, boat, :medias, "cape.jpg", other, overwrite: true)
                 {:ok, _} = Media.put(Repo, boat, :medias, "new/x.jpg", other)
                 :ok = Media.delete(Repo, boat, :medias, "cape.jpg")
                 Repo.rollback(:undo)
               end)

      assert File.read!(Path.join(repo_dir, "meta/medias/cape.jpg")) == @jpeg
      refute File.exists?(Path.join(repo_dir, "meta/medias/new"))
      assert git(repo_dir, ["status", "--porcelain"]) == ""
    end

    test "an error does not fail the caller's transaction", ctx do
      %{boat: boat, source: source, repo_dir: repo_dir} = ctx
      {:ok, _} = Media.put(Repo, boat, :medias, "cape.jpg", source)

      assert {:ok, {:error, :eexist}} =
               Repo.transaction(fn ->
                 Repo.update!(Ecto.Changeset.change(boat, name: "C"))
                 Media.put(Repo, boat, :medias, "cape.jpg", source)
               end)

      assert committed(repo_dir, "meta.md") =~ "name: C"
    end
  end

  describe "as a collection" do
    test "load/4 and preload/4 list the media", %{boat: boat, source: source} do
      {:ok, media} = Media.put(Repo, boat, :medias, "cape.jpg", source)

      assert GitStore.load(Repo, boat, :medias) == {:ok, [media]}
      assert {:ok, %Boat{medias: [^media]}} = GitStore.preload(Repo, boat, :medias)
      assert GitStore.load(Repo, Ship, :medias, prefix: "b") == {:ok, []}
    end

    test "preloads nested in documents' collections", %{source: source} do
      entry = Repo.insert!(GitStore.build(Ship, :logbook, id: "1"), prefix: "b")
      {:ok, media} = Media.put(Repo, entry, :photos, "cape.jpg", source)

      assert {:ok, [%Entry{id: "1", photos: [^media]}]} =
               GitStore.load(Repo, Ship, :logbook, prefix: "b")
               |> then(fn {:ok, entries} -> GitStore.preload(Repo, entries, :photos) end)
    end

    test "build/3 raises" do
      assert_raise ArgumentError, ~r/media collection/, fn -> GitStore.build(Ship, :medias) end
    end

    test "follow their document when its primary key changes", ctx do
      %{source: source, repo_dir: repo_dir} = ctx
      entry = Repo.insert!(GitStore.build(Ship, :logbook, id: "1"), prefix: "b")
      {:ok, _} = Media.put(Repo, entry, :photos, "2026/cape.jpg", source)

      entry = Repo.update!(Ecto.Changeset.change(entry, id: "2"))

      assert committed(repo_dir, "logbook/2/photos/2026/cape.jpg") == @jpeg
      assert committed(repo_dir, "logbook/1/photos/2026/cape.jpg") == nil
      assert {:ok, [%Media{path: "2026/cape.jpg"}]} = Media.list(Repo, entry, :photos)
    end
  end
end
