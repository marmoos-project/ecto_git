defmodule GitStore.AdapterPrefixTest do
  use ExUnit.Case, async: true

  import Ecto.Changeset, only: [change: 2]

  alias GitStore.Adapter

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule RootRepo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule Trip do
    use GitStore.Schema

    @primary_key :singleton
    document "meta" do
      field(:title, :string)
    end
  end

  defmodule Voyage do
    use GitStore.Schema

    repo "voyage" do
      document(:meta, Trip)
      collection(:notes, GitStore.AdapterPrefixTest.Note)
    end
  end

  defmodule Note do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "notes" do
      field(:title, :string)
    end
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "repos")
    start_supervised!({Repo, path: root, flat: true})
    %{root: root}
  end

  defp subjects(dir) do
    case System.cmd("git", ["-C", dir, "log", "--format=%s"], stderr_to_stdout: true) do
      {output, 0} -> String.split(output, "\n", trim: true)
      {_unborn, _} -> []
    end
  end

  defp clean?(dir) do
    {output, 0} = System.cmd("git", ["-C", dir, "status", "--porcelain"])
    output == ""
  end

  defp note(id, title \\ "Note"), do: %Note{id: id, title: title}

  # Makes the next commit of the repository `dir` fail: its branch is locked.
  defp lock!(dir) do
    "ref: refs/heads/" <> branch = dir |> Path.join(".git/HEAD") |> File.read!() |> String.trim()
    File.write!(Path.join(dir, ".git/refs/heads/#{branch}.lock"), "")
  end

  # Runs `fun` in a transaction whose commits fail at the locked repository.
  defp failing(fun) do
    assert_raise RuntimeError, ~r/git commit failed/, fn -> Repo.transaction(fun) end
  end

  describe "a repository whose directory was removed" do
    test "is created again by the next insert", %{root: root} do
      dir = Path.join(root, "a")
      {:ok, _note} = Repo.insert(note("before"), prefix: "a")
      File.rm_rf!(dir)

      assert {:ok, _note} = Repo.insert(note("after"), prefix: "a")
      assert subjects(dir) == ["insert notes/after.md"]
      assert File.read!(Path.join(dir, ".git/HEAD")) == "ref: refs/heads/master\n"
      assert clean?(dir)
    end

    # The repo's own process watches egit's, and opens it again too.
    test "at the root too", %{tmp_dir: tmp} do
      dir = Path.join(tmp, "alone")
      start_supervised!({RootRepo, path: dir, initial_branch: "main"})

      for id <- ~w(a b c) do
        {:ok, _note} = RootRepo.insert(note(id))
        assert subjects(dir) == ["insert notes/#{id}.md"]
        assert File.read!(Path.join(dir, ".git/HEAD")) == "ref: refs/heads/main\n"
        assert clean?(dir)
        File.rm_rf!(dir)
      end
    end
  end

  describe "flat root" do
    test "is a plain directory", %{root: root} do
      assert File.dir?(root)
      refute File.exists?(Path.join(root, ".git"))
    end

    test "a write without a prefix raises" do
      assert_raise ArgumentError, ~r/a prefix is required/, fn -> Repo.insert(note("n")) end
    end

    test "storage_up and storage_status", %{tmp_dir: dir} do
      path = Path.join(dir, "other")
      assert :down = Adapter.storage_status(path: path, flat: true)
      assert :ok = Adapter.storage_up(path: path, flat: true)
      assert {:error, :already_up} = Adapter.storage_up(path: path, flat: true)
      assert :up = Adapter.storage_status(path: path, flat: true)
      refute File.exists?(Path.join(path, ".git"))
    end
  end

  describe "prefix" do
    test "selects the repository, created on the first insert", %{root: root} do
      inserted = Repo.insert!(note("n1"), prefix: "a")

      assert Ecto.get_meta(inserted, :prefix) == "a"
      assert File.regular?(Path.join(root, "a/notes/n1.md"))
      assert subjects(Path.join(root, "a")) == ["insert notes/n1.md"]
      assert clean?(Path.join(root, "a"))
    end

    test "the same id in two repositories does not conflict", %{root: root} do
      Repo.insert!(note("n1"), prefix: "a")
      Repo.insert!(note("n1"), prefix: "b")

      assert subjects(Path.join(root, "a")) == ["insert notes/n1.md"]
      assert subjects(Path.join(root, "b")) == ["insert notes/n1.md"]
    end

    test "update and delete use the struct's prefix", %{root: root} do
      inserted = Repo.insert!(note("n1"), prefix: "a")

      updated = Repo.update!(change(inserted, title: "Two"))
      assert Ecto.get_meta(updated, :prefix) == "a"
      assert File.read!(Path.join(root, "a/notes/n1.md")) =~ "title: Two"

      Repo.delete!(updated)
      refute File.exists?(Path.join(root, "a/notes/n1.md"))

      assert subjects(Path.join(root, "a")) ==
               ["delete notes/n1.md", "update notes/n1.md", "insert notes/n1.md"]
    end

    test "a linked worktree is a repository: written on its branch, the main checkout untouched",
         %{root: root} do
      Repo.insert!(note("n1"), prefix: "a")
      main = Path.join(root, "a")
      {_out, 0} = System.cmd("git", ["-C", main, "branch", "draft"])

      # The worktree, under the flat root as a repository of its own.
      worktree = Path.join(root, "a_draft")
      {_out, 0} = System.cmd("git", ["-C", main, "worktree", "add", "--quiet", worktree, "draft"])
      assert File.regular?(Path.join(worktree, ".git"))

      assert {:ok, %Note{title: "Note"} = n1} =
               GitStore.read(Repo, Note, "notes/n1.md", prefix: "a_draft")

      Repo.insert!(note("n2"), prefix: "a_draft")
      Repo.update!(change(n1, title: "Two"))

      assert subjects(worktree) == [
               "update notes/n1.md",
               "insert notes/n2.md",
               "insert notes/n1.md"
             ]

      assert clean?(worktree)

      {log, 0} = System.cmd("git", ["-C", main, "log", "--format=%s", "draft"])
      assert String.split(log, "\n", trim: true) |> length() == 3
      assert subjects(main) == ["insert notes/n1.md"]
      assert clean?(main)
      refute File.exists?(Path.join(main, "notes/n2.md"))
    end

    test "an invalid prefix raises" do
      for prefix <- ["", "a/b", "../a", "/a", "/", "a/", ".", "..", ".git", "a\0", :a] do
        assert_raise ArgumentError, ~r/invalid prefix/, fn ->
          Repo.insert(note("n"), prefix: prefix)
        end
      end
    end

    test "without a flat root, selects a repository under it", %{tmp_dir: dir} do
      root = Path.join(dir, "root")
      start_supervised!({RootRepo, path: root})

      RootRepo.insert!(note("n1"))
      RootRepo.insert!(note("n2"), prefix: "a")

      assert subjects(root) == ["insert notes/n1.md"]
      assert subjects(Path.join(root, "a")) == ["insert notes/n2.md"]
    end
  end

  describe "transaction" do
    test "commits each repository it wrote to", %{root: root} do
      assert {:ok, :done} =
               Repo.transaction(
                 fn ->
                   Repo.insert!(note("n1"), prefix: "a")
                   Repo.insert!(note("n2"), prefix: "b")
                   Repo.insert!(note("n3"), prefix: "a")
                   :done
                 end,
                 message: "Both"
               )

      assert subjects(Path.join(root, "a")) == ["Both"]
      assert subjects(Path.join(root, "b")) == ["Both"]
      assert clean?(Path.join(root, "a"))
      assert clean?(Path.join(root, "b"))
    end

    test "commits in the order it first wrote to each repository", %{root: root} do
      for prefix <- ~w(a b c), do: Repo.insert!(note("old"), prefix: prefix)
      lock!(Path.join(root, "a"))

      # Sorted, a would come first; written to first, b does.
      failing(fn ->
        Repo.insert!(note("n1"), prefix: "b")
        Repo.insert!(note("n2"), prefix: "a")
        Repo.insert!(note("n3"), prefix: "c")
        Repo.insert!(note("n4"), prefix: "b")
      end)

      assert [_both, "insert notes/old.md"] = subjects(Path.join(root, "b"))

      assert File.exists?(Path.join(root, "b/notes/n4.md"))

      for prefix <- ~w(a c) do
        assert subjects(Path.join(root, prefix)) == ["insert notes/old.md"]

        assert Path.wildcard(Path.join(root, "#{prefix}/notes/*.md")) == [
                 Path.join(root, "#{prefix}/notes/old.md")
               ]
      end

      assert clean?(Path.join(root, "b")) and clean?(Path.join(root, "c"))
    end

    test "the order holds beyond 32 repositories", %{root: root} do
      # Written in reverse of their sorted order.
      prefixes = for i <- 40..1//-1, do: "r#{String.pad_leading("#{i}", 2, "0")}"
      for prefix <- prefixes, do: Repo.insert!(note("old"), prefix: prefix)
      [first, second | rest] = prefixes
      lock!(Path.join(root, second))

      failing(fn -> for prefix <- prefixes, do: Repo.insert!(note("new"), prefix: prefix) end)

      assert File.exists?(Path.join(root, "#{first}/notes/new.md"))
      assert length(subjects(Path.join(root, first))) == 2

      for prefix <- [second | rest] do
        refute File.exists?(Path.join(root, "#{prefix}/notes/new.md")), prefix
        assert subjects(Path.join(root, prefix)) == ["insert notes/old.md"], prefix
      end
    end

    test "a nested transaction's writes count in the outer one's order", %{root: root} do
      for prefix <- ~w(a b c), do: Repo.insert!(note("old"), prefix: prefix)
      lock!(Path.join(root, "c"))

      failing(fn ->
        Repo.insert!(note("n1"), prefix: "b")
        {:ok, _} = Repo.transaction(fn -> Repo.insert!(note("n2"), prefix: "a") end)
        Repo.insert!(note("n3"), prefix: "c")
      end)

      assert File.exists?(Path.join(root, "b/notes/n1.md"))
      assert File.exists?(Path.join(root, "a/notes/n2.md"))
      refute File.exists?(Path.join(root, "c/notes/n3.md"))
      assert clean?(Path.join(root, "a")) and clean?(Path.join(root, "b"))
    end

    test "a rollback restores each repository", %{root: root} do
      Repo.insert!(note("n1", "One"), prefix: "a")

      assert {:error, :undo} =
               Repo.transaction(fn ->
                 Repo.update!(change(Repo.insert!(note("n2"), prefix: "b"), title: "Two"))

                 note("n1", "One")
                 |> Ecto.put_meta(prefix: "a", state: :loaded)
                 |> change(title: "Changed")
                 |> Repo.update!()

                 Repo.rollback(:undo)
               end)

      assert File.read!(Path.join(root, "a/notes/n1.md")) =~ "title: One"
      refute File.exists?(Path.join(root, "b/notes/n2.md"))
      assert subjects(Path.join(root, "a")) == ["insert notes/n1.md"]
      assert subjects(Path.join(root, "b")) == []
      assert clean?(Path.join(root, "a"))
      assert clean?(Path.join(root, "b"))
    end
  end

  describe "GitStore" do
    setup do
      Repo.insert!(%Trip{title: "Trip"}, prefix: "a")
      Repo.insert!(note("n1"), prefix: "a")
      Repo.insert!(note("n2"), prefix: "b")
      :ok
    end

    test "read/4 reads from the prefix's repository, and keeps the prefix" do
      assert {:ok, %Trip{title: "Trip"} = trip} =
               GitStore.read(Repo, Trip, "meta.md", prefix: "a")

      assert Ecto.get_meta(trip, :prefix) == "a"
      assert {:error, :enoent} = GitStore.read(Repo, Trip, "meta.md", prefix: "b")
    end

    test "get/4 reads a repo's document from the prefix's repository" do
      assert {:ok, %Trip{title: "Trip"} = trip} = GitStore.get(Repo, Voyage, :meta, prefix: "a")
      assert Ecto.get_meta(trip, :prefix) == "a"
      assert {:error, :enoent} = GitStore.get(Repo, Voyage, :meta, prefix: "b")
    end

    test "load/4 reads a repo's collection from the prefix's repository" do
      assert {:ok, [%Note{id: "n1"} = n1]} = GitStore.load(Repo, Voyage, :notes, prefix: "a")
      assert Ecto.get_meta(n1, :prefix) == "a"
      assert {:ok, [%Note{id: "n2"}]} = GitStore.load(Repo, Voyage, :notes, prefix: "b")
    end

    test "write/2 writes to the struct's repository", %{root: root} do
      assert {:ok, "notes/n3.md"} =
               GitStore.write(Repo, Ecto.put_meta(note("n3"), prefix: "b"))

      assert File.regular?(Path.join(root, "b/notes/n3.md"))
    end
  end
end
