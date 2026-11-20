defmodule GitStore.LFSTest do
  use ExUnit.Case, async: true

  alias GitStore.GitRepo
  alias GitStore.LFS
  alias GitStore.LFS.Pointer
  alias GitStore.Media
  alias GitStore.Test.LFSStub

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule Harbour do
    use GitStore.Schema

    repo "harbour" do
      collection(:medias, GitStore.Media, lfs_threshold: 512 * 1024)
      collection(:plain, GitStore.Media)
    end
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({Repo, path: Path.join(dir, "repos"), flat: true})

    origin = Path.join(dir, "trip.git")
    seed = Path.join(dir, "seed")
    git!(dir, ["init", "-q", "--bare", "-b", "main", origin])
    git!(dir, ["clone", "-q", origin, seed])
    File.write!(Path.join(seed, "README"), "harbour\n")
    git!(seed, ["add", "README"])
    git!(seed, ["commit", "-q", "-m", "seed"])
    git!(seed, ["push", "-q", "origin", "HEAD:main"])

    uri = URI.new!("file://#{origin}")
    {:ok, git_repo} = uri |> GitRepo.init() |> GitRepo.checkout(Repo, Harbour)
    stub = LFSStub.start()

    %{
      dir: dir,
      origin: origin,
      git_repo: git_repo,
      prefix: GitRepo.prefix(Harbour, uri),
      stub: stub,
      lfs: [lfs_transfer: {LFSStub, stub}]
    }
  end

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.email=t@t", "-c", "user.name=t" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    out
  end

  defp source!(dir, name, size) do
    path = Path.join(dir, name)
    File.write!(path, :crypto.strong_rand_bytes(size))
    path
  end

  defp oid(path), do: Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)

  defp put!(ctx, collection, path, source) do
    {:ok, media} = Media.put(Repo, Harbour, collection, path, source, prefix: ctx.prefix)
    media
  end

  defp origin_log(origin),
    do: origin |> git!(["log", "--format=%s", "main"]) |> String.split("\n", trim: true)

  describe "Pointer" do
    test "encodes and parses the spec v1 text" do
      oid = String.duplicate("ab", 32)
      text = Pointer.encode(oid, 12_345)

      assert text ==
               "version https://git-lfs.github.com/spec/v1\noid sha256:#{oid}\nsize 12345\n"

      assert Pointer.parse(text) == {:ok, %{oid: oid, size: 12_345}}
    end

    test "anything else is not a pointer" do
      oid = String.duplicate("ab", 32)
      assert Pointer.parse("hello\n") == :error

      assert Pointer.parse("version https://git-lfs.github.com/spec/v1\noid sha256:xyz\nsize 1\n") ==
               :error

      assert Pointer.parse(Pointer.encode(oid, 1) <> String.duplicate("x", 1024)) == :error
      assert Pointer.parse(String.replace(Pointer.encode(oid, 1), "size 1", "size -1")) == :error
    end

    test "a threshold on a collection that is not of medias raises" do
      assert_raise ArgumentError, ~r/not a media collection/, fn ->
        defmodule Wrong do
          use GitStore.Schema

          repo "wrong" do
            collection(:logbook, GitStore.Test.LogEntry, lfs_threshold: 1)
          end
        end
      end
    end
  end

  describe "put/6" do
    test "from the threshold: a pointer committed, the content cached, pending", ctx do
      source = source!(ctx.dir, "photo.jpg", 1024 * 1024)
      oid = oid(source)

      media = put!(ctx, :medias, "photo.jpg", source)

      cache = LFS.cache_path(ctx.git_repo.path, oid)
      assert %Media{lfs: %{oid: ^oid}, size: 1_048_576, full_path: ^cache} = media
      assert media.content_type == "image/jpeg"
      assert File.read!(cache) == File.read!(source)

      committed = git!(ctx.git_repo.path, ["show", "HEAD:medias/photo.jpg"])
      assert Pointer.parse(committed) == {:ok, %{oid: oid, size: 1_048_576}}
      assert LFS.pending(ctx.git_repo.path) == [oid]
    end

    test "under the threshold, or without one: a plain file", ctx do
      small = source!(ctx.dir, "small.jpg", 100 * 1024)
      big = source!(ctx.dir, "big.jpg", 1024 * 1024)

      assert %Media{lfs: nil, size: 102_400} = put!(ctx, :medias, "small.jpg", small)
      assert %Media{lfs: nil, size: 1_048_576} = put!(ctx, :plain, "big.jpg", big)

      assert git!(ctx.git_repo.path, ["show", "HEAD:medias/small.jpg"]) == File.read!(small)
      assert LFS.pending(ctx.git_repo.path) == []
    end
  end

  describe "get/5, list/4 and fetch/3" do
    setup ctx do
      source = source!(ctx.dir, "photo.jpg", 1024 * 1024)
      put!(ctx, :medias, "photo.jpg", source)
      :ok = GitRepo.push(ctx.git_repo, nil, ctx.lfs)
      %{source: source, oid: oid(source)}
    end

    test "a pointer reads as its cached content", ctx do
      cache = LFS.cache_path(ctx.git_repo.path, ctx.oid)

      assert {:ok, %Media{full_path: ^cache, size: 1_048_576}} =
               Media.get(Repo, Harbour, :medias, "photo.jpg", prefix: ctx.prefix)

      assert {:ok, [%Media{path: "photo.jpg", full_path: ^cache}]} =
               Media.list(Repo, Harbour, :medias, prefix: ctx.prefix)
    end

    test "not cached: no full_path, until fetch/3 downloads and checks it", ctx do
      File.rm!(LFS.cache_path(ctx.git_repo.path, ctx.oid))

      {:ok, media} = Media.get(Repo, Harbour, :medias, "photo.jpg", prefix: ctx.prefix)
      assert %Media{full_path: nil, size: 1_048_576, lfs: %{oid: oid}} = media
      assert oid == ctx.oid

      assert {:ok, %Media{full_path: path}} = Media.fetch(ctx.git_repo, media, ctx.lfs)
      assert File.read!(path) == File.read!(ctx.source)
      assert path == LFS.cache_path(ctx.git_repo.path, ctx.oid)

      assert [{url, :download, _objects, _headers} | _] = LFSStub.get(ctx.stub, :batches)
      assert url == "file://#{ctx.origin}/info/lfs/objects/batch"
    end

    test "a corrupted download is refused, and nothing cached", ctx do
      File.rm!(LFS.cache_path(ctx.git_repo.path, ctx.oid))
      LFSStub.set(ctx.stub, :corrupt, true)
      {:ok, media} = Media.get(Repo, Harbour, :medias, "photo.jpg", prefix: ctx.prefix)

      assert {:error, {:lfs_download, oid, :corrupted}} =
               Media.fetch(ctx.git_repo, media, ctx.lfs)

      assert oid == ctx.oid
      refute File.exists?(LFS.cache_path(ctx.git_repo.path, ctx.oid))
      assert File.ls!(Path.join(ctx.git_repo.path, ".git/lfs/tmp")) == []
    end

    test "a plain file is as it is", ctx do
      small = source!(ctx.dir, "small.jpg", 1000)
      media = put!(ctx, :medias, "small.jpg", small)
      assert Media.fetch(ctx.git_repo, media, ctx.lfs) == {:ok, media}
    end
  end

  describe "push/3" do
    test "uploads exactly the objects the server lacks, then pushes", ctx do
      a = source!(ctx.dir, "a.jpg", 600 * 1024)
      b = source!(ctx.dir, "b.jpg", 600 * 1024)
      put!(ctx, :medias, "a.jpg", a)
      put!(ctx, :medias, "b.jpg", b)
      LFSStub.set(ctx.stub, :objects, %{oid(a) => File.read!(a)})

      assert :ok =
               GitRepo.push(ctx.git_repo, nil, ctx.lfs ++ [headers: ["Authorization: Bearer t"]])

      assert LFSStub.get(ctx.stub, :uploads) == [oid(b)]

      assert [{_url, :upload, objects, ["Authorization: Bearer t"]}] =
               LFSStub.get(ctx.stub, :batches)

      assert objects |> Enum.map(& &1.oid) |> Enum.sort() == Enum.sort([oid(a), oid(b)])
      assert length(origin_log(ctx.origin)) == 3
      assert LFS.pending(ctx.git_repo.path) == []
    end

    test "with a failed upload, nothing is pushed", ctx do
      a = source!(ctx.dir, "a.jpg", 600 * 1024)
      put!(ctx, :medias, "a.jpg", a)
      LFSStub.set(ctx.stub, :fail_upload, true)

      assert {:error, {:lfs_upload, oid, :boom}} = GitRepo.push(ctx.git_repo, nil, ctx.lfs)
      assert oid == oid(a)
      assert origin_log(ctx.origin) == ["seed"]
      assert LFS.pending(ctx.git_repo.path) == [oid(a)]
    end

    test "also uploads what an intermediate commit refers to", ctx do
      a = source!(ctx.dir, "a.jpg", 600 * 1024)
      put!(ctx, :medias, "a.jpg", a)
      :ok = Media.delete(Repo, Harbour, :medias, "a.jpg", prefix: ctx.prefix)

      assert :ok = GitRepo.push(ctx.git_repo, nil, ctx.lfs)
      assert LFSStub.get(ctx.stub, :uploads) == [oid(a)]
    end

    test "with no pointer to push, no LFS request", ctx do
      small = source!(ctx.dir, "small.jpg", 1000)
      put!(ctx, :medias, "small.jpg", small)

      assert :ok = GitRepo.push(ctx.git_repo, nil, ctx.lfs)
      assert LFSStub.get(ctx.stub, :batches) == []
    end
  end

  test "a repository written before: plain files list and read unchanged", ctx do
    # Committed by hand, as before LFS: a media over the threshold too.
    path = Path.join(ctx.git_repo.path, "medias/old.jpg")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, :crypto.strong_rand_bytes(700 * 1024))
    git!(ctx.git_repo.path, ["add", "medias/old.jpg"])
    git!(ctx.git_repo.path, ["commit", "-q", "-m", "old"])

    assert {:ok, [%Media{path: "old.jpg", full_path: ^path, size: 716_800, lfs: nil}]} =
             Media.list(Repo, Harbour, :medias, prefix: ctx.prefix)

    assert {:ok, %Media{full_path: ^path, lfs: nil}} =
             Media.get(Repo, Harbour, :medias, "old.jpg", prefix: ctx.prefix)
  end

  describe "prune/2" do
    test "evicts the least recently used, never what is pending or unpushed", ctx do
      [a, b] = for name <- ["a.jpg", "b.jpg"], do: source!(ctx.dir, name, 600 * 1024)
      put!(ctx, :medias, "a.jpg", a)
      put!(ctx, :medias, "b.jpg", b)
      :ok = GitRepo.push(ctx.git_repo, nil, ctx.lfs)

      # Not pushed yet, and pending.
      c = source!(ctx.dir, "c.jpg", 600 * 1024)
      put!(ctx, :medias, "c.jpg", c)

      root = ctx.git_repo.path
      File.touch!(LFS.cache_path(root, oid(a)), 1_000)
      File.touch!(LFS.cache_path(root, oid(b)), 2_000)
      File.touch!(LFS.cache_path(root, oid(c)), 500)

      # 1800 KB cached; keep 1300 KB: a, the oldest unprotected, goes.
      assert {:ok, 614_400} = LFS.prune(ctx.git_repo, 1300 * 1024)
      refute File.exists?(LFS.cache_path(root, oid(a)))
      assert File.exists?(LFS.cache_path(root, oid(b)))

      # Keep nothing: b goes too, c stays.
      assert {:ok, 614_400} = LFS.prune(ctx.git_repo, 0)
      assert File.exists?(LFS.cache_path(root, oid(c)))
    end
  end
end
