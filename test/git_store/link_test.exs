defmodule GitStore.LinkTest do
  use ExUnit.Case, async: true

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule Boat do
    use GitStore.Schema

    @primary_key {:path, "meta"}
    schema "/" do
      field(:name, :string)
      has_many(:trips, GitStore.LinkTest.Trip, layout: :submodule, inverse: :boat)
    end
  end

  defmodule Trip do
    use GitStore.Schema

    @primary_key {:path, "meta"}
    schema "/" do
      field(:title, :string)
      belongs_to(:boat, Boat, layout: :submodule)
      has_many(:log, GitStore.LinkTest.Entry, layout: :dir)
    end
  end

  defmodule Entry do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    schema "log" do
      belongs_to(:trip, Trip, layout: :dir)
    end
  end

  # No inverse.
  defmodule Logbook do
    use GitStore.Schema

    @primary_key {:path, "meta"}
    schema "/" do
      belongs_to(:boat, Boat, layout: :submodule)
    end
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "repos")
    start_supervised!({Repo, path: root, flat: true})

    %{
      root: root,
      b: Repo.insert!(%Boat{name: "B"}, prefix: "b"),
      c: Repo.insert!(%Boat{name: "C"}, prefix: "c"),
      t: Repo.insert!(%Trip{title: "T"}, prefix: "t")
    }
  end

  defp git(root, id, args) do
    {output, 0} = System.cmd("git", ["-C", Path.join(root, id) | args], stderr_to_stdout: true)
    output
  end

  defp subjects(root, id),
    do: root |> git(id, ["log", "--format=%s"]) |> String.split("\n", trim: true)

  defp clean?(root, id), do: git(root, id, ["status", "--porcelain"]) == ""
  defp head(root, id), do: root |> git(id, ["rev-parse", "HEAD"]) |> String.trim()

  # The gitlinks in HEAD, by path.
  defp gitlinks(root, id) do
    for line <- root |> git(id, ["ls-tree", "-r", "HEAD"]) |> String.split("\n", trim: true),
        ["160000", "commit", sha, path] <- [String.split(line, ~r/\s+/, parts: 4)],
        into: %{},
        do: {path, sha}
  end

  defp gitmodule_urls(root, id) do
    case System.cmd("git", [
           "-C",
           Path.join(root, id),
           "config",
           "--file",
           ".gitmodules",
           "--get-regexp",
           "url"
         ]) do
      {output, 0} ->
        for line <- String.split(output, "\n", trim: true), into: %{} do
          [key, url] = String.split(line, " ", parts: 2)
          {key |> String.trim_leading("submodule.") |> String.trim_trailing(".url"), url}
        end

      {"", 1} ->
        %{}
    end
  end

  describe "link/5" do
    test "links both sides, as submodules not checked out", %{root: root, b: b, t: t} do
      # Each gitlink records the other side's HEAD before the link.
      {b_head, t_head} = {head(root, "b"), head(root, "t")}
      assert :ok = GitStore.link(Repo, t, :boat, b)

      assert gitlinks(root, "t") == %{"boat" => b_head}
      assert gitmodule_urls(root, "t") == %{"boat" => "../b"}
      assert File.ls!(Path.join(root, "t/boat")) == []
      assert subjects(root, "t") == ["link boat to b", "insert meta.md"]

      assert gitlinks(root, "b") == %{"trips/t" => t_head}
      assert gitmodule_urls(root, "b") == %{"trips/t" => "../t"}
      assert subjects(root, "b") == ["link trips/t to t", "insert meta.md"]

      assert clean?(root, "t") and clean?(root, "b")
      assert git(root, "t", ["submodule", "status"]) =~ ~r/^-[0-9a-f]{40} boat$/m

      assert {:ok, %Boat{name: "B"}} = GitStore.load(Repo, t, :boat)
      assert {:ok, [%Trip{title: "T"}]} = GitStore.load(Repo, b, :trips)
    end

    test "from the has_many side", %{root: root, b: b, t: t} do
      assert :ok = GitStore.link(Repo, b, :trips, t)

      assert Map.keys(gitlinks(root, "t")) == ["boat"]
      assert Map.keys(gitlinks(root, "b")) == ["trips/t"]
    end

    test "a belongs_to already linked moves, with its inverse", %{root: root, b: b, c: c, t: t} do
      :ok = GitStore.link(Repo, t, :boat, b)
      c_head = head(root, "c")
      assert :ok = GitStore.link(Repo, t, :boat, c)

      assert gitlinks(root, "t") == %{"boat" => c_head}
      assert gitmodule_urls(root, "t") == %{"boat" => "../c"}
      assert gitlinks(root, "b") == %{}
      refute File.exists?(Path.join(root, "b/.gitmodules"))
      refute File.exists?(Path.join(root, "b/trips"))
      assert Map.keys(gitlinks(root, "c")) == ["trips/t"]
      assert Enum.all?(["b", "c", "t"], &clean?(root, &1))
    end

    test "from the has_many side, the target's belongs_to moves", %{root: root, b: b, c: c, t: t} do
      :ok = GitStore.link(Repo, t, :boat, b)
      assert :ok = GitStore.link(Repo, c, :trips, t)

      assert gitmodule_urls(root, "t") == %{"boat" => "../c"}
      assert gitlinks(root, "b") == %{}
      assert Map.keys(gitlinks(root, "c")) == ["trips/t"]
    end

    test "linking again does nothing", %{root: root, b: b, t: t} do
      :ok = GitStore.link(Repo, t, :boat, b)
      assert :ok = GitStore.link(Repo, b, :trips, t)

      assert length(subjects(root, "t")) == 2
      assert length(subjects(root, "b")) == 2
    end

    test "without an inverse, links one side", %{root: root, b: b} do
      logbook = Repo.insert!(%Logbook{}, prefix: "l")
      assert :ok = GitStore.link(Repo, logbook, :boat, b)

      assert Map.keys(gitlinks(root, "l")) == ["boat"]
      assert gitlinks(root, "b") == %{}
    end

    test "with :message", %{root: root, b: b, t: t} do
      assert :ok = GitStore.link(Repo, t, :boat, b, message: "Sail")
      assert hd(subjects(root, "t")) == "Sail"
      assert hd(subjects(root, "b")) == "Sail"
    end

    test "a repository not fetched is an error", %{root: root, t: t} do
      gone = Ecto.put_meta(%Boat{}, prefix: "gone")
      assert {:error, {:not_fetched, "gone"}} = GitStore.link(Repo, t, :boat, gone)
      assert subjects(root, "t") == ["insert meta.md"]
    end

    test "invalid arguments raise", %{b: b, t: t} do
      assert_raise ArgumentError, ~r/not a :submodule relation/, fn ->
        GitStore.link(Repo, t, :log, Ecto.put_meta(%Entry{id: "e"}, prefix: "t"))
      end

      assert_raise ArgumentError, ~r/expected a .*Boat/, fn ->
        GitStore.link(Repo, t, :boat, t)
      end

      assert_raise ArgumentError, ~r/has no prefix/, fn ->
        GitStore.link(Repo, t, :boat, %Boat{})
      end

      assert_raise ArgumentError, ~r/cannot link b to itself/, fn ->
        GitStore.link(Repo, b, :trips, Ecto.put_meta(%Trip{}, prefix: "b"))
      end
    end
  end

  describe "unlink/5" do
    setup %{b: b, t: t} do
      :ok = GitStore.link(Repo, t, :boat, b)
      :ok
    end

    test "a belongs_to, with its inverse", %{root: root, t: t} do
      assert :ok = GitStore.unlink(Repo, t, :boat)

      assert gitlinks(root, "t") == %{}
      assert gitlinks(root, "b") == %{}
      refute File.exists?(Path.join(root, "t/.gitmodules"))
      refute File.exists?(Path.join(root, "t/boat"))
      assert hd(subjects(root, "t")) == "unlink boat"
      assert hd(subjects(root, "b")) == "unlink trips/t"
      assert clean?(root, "t") and clean?(root, "b")
      assert {:ok, nil} = GitStore.load(Repo, t, :boat)
    end

    test "a has_many needs its target", %{root: root, b: b, t: t} do
      assert_raise ArgumentError, ~r/needs a target/, fn -> GitStore.unlink(Repo, b, :trips) end

      assert :ok = GitStore.unlink(Repo, b, :trips, t)
      assert gitlinks(root, "t") == %{}
      assert gitlinks(root, "b") == %{}
    end

    test "what is not linked", %{root: root, c: c, t: t} do
      assert :ok = GitStore.unlink(Repo, c, :trips, t)
      assert :ok = GitStore.unlink(Repo, t, :boat, c)
      assert subjects(root, "c") == ["insert meta.md"]
      assert length(subjects(root, "t")) == 2
    end

    test "an inverse side not fetched is left alone", %{root: root, t: t} do
      File.rm_rf!(Path.join(root, "b"))

      assert :ok = GitStore.unlink(Repo, t, :boat)
      assert gitlinks(root, "t") == %{}
    end
  end

  describe "in a transaction" do
    test "a rollback restores both sides", %{root: root, b: b, c: c, t: t} do
      :ok = GitStore.link(Repo, t, :boat, b)
      before = for id <- ["b", "c", "t"], do: {gitlinks(root, id), subjects(root, id)}

      assert {:error, :undo} =
               Repo.transaction(fn ->
                 :ok = GitStore.link(Repo, t, :boat, c)
                 :ok = GitStore.unlink(Repo, t, :boat)
                 :ok = GitStore.link(Repo, c, :trips, t)
                 Repo.rollback(:undo)
               end)

      assert before == for(id <- ["b", "c", "t"], do: {gitlinks(root, id), subjects(root, id)})
      assert gitmodule_urls(root, "t") == %{"boat" => "../b"}
      assert File.dir?(Path.join(root, "t/boat"))
      refute File.exists?(Path.join(root, "c/trips"))
      assert Enum.all?(["b", "c", "t"], &clean?(root, &1))
    end

    test "commits once per repository", %{root: root, b: b, c: c, t: t} do
      {:ok, :ok} =
        Repo.transaction(
          fn ->
            :ok = GitStore.link(Repo, t, :boat, b)
            :ok = GitStore.link(Repo, t, :boat, c)
          end,
          message: "Move"
        )

      assert subjects(root, "t") == ["Move", "insert meta.md"]
      assert subjects(root, "c") == ["Move", "insert meta.md"]
      assert gitlinks(root, "b") == %{}
      assert Enum.all?(["b", "c", "t"], &clean?(root, &1))
    end
  end
end
