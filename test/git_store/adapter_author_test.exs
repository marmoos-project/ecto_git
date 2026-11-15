defmodule GitStore.AdapterAuthorTest do
  use ExUnit.Case, async: true

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule AuthoredRepo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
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
    authored = Path.join(dir, "authored")
    start_supervised!({Repo, path: root, flat: true})

    start_supervised!(
      {AuthoredRepo, path: authored, flat: true, author: {"Default", "default@example.org"}}
    )

    %{root: root, authored: authored}
  end

  # "<name> <email>" of each commit, newest first.
  defp authors(dir) do
    {output, 0} = System.cmd("git", ["-C", dir, "log", "--format=%an <%ae>"])
    String.split(output, "\n", trim: true)
  end

  test "a write's :author signs its commit", %{root: root} do
    Repo.insert!(%Note{id: "a"}, prefix: "r", author: {"Jean", "jean@example.org"})
    assert authors(Path.join(root, "r")) == ["Jean <jean@example.org>"]
  end

  test "the repo config's :author is the default, a write's wins", %{authored: authored} do
    AuthoredRepo.insert!(%Note{id: "a"}, prefix: "r")
    AuthoredRepo.insert!(%Note{id: "b"}, prefix: "r", author: {"Anne", "anne@example.org"})

    assert authors(Path.join(authored, "r")) == [
             "Anne <anne@example.org>",
             "Default <default@example.org>"
           ]
  end

  test "a transaction commits with its own author", %{root: root} do
    {:ok, _} =
      Repo.transaction(
        fn ->
          Repo.insert!(%Note{id: "a"}, prefix: "r", author: {"Ignored", "ignored@example.org"})
          Repo.insert!(%Note{id: "b"}, prefix: "s")
        end,
        author: {"Crew", "crew@example.org"}
      )

    assert authors(Path.join(root, "r")) == ["Crew <crew@example.org>"]
    assert authors(Path.join(root, "s")) == ["Crew <crew@example.org>"]
  end

  test "an invalid :author raises" do
    assert_raise ArgumentError, ~r/:author must be/, fn ->
      Repo.insert!(%Note{id: "a"}, prefix: "r", author: {"", "a@example.org"})
    end

    assert_raise ArgumentError, ~r/:author must be/, fn ->
      Repo.insert!(%Note{id: "b"}, prefix: "r", author: {"Jean", nil})
    end
  end
end
