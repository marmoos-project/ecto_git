# Photos and large files

A note can have photos: files that are stored as they are, beside it. Small ones
go in git. Large ones would make every copy of the repository heavy for ever, so
git gets a short text in their place, and the photo is kept apart.

## A collection of files

`GitStore.Media` takes the place of a schema in `collection`:

```elixir
defmodule Notebook.Repo do
  use Ecto.Repo, otp_app: :notebook, adapter: GitStore.Adapter
end

defmodule Notebook.Note do
  use GitStore.Schema

  @primary_key {:slug, :string, autogenerate: false}
  document "notes" do
    field :title, :string
    body :text

    collection :photos, GitStore.Media, lfs_threshold: 100_000
  end
end
```

`lfs_threshold` is the size, in bytes, from which a file is a large one. Without
it, every file goes in git.

```elixir
alias GitStore.Media
alias Notebook.{Note, Repo}

{:ok, _pid} = Repo.start_link(path: Path.expand("data"), author: {"Ada", "ada@example.com"})
{:ok, tides} = Repo.insert(%Note{slug: "tides", title: "Tides"})
```

## Add photos

Two files stand in for photos here, one of 6 kB and one of 350 kB. Use your own
if you have some at hand:

```elixir
File.write!("shell.jpg", String.duplicate("shell ", 1_000))
File.write!("harbour.jpg", String.duplicate("harbour", 50_000))
```

`put/6` copies a file into the collection, and commits it:

```elixir
{:ok, shell} = Media.put(Repo, tides, :photos, "shell.jpg", "shell.jpg")
{:ok, harbour} = Media.put(Repo, tides, :photos, "harbour.jpg", "harbour.jpg")

{"image/jpeg", 6_000} = {shell.content_type, shell.size}
```

The first `"shell.jpg"` is the name in the collection, the second is the file to
copy. A name that is taken is an error, unless you pass `overwrite: true`:

```elixir
{:error, :eexist} = Media.put(Repo, tides, :photos, "shell.jpg", "harbour.jpg")
```

## Read them

```elixir
{:ok, photos} = Media.list(Repo, tides, :photos)
["harbour.jpg", "shell.jpg"] = Enum.map(photos, & &1.path)

{:ok, photo} = Media.get(Repo, tides, :photos, "harbour.jpg")
350_000 = photo.size
true = File.read!(photo.full_path) == File.read!("harbour.jpg")
```

`full_path` is where the content is on this machine. Read it there, and don't
write to it.

## What git holds

Both photos are in the repository:

```console
$ git -C data ls-files
notes/tides.md
notes/tides/photos/harbour.jpg
notes/tides/photos/shell.jpg
```

The shell is the photo itself. The harbour, over the threshold, is a *pointer*:

```console
$ git -C data cat-file -s HEAD:notes/tides/photos/shell.jpg
6000
$ git -C data show HEAD:notes/tides/photos/harbour.jpg
version https://git-lfs.github.com/spec/v1
oid sha256:c6c043e777feb3f722074e52c9672389547f89d096e3b5bb5fc22f147da22af5
size 350000
```

This is the format of [git LFS](https://git-lfs.com), which most git servers
know. The `oid` is the SHA-256 of the photo, and the photo is in a cache, under
`data/.git/lfs/`. The struct says which form a file has:

```elixir
nil = shell.lfs
%{oid: _sha256} = harbour.lfs
```

Nothing else in your code depends on it: `list/4` and `get/5` give the size and
the type of the photo, not those of the pointer.

## On another machine

`GitStore.GitRepo.push/3` sends the large photos to the server before the
commits that name them. A checkout or a pull gets the pointers only: a phone
doesn't download every photo of the notebook to show one.

There, `full_path` is `nil` until you ask for the photo with
`GitStore.Media.fetch/3`. This needs a server with git LFS, so it isn't part of
what you can run here:

<!-- not run -->
```elixir
{:ok, git_repo} = GitStore.GitRepo.read("/data/notebook-ada")
{:ok, photo} = Media.get(Repo, tides, :photos, "harbour.jpg")
nil = photo.full_path

{:ok, photo} = Media.fetch(git_repo, photo, headers: ["Authorization: Bearer " <> token])
File.read!(photo.full_path)
```

The photo is then in the cache, and the next `fetch/3` answers without the
network. The transfers go through [Req](https://hexdocs.pm/req), an optional
dependency: add `{:req, "~> 0.5"}` to your own to push or fetch large files.

When the cache takes too much room, `GitStore.LFS.prune/2` removes the photos
that were used the longest ago, and never one that the server doesn't have.

Next: [Syncing two devices](syncing-two-devices.md).
