defmodule GitStore.PathKeyTest do
  use ExUnit.Case, async: true

  alias GitStore.Schema

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule Board do
    use GitStore.Schema

    @primary_key {:path, :string, autogenerate: false}
    schema "boards" do
      field(:title, :string)
      has_many(:posts, GitStore.PathKeyTest.Post, layout: :dir, path_key: :posts_path)
    end

    def posts_path(pk), do: "#{pk[:path]}_posts"
  end

  defmodule Post do
    use GitStore.Schema

    @primary_key {:path, :string, autogenerate: false}
    schema "posts" do
      belongs_to(:board, Board, layout: :dir)
      field(:text, :string)
    end
  end

  defmodule Card do
    use GitStore.Schema

    @primary_key {:path, :string, autogenerate: false}
    schema "cards" do
      field(:status, :string)

      has_many(:comments, GitStore.PathKeyTest.Comment,
        layout: :dir,
        path_key: :comments_path
      )

      has_many(:notes, GitStore.PathKeyTest.Comment, layout: :dir)
    end

    def comments_path(pk), do: "#{pk[:path]}_comments"
  end

  defmodule Comment do
    use GitStore.Schema

    schema "comments" do
      belongs_to(:card, Card, layout: :dir)
      field(:text, :string)
    end
  end

  # A path_key relation of a document in a directory field.
  defmodule Nested do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    schema "nested" do
      belongs_to(:card, Card, layout: :dir)
      has_many(:items, Comment, layout: :dir, path_key: :items_path)
    end

    def items_path(pk), do: "#{pk[:id]}_items"
  end

  defmodule Root do
    use GitStore.Schema

    @primary_key {:path, "meta"}
    schema "/" do
      has_many(:things, Comment, layout: :dir, path_key: :things_path)
      has_many(:others, Comment, layout: :dir, path: "a/b")
    end

    def things_path(pk), do: "#{pk[:path]}_things"
  end

  # Returns whatever its primary key holds.
  defmodule Unsafe do
    use GitStore.Schema

    @primary_key {:path, :string, autogenerate: false}
    schema "unsafe" do
      has_many(:items, Comment, layout: :dir, path_key: :items_path)
    end

    def items_path(pk) do
      case pk[:path] do
        "nil" -> nil
        path -> path
      end
    end
  end

  describe "has_many/3 with :path_key" do
    test "is in the relations, without a path" do
      assert %{
               comments: %{cardinality: :many, layout: :dir, path: nil, path_key: :comments_path},
               notes: %{path: "notes", path_key: nil}
             } = Schema.relations(Card)

      assert %{card: %{path_key: nil}} = Schema.relations(Comment)
    end

    test "is exclusive with :path" do
      assert_raise ArgumentError, ~r/takes :path or :path_key, not both/, fn ->
        defmodule Both do
          use GitStore.Schema

          schema "both" do
            has_many(:a, Comment, layout: :dir, path: "a", path_key: :a_path)
          end
        end
      end
    end

    test "is refused on belongs_to and on layout: :submodule" do
      assert_raise ArgumentError, ~r/does not take \[:path_key\]/, fn ->
        defmodule OnBelongsTo do
          use GitStore.Schema

          schema "x" do
            belongs_to(:card, Card, layout: :dir, path_key: :p)
          end
        end
      end

      assert_raise ArgumentError, ~r/does not take \[:path_key\]/, fn ->
        defmodule OnSubmodule do
          use GitStore.Schema

          @primary_key {:path, "meta"}
          schema "/" do
            has_many(:cards, Card, layout: :submodule, path_key: :p)
          end
        end
      end
    end

    test "needs a function name" do
      assert_raise ArgumentError, ~r/:path_key needs a function name/, fn ->
        defmodule NotAName do
          use GitStore.Schema

          schema "x" do
            has_many(:a, Comment, layout: :dir, path_key: "a")
          end
        end
      end
    end

    test "needs the function to be defined" do
      assert_raise ArgumentError, ~r/needs a public function missing_path\/1/, fn ->
        defmodule Missing do
          use GitStore.Schema

          schema "x" do
            has_many(:a, Comment, layout: :dir, path_key: :missing_path)
          end
        end
      end
    end

    test "paths overlap is not checked" do
      defmodule Overlap do
        use GitStore.Schema

        schema "x" do
          has_many(:a, Comment, layout: :dir, path_key: :a_path)
          has_many(:b, Comment, layout: :dir, path_key: :a_path)
        end

        def a_path(_pk), do: "a"
      end

      assert %{a: %{path_key: :a_path}, b: %{path_key: :a_path}} = Schema.relations(Overlap)
    end
  end

  describe "relation_dir/2" do
    test "a :path_key relation follows the primary key, under the source" do
      assert Schema.relation_dir(%Card{path: "doing/42"}, :comments) ==
               {:ok, "cards/doing/42_comments"}

      assert Schema.relation_dir(%Card{path: "done/42"}, :comments) ==
               {:ok, "cards/done/42_comments"}
    end

    test "under the directory field, if any" do
      assert Schema.relation_dir(%Nested{id: "7", dir: "cards/doing/42_nested"}, :items) ==
               {:ok, "cards/doing/42_nested/7_items"}

      assert Schema.relation_dir(%Nested{id: "7"}, :items) == {:ok, "nested/7_items"}
    end

    test "at the root" do
      assert Schema.relation_dir(%Root{}, :things) == {:ok, "meta_things"}
      assert Schema.relation_dir(%Root{}, :others) == {:ok, "a/b"}
    end

    test "a :path relation is in the document's directory" do
      assert Schema.relation_dir(%Card{path: "doing/42"}, :notes) == {:ok, "cards/doing/notes"}
      assert Schema.relation_dir(%Card{path: "42"}, :notes) == {:ok, "cards/notes"}
    end

    test "an unsafe directory" do
      for path <- ["../x", "a/../../x", "/etc", "", ".", "nil"] do
        assert Schema.relation_dir(%Unsafe{path: path}, :items) == {:error, :unsafe_path}, path
      end

      assert Schema.relation_dir(%Unsafe{path: "ok"}, :items) == {:ok, "unsafe/ok"}
    end

    test "raises on another relation" do
      assert_raise ArgumentError, ~r/has no relation :nope/, fn ->
        Schema.relation_dir(%Card{path: "x"}, :nope)
      end

      assert_raise ArgumentError, ~r/not a has_many relation with layout: :dir/, fn ->
        Schema.relation_dir(%Comment{}, :card)
      end
    end
  end

  describe "GitStore.load/4" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      start_supervised!({Repo, path: dir})
      %{dir: dir}
    end

    defp board(path) do
      board = Repo.insert!(%Board{path: path})

      fn texts ->
        {:ok, dir} = Schema.relation_dir(board, :posts)

        for {text, i} <- Enum.with_index(texts) do
          Repo.insert!(%Post{dir: dir, path: "#{i}", text: text})
        end

        board
      end
    end

    defp texts({:ok, posts}), do: Enum.map(posts, & &1.text)

    test "reads the documents in the path_key directory", %{dir: dir} do
      b42 = board("doing/42").(["a", "b"])
      b43 = board("doing/43").(["c"])
      b44 = board("doing/44").([])

      assert File.regular?(Path.join(dir, "boards/doing/42_posts/0.md"))
      assert texts(GitStore.load(Repo, b42, :posts)) == ["a", "b"]
      assert texts(GitStore.load(Repo, b43, :posts)) == ["c"]
      assert GitStore.load(Repo, b44, :posts) == {:ok, []}

      assert {:ok, [%Post{dir: "boards/doing/42_posts", path: "0"} | _]} =
               GitStore.load(Repo, b42, :posts, order: :asc)
    end

    test "an unsafe directory" do
      assert GitStore.load(Repo, %Board{path: "../x"}, :posts) == {:error, :unsafe_path}
    end

    test "needs a struct" do
      assert_raise ArgumentError, ~r/has a :path_key: loading it needs a struct/, fn ->
        GitStore.load(Repo, Board, :posts)
      end
    end

    test "the parent of a document in a path_key directory cannot be loaded" do
      board("doing/42").(["a"])
      {:ok, [post]} = GitStore.load(Repo, %Board{path: "doing/42"}, :posts)

      assert_raise ArgumentError, ~r/Board.posts has a :path_key/, fn ->
        GitStore.load(Repo, post, :board)
      end
    end
  end

  describe "update moves path_key directories" do
    @describetag :tmp_dir

    import Ecto.Changeset, only: [change: 2]

    setup %{tmp_dir: dir} do
      start_supervised!({Repo, path: dir})
      board = Repo.insert!(%Board{path: "doing/42", title: "B"})
      {:ok, posts} = Schema.relation_dir(board, :posts)

      for path <- ["0", "1", "sub/2"],
          do: Repo.insert!(%Post{dir: posts, path: path, text: path})

      %{dir: dir, board: board}
    end

    defp git(dir, args) do
      {output, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
      output
    end

    defp tree(dir), do: dir |> git(["ls-files"]) |> String.split("\n", trim: true)
    defp commits(dir), do: dir |> git(["rev-list", "--count", "HEAD"]) |> String.trim()

    @old [
      "boards/doing/42.md",
      "boards/doing/42_posts/0.md",
      "boards/doing/42_posts/1.md",
      "boards/doing/42_posts/sub/2.md"
    ]
    @new [
      "boards/done/42.md",
      "boards/done/42_posts/0.md",
      "boards/done/42_posts/1.md",
      "boards/done/42_posts/sub/2.md"
    ]

    test "with the primary key, in one commit, as renames", %{dir: dir, board: board} do
      count = commits(dir)
      board = Repo.update!(change(board, path: "done/42"))

      assert tree(dir) == @new
      assert String.to_integer(commits(dir)) == String.to_integer(count) + 1
      assert git(dir, ["status", "--porcelain"]) == ""
      refute File.exists?(Path.join(dir, "boards/doing"))

      renames = dir |> git(["show", "--name-status", "-M", "--format=", "HEAD"])

      assert renames =~
               ~r/^R100\tboards\/doing\/42_posts\/sub\/2.md\tboards\/done\/42_posts\/sub\/2.md$/m

      assert {:ok, posts} = GitStore.load(Repo, board, :posts)
      assert Enum.map(posts, & &1.text) == ["0", "1"]
    end

    test "other documents of the old directory stay", %{dir: dir, board: board} do
      Repo.insert!(%Board{path: "doing/43"})
      Repo.update!(change(board, path: "done/42"))

      assert "boards/doing/43.md" in tree(dir)
    end

    test "a rollback restores them", %{dir: dir, board: board} do
      assert {:error, :undo} =
               Repo.transaction(fn ->
                 Repo.update!(change(board, path: "done/42"))
                 Repo.rollback(:undo)
               end)

      assert tree(dir) == @old
      assert git(dir, ["status", "--porcelain"]) == ""
      refute File.exists?(Path.join(dir, "boards/done"))
      assert File.read!(Path.join(dir, "boards/doing/42_posts/sub/2.md")) =~ "text: sub/2"
    end

    test "a target holding files is a conflict, nothing written", %{dir: dir, board: board} do
      Repo.insert!(%Post{dir: "boards/done/42_posts", path: "x", text: "x"})
      count = commits(dir)

      assert_raise Ecto.ConstraintError, ~r/boards_posts_index/, fn ->
        Repo.update!(change(board, path: "done/42"))
      end

      assert tree(dir) == Enum.sort(@old ++ ["boards/done/42_posts/x.md"])
      assert commits(dir) == count
      assert git(dir, ["status", "--porcelain"]) == ""
    end

    test "an empty target directory is not a conflict", %{dir: dir, board: board} do
      File.mkdir_p!(Path.join(dir, "boards/done/42_posts/empty"))
      Repo.update!(change(board, path: "done/42"))
      assert tree(dir) == @new
    end

    test "nothing moves without a primary key change", %{dir: dir, board: board} do
      Repo.update!(change(board, title: "C"))
      assert tree(dir) == @old
    end

    test "a missing directory moves nothing", %{dir: dir} do
      board = Repo.insert!(%Board{path: "doing/7"})
      Repo.update!(change(board, path: "done/7"))

      assert "boards/done/7.md" in tree(dir)
      refute File.exists?(Path.join(dir, "boards/done/7_posts"))
    end

    test "delete does not cascade", %{dir: dir, board: board} do
      Repo.delete!(board)
      assert tree(dir) == tl(@old)
    end
  end
end
