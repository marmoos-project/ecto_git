defmodule GitStoreTest do
  use ExUnit.Case, async: true

  alias GitStore.Schema
  alias GitStore.Test.LogEntry

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule Note do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "notes" do
      field(:title, :string)
      field(:at, :utc_datetime)
      body(:body)
    end
  end

  defmodule Untitled do
    use GitStore.Schema

    @primary_key {:id, :string, autogenerate: false}
    document "notes" do
      field(:title, :string)
    end
  end

  defmodule Embedded do
    use GitStore.Schema

    embedded_schema do
      field(:title, :string)
    end
  end

  defmodule Bare do
    use Ecto.Schema

    schema "bare" do
      field(:title, :string)
    end
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({Repo, path: dir})
    File.mkdir_p!(Path.join(dir, "notes"))
    :ok
  end

  defp write(dir, rel, content), do: File.write!(Path.join(dir, rel), content)

  test "reads front matter and body", %{tmp_dir: dir} do
    write(
      dir,
      "notes/a.md",
      "---\nid: a\ntitle: Hello\nat: 2026-10-26T08:00:00Z\napi_version: 1\n---\nBody\n"
    )

    assert {:ok,
            %Note{id: "a", title: "Hello", at: ~U[2026-10-26 08:00:00Z], body: "Body\n"} = note} =
             GitStore.read(Repo, Note, "notes/a.md")

    assert note.__meta__.state == :loaded
  end

  test "reads the body into the schema's body field", %{tmp_dir: dir} do
    write(dir, "notes/a.md", "---\napi_version: 1\n---\nRounding the cape")

    assert {:ok, %LogEntry{message: "Rounding the cape"}} =
             GitStore.read(Repo, LogEntry, "notes/a.md")
  end

  test "schema without a body field", %{tmp_dir: dir} do
    write(dir, "notes/a.md", "---\napi_version: 1\ntitle: Hello\n---\nBody\n")
    assert {:ok, %Untitled{title: "Hello"}} = GitStore.read(Repo, Untitled, "notes/a.md")
  end

  test "a schema without a codec raises" do
    for schema <- [Bare, Embedded] do
      assert_raise ArgumentError, ~r/has no codec/, fn ->
        GitStore.read(Repo, schema, "notes/a.md")
      end
    end
  end

  test "errors", %{tmp_dir: dir} do
    write(dir, "notes/none.md", "Body\n")
    write(dir, "notes/bad.md", "---\napi_version: 1\nat: yesterday\n---\n")
    write(dir, "notes/old.md", "---\napi_version: 0\n---\n")

    assert {:error, :enoent} = GitStore.read(Repo, Note, "notes/missing.md")
    assert {:error, :invalid_front_matter} = GitStore.read(Repo, Note, "notes/none.md")
    assert {:error, {:invalid_data, _}} = GitStore.read(Repo, Note, "notes/bad.md")
    assert {:error, {:unsupported_api_version, 0}} = GitStore.read(Repo, Note, "notes/old.md")
    assert {:error, :unsafe_path} = GitStore.read(Repo, Note, "../outside.md")
    assert {:error, :unsafe_path} = GitStore.read(Repo, Note, "/etc/passwd")
  end

  test "reads from the dynamic repo", %{tmp_dir: dir} do
    other = Path.join(dir, "other")
    {:ok, pid} = Repo.start_link(name: nil, path: other)
    File.write!(Path.join(other, "a.md"), "---\napi_version: 1\ntitle: Other\n---\n")

    Repo.put_dynamic_repo(pid)
    assert {:ok, %Note{title: "Other"}} = GitStore.read(Repo, Note, "a.md")
  after
    Repo.put_dynamic_repo(Repo)
  end

  describe "write/2" do
    test "writes at the codec's path, without staging", %{tmp_dir: dir} do
      note = %Note{id: "b", title: "Hello", body: "Body\n"}

      assert {:ok, "notes/b.md"} = GitStore.write(Repo, note)
      assert File.read!(Path.join(dir, "notes/b.md")) == Schema.dump(note)

      assert {:ok, %Note{id: "b", title: "Hello", body: "Body\n"}} =
               GitStore.read(Repo, Note, "notes/b.md")

      {status, 0} = System.cmd("git", ["-C", dir, "status", "--porcelain"])
      assert status =~ "?? notes/"
    end

    test "creates the directories of an id", %{tmp_dir: dir} do
      assert {:ok, "notes/2026/10/26/03.md"} = GitStore.write(Repo, %Note{id: "2026/10/26/03"})
      assert File.exists?(Path.join(dir, "notes/2026/10/26/03.md"))
    end

    test "an id leaving the repository is refused", %{tmp_dir: dir} do
      assert {:error, :unsafe_path} = GitStore.write(Repo, %Note{id: "../../outside"})
      assert {:error, :unsafe_path} = GitStore.write(Repo, %Note{id: "../other"})
      refute File.exists?(Path.join(dir, "other.md"))
    end

    test "without a primary key, raises", %{tmp_dir: dir} do
      assert_raise Ecto.NoPrimaryKeyValueError, fn ->
        GitStore.write(Repo, %Note{title: "Hello"})
      end

      refute File.exists?(Path.join(dir, "notes/.md"))
    end

    test "a schema without a codec raises" do
      assert_raise ArgumentError, ~r/has no codec/, fn -> GitStore.write(Repo, %Bare{id: 1}) end
    end
  end
end
