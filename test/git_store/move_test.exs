defmodule GitStore.MoveTest do
  use ExUnit.Case, async: true

  alias GitStore.LFS
  alias GitStore.Media

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule Note do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "notes" do
      field(:text, :string)
    end
  end

  defmodule Entry do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "logbook" do
      field(:title, :string)
      body(:message)
      collection(:notes, GitStore.MoveTest.Note)
      collection(:photos, GitStore.Media, lfs_threshold: 64)
    end
  end

  defmodule Other do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "others" do
      field(:name, :string)
    end
  end

  defmodule Ship do
    use GitStore.Schema

    repo "ship" do
      collection(:logbook, GitStore.MoveTest.Entry)
      collection(:archive, GitStore.MoveTest.Entry, dir: "archive/logbook")
      collection(:others, GitStore.MoveTest.Other)
    end
  end

  @moduletag :tmp_dir

  @big :binary.copy("x", 100)

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "repos")
    start_supervised!({Repo, path: root, flat: true})

    entry =
      %Entry{id: "e1", title: "Rudder", message: "Hit a rock."}
      |> GitStore.Schema.cast_parent(:logbook, Ship)
      |> Repo.insert!(prefix: "s")

    %Note{id: "n1", text: "No leak."}
    |> GitStore.Schema.cast_parent(:notes, entry)
    |> Repo.insert!(prefix: "s")

    small = Path.join(dir, "small.jpg")
    File.write!(small, "jpeg")
    big = Path.join(dir, "big.jpg")
    File.write!(big, @big)
    {:ok, _} = Media.put(Repo, entry, :photos, "small.jpg", small)
    {:ok, %Media{lfs: %{oid: oid}}} = Media.put(Repo, entry, :photos, "big.jpg", big)

    %{root: root, ship: Path.join(root, "s"), entry: entry, oid: oid, dir: dir}
  end

  defp git(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    output
  end

  defp commits(dir),
    do: dir |> git(["rev-list", "--count", "HEAD"]) |> String.trim() |> String.to_integer()

  defp clean?(dir), do: git(dir, ["status", "--porcelain"]) == ""

  defp files(dir) do
    dir
    |> Path.join("**")
    |> Path.wildcard()
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, dir))
    |> Enum.sort()
  end

  defp contents(dir), do: Map.new(files(dir), &{&1, File.read!(Path.join(dir, &1))})

  # The paths of `files` with `from` replaced by `to`.
  defp moved(contents, from, to),
    do: Map.new(contents, fn {path, data} -> {String.replace_prefix(path, from, to), data} end)

  describe "to another collection" do
    test "moves the document and its collections, in one commit, and back", ctx do
      before = contents(ctx.ship)
      count = commits(ctx.ship)

      assert {:ok, %Entry{id: "e1", title: "Rudder", message: "Hit a rock."} = archived} =
               GitStore.move(Repo, ctx.entry, {:collection, Ship, :archive})

      assert Ecto.get_meta(archived, :source) == "archive/logbook"
      assert Ecto.get_meta(archived, :prefix) == "s"
      assert commits(ctx.ship) == count + 1
      assert clean?(ctx.ship)
      assert contents(ctx.ship) == moved(before, "logbook/", "archive/logbook/")

      assert {:ok, []} = GitStore.load(Repo, Ship, :logbook, prefix: "s")
      assert {:ok, [%Entry{id: "e1"}]} = GitStore.load(Repo, Ship, :archive, prefix: "s")
      assert {:ok, [%Note{text: "No leak."}]} = GitStore.load(Repo, archived, :notes)

      assert {:ok, [%Media{path: "big.jpg", lfs: %{oid: oid}}, %Media{path: "small.jpg"}]} =
               Media.list(Repo, archived, :photos)

      assert oid == ctx.oid

      assert {:ok, back} = GitStore.move(Repo, archived, {:collection, Ship, :logbook})
      assert Ecto.get_meta(back, :source) == "logbook"
      assert commits(ctx.ship) == count + 2
      assert clean?(ctx.ship)
      assert contents(ctx.ship) == before
    end

    test "git sees renames, which log --follow follows", ctx do
      {:ok, _} = GitStore.move(Repo, ctx.entry, {:collection, Ship, :archive})

      status = git(ctx.ship, ["show", "--name-status", "-M", "--format=", "HEAD"])
      assert status =~ ~r/^R\d+\tlogbook\/e1\.md\tarchive\/logbook\/e1\.md$/m

      assert status =~
               ~r/^R\d+\tlogbook\/e1\/notes\/n1\.md\tarchive\/logbook\/e1\/notes\/n1\.md$/m

      log = git(ctx.ship, ["log", "--follow", "--format=%s", "--", "archive/logbook/e1.md"])
      assert length(String.split(log, "\n", trim: true)) == 2
    end

    test "onto an existing target: :exists, or replaced with replace: true", ctx do
      %Entry{id: "e1", title: "Archived earlier"}
      |> GitStore.Schema.cast_parent(:archive, Ship)
      |> Repo.insert!(prefix: "s")

      stale = Path.join(ctx.ship, "archive/logbook/e1/notes/stale.md")
      File.mkdir_p!(Path.dirname(stale))
      File.write!(stale, "---\nid: stale\n---\n")
      before = contents(ctx.ship)
      count = commits(ctx.ship)

      assert {:error, :exists} = GitStore.move(Repo, ctx.entry, {:collection, Ship, :archive})
      assert contents(ctx.ship) == before
      assert commits(ctx.ship) == count

      assert {:ok, %Entry{title: "Rudder"} = archived} =
               GitStore.move(Repo, ctx.entry, {:collection, Ship, :archive}, replace: true)

      refute File.exists?(stale)
      assert {:ok, [%Note{id: "n1"}]} = GitStore.load(Repo, archived, :notes)
      assert {:ok, []} = GitStore.load(Repo, Ship, :logbook, prefix: "s")
    end

    test "a document that is not there is :enoent", ctx do
      assert {:error, :enoent} =
               GitStore.move(Repo, %{ctx.entry | id: "gone"}, {:collection, Ship, :archive})
    end

    test "in a transaction rolled back, nothing moved", ctx do
      before = contents(ctx.ship)
      count = commits(ctx.ship)

      assert {:error, :undo} =
               Repo.transaction(fn ->
                 {:ok, _} = GitStore.move(Repo, ctx.entry, {:collection, Ship, :archive})
                 Repo.rollback(:undo)
               end)

      assert contents(ctx.ship) == before
      assert commits(ctx.ship) == count
      assert clean?(ctx.ship)
    end

    test "a collection of another schema, or a singleton, raises", ctx do
      assert_raise ArgumentError, ~r/collection of .*Other/, fn ->
        GitStore.move(Repo, ctx.entry, {:collection, Ship, :others})
      end

      # Not a valid target by its type: passed at runtime, past the type checker.
      target = Enum.random([:archive])

      assert_raise ArgumentError, ~r/invalid move target/, fn ->
        GitStore.move(Repo, ctx.entry, target)
      end
    end
  end

  describe "to another repository" do
    test "the same path there; LFS objects copied to its cache, pending", ctx do
      before = contents(ctx.ship)
      target = Path.join(ctx.root, "t")

      assert {:ok, %Entry{title: "Rudder"} = moved} =
               GitStore.move(Repo, ctx.entry, {:prefix, "t"})

      assert Ecto.get_meta(moved, :prefix) == "t"
      assert Ecto.get_meta(moved, :source) == "logbook"

      assert contents(target) == before
      assert files(ctx.ship) == []
      assert clean?(ctx.ship) and clean?(target)
      assert commits(target) == 1

      assert File.regular?(LFS.cache_path(target, ctx.oid))
      assert ctx.oid in LFS.pending(target)

      assert {:ok, [%Media{path: "big.jpg"} = big, %Media{path: "small.jpg"}]} =
               Media.list(Repo, moved, :photos)

      assert File.read!(big.full_path) == @big
      assert {:ok, [%Note{}]} = GitStore.load(Repo, moved, :notes)
    end

    test "into a collection of a document of another repository", ctx do
      other =
        %Entry{id: "host", title: "Host"}
        |> GitStore.Schema.cast_parent(:logbook, Ship)
        |> Repo.insert!(prefix: "t")

      note =
        Repo.insert!(
          %Note{id: "n2", text: "Move me"} |> GitStore.Schema.cast_parent(:notes, ctx.entry),
          prefix: "s"
        )

      assert {:ok, %Note{text: "Move me"} = moved} =
               GitStore.move(Repo, note, {:collection, other, :notes})

      assert Ecto.get_meta(moved, :prefix) == "t"
      assert Ecto.get_meta(moved, :source) == "logbook/host/notes"
    end

    test "an LFS object not cached is refused, naming it, and nothing is written", ctx do
      File.rm!(LFS.cache_path(ctx.ship, ctx.oid))
      before = contents(ctx.ship)

      assert {:error, {:not_cached, ["logbook/e1/photos/big.jpg"]}} =
               GitStore.move(Repo, ctx.entry, {:prefix, "t"})

      assert contents(ctx.ship) == before
      refute File.exists?(Path.join(ctx.root, "t"))
    end

    test "when the source's commit fails, the target keeps the document: nothing is lost", ctx do
      "ref: refs/heads/" <> branch =
        ctx.ship |> Path.join(".git/HEAD") |> File.read!() |> String.trim()

      File.write!(Path.join(ctx.ship, ".git/refs/heads/#{branch}.lock"), "")
      before = contents(ctx.ship)
      target = Path.join(ctx.root, "t")

      assert_raise RuntimeError, ~r/git commit failed/, fn ->
        GitStore.move(Repo, ctx.entry, {:prefix, "t"})
      end

      # The target was written first, so committed first.
      assert contents(target) == before
      assert commits(target) == 1
      assert clean?(target)

      # The source is restored to HEAD.
      assert contents(ctx.ship) == before
    end

    test "with replace: true, the target is still written first", ctx do
      Repo.insert!(%Other{id: "o", name: "keep"} |> GitStore.Schema.cast_parent(:others, Ship),
        prefix: "t"
      )

      %Entry{id: "e1", title: "Old copy"}
      |> GitStore.Schema.cast_parent(:logbook, Ship)
      |> Repo.insert!(prefix: "t")

      "ref: refs/heads/" <> branch =
        ctx.ship |> Path.join(".git/HEAD") |> File.read!() |> String.trim()

      File.write!(Path.join(ctx.ship, ".git/refs/heads/#{branch}.lock"), "")

      assert_raise RuntimeError, ~r/git commit failed/, fn ->
        GitStore.move(Repo, ctx.entry, {:prefix, "t"}, replace: true)
      end

      assert {:ok, [%Entry{title: "Rudder"}]} = GitStore.load(Repo, Ship, :logbook, prefix: "t")
      assert {:ok, [%Entry{title: "Rudder"}]} = GitStore.load(Repo, Ship, :logbook, prefix: "s")
    end

    test "in a transaction rolled back, both repositories are as they were", ctx do
      Repo.insert!(%Other{id: "o", name: "keep"} |> GitStore.Schema.cast_parent(:others, Ship),
        prefix: "t"
      )

      target = Path.join(ctx.root, "t")
      {ship_before, target_before} = {contents(ctx.ship), contents(target)}

      assert {:error, :undo} =
               Repo.transaction(fn ->
                 {:ok, _} = GitStore.move(Repo, ctx.entry, {:prefix, "t"})
                 Repo.rollback(:undo)
               end)

      assert contents(ctx.ship) == ship_before
      assert contents(target) == target_before
      assert clean?(ctx.ship) and clean?(target)
    end
  end
end
