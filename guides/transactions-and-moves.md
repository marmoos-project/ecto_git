# Transactions and moves

A write is a commit. When two writes belong together, put them in a transaction:
they make one commit, or none. This guide does that, then moves notes to an
archive and to another notebook.

## The notebooks

Each has its notes, and an archive of notes:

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
  end
end

defmodule Notebook do
  use GitStore.Schema

  repo "notebook" do
    collection :notes, Notebook.Note
    collection :archive, Notebook.Note
  end
end
```

There is one notebook per person, as in
[Several repositories](several-repositories.md):

```elixir
alias Notebook.{Note, Repo}

{:ok, _pid} =
  Repo.start_link(path: Path.expand("data"), flat: true, author: {"Ada", "ada@example.com"})
```

## Two writes, one commit

```elixir
{:ok, {tides, stars}} =
  Repo.transaction(
    fn ->
      tides = Repo.insert!(%Note{slug: "tides", title: "Tides"}, prefix: "notebook-ada")
      stars = Repo.insert!(%Note{slug: "stars", title: "Stars"}, prefix: "notebook-ada")
      {tides, stars}
    end,
    message: "Start the notebook"
  )
```

```console
$ git -C data/notebook-ada log --format=%s --name-only
Start the notebook

notes/stars.md
notes/tides.md
```

## Or nothing

`Repo.rollback/1` gives up, and so does an exception. The files are put back as
they were, and there is no commit:

```elixir
{:error, :not_today} =
  Repo.transaction(fn ->
    Repo.delete!(tides)
    Repo.insert!(%Note{slug: "birds", title: "Birds"}, prefix: "notebook-ada")
    Repo.rollback(:not_today)
  end)
```

```console
$ git -C data/notebook-ada ls-files
notes/stars.md
notes/tides.md
$ git -C data/notebook-ada status --short
```

## Archive a note

`GitStore.move/4` moves a document to another collection of the same schema:

```elixir
{:ok, tides} = GitStore.move(Repo, tides, {:collection, Notebook, :archive})

{:ok, [%Note{slug: "tides"}]} =
  GitStore.load(Repo, Notebook, :archive, prefix: "notebook-ada")
```

What a note has of its own, such as comments or photos, moves with it. git sees
a rename, so the history before the move isn't lost:

```console
$ git -C data/notebook-ada log --follow --format=%s -- archive/tides.md
move notes/tides.md to archive/tides.md
Start the notebook
```

Continue with the struct that `move/4` returns. The old one still says that the
note is in `notes/`.

## Move it to another notebook

`{:prefix, name}` keeps the path, and changes the repository. Bob's notebook
doesn't exist yet, so the move creates it:

```elixir
{:ok, _stars} =
  GitStore.move(Repo, stars, {:prefix, "notebook-bob"}, message: "Give the stars to Bob")
```

Two repositories make two commits:

```console
$ git -C data/notebook-bob log --format=%s --name-status
Give the stars to Bob

A	notes/stars.md
$ git -C data/notebook-ada log -1 --format=%s --name-status
Give the stars to Bob

D	notes/stars.md
```

Bob's notebook has the note, not its history: that stays in Ada's.

## When the second commit fails

git has no commit over two repositories. If the first succeeds and the second
fails, the first stays. To see it, pretend that another program is busy with
Ada's branch:

```elixir
lock = "data/notebook-ada/.git/refs/heads/master.lock"
File.touch!(lock)

"git commit failed" <> _details =
  try do
    GitStore.move(Repo, tides, {:prefix, "notebook-bob"})
  rescue
    error in RuntimeError -> error.message
  end
```

The note is now in both notebooks:

```console
$ git -C data/notebook-bob ls-files
archive/tides.md
notes/stars.md
$ git -C data/notebook-ada ls-files
archive/tides.md
```

`move/4` writes the copy before it removes the original, so a failure can leave
two notes but never zero. Do the same in your own transactions: the repositories
are committed in the order you first write to them.

A second try finds the copy, and refuses to overwrite it. Once you know that it
is yours, `replace: true` finishes the move:

```elixir
File.rm!(lock)

{:error, :exists} = GitStore.move(Repo, tides, {:prefix, "notebook-bob"})
{:ok, _tides} = GitStore.move(Repo, tides, {:prefix, "notebook-bob"}, replace: true)

{:ok, []} = GitStore.load(Repo, Notebook, :archive, prefix: "notebook-ada")
```

"Transactions" in `GitStore.Adapter` has the exact rules. Next:
[Photos and large files](photos-and-large-files.md).
