# Laying out a repository

A repository holds more than one kind of file. This guide gives the notebook
its settings, and its notes their comments. It shows where each goes, and how to
read them.

## Three kinds of place

```elixir
defmodule Notebook.Repo do
  use Ecto.Repo, otp_app: :notebook, adapter: GitStore.Adapter
end

defmodule Notebook.Settings do
  use GitStore.Schema

  @primary_key :singleton
  document "settings" do
    field :title, :string
    field :language, :string
  end
end

defmodule Notebook.Comment do
  use GitStore.Schema

  @primary_key {:at, GitStore.Timestamp, autogenerate: true}
  document "comments" do
    field :by, :string
    body :text
  end
end

defmodule Notebook.Note do
  use GitStore.Schema

  @primary_key {:slug, :string, autogenerate: false}
  document "notes" do
    field :title, :string
    body :text

    collection :comments, Notebook.Comment
  end
end

defmodule Notebook do
  use GitStore.Schema

  repo "notebook" do
    document :settings, Notebook.Settings
    collection :notes, Notebook.Note
  end
end
```

- **A singleton**: `@primary_key :singleton` makes the settings the only document
  of their kind, in a file at the root named after the source.
- **A collection of the repository**: the notes, in a directory at the root.
- **A collection of a document**: each note has its own comments, in a directory
  named after the note.

`Notebook` isn't a record: `repo` only says what the repository holds, so that
you can read it by name.

## Fill it

```elixir
alias Notebook.{Comment, Note, Repo, Settings}

{:ok, _pid} = Repo.start_link(path: Path.expand("data"), author: {"Ada", "ada@example.com"})

{:ok, _settings} = Repo.insert(%Settings{title: "Ada's notebook", language: "en"})
{:ok, tides} = Repo.insert(%Note{slug: "tides", title: "Tides", text: "High water at noon."})
{:ok, _stars} = Repo.insert(%Note{slug: "stars", title: "Stars", text: "Vega is up."})
```

A comment needs to know its note. `GitStore.Schema.cast_parent/3` tells it, and
the insert puts it there:

```elixir
{:ok, _comment} =
  %Comment{at: ~U[2026-06-01 08:30:00Z], by: "Bob", text: "And tomorrow?"}
  |> GitStore.Schema.cast_parent(:comments, tides)
  |> Repo.insert()

{:ok, _comment} =
  %Comment{at: ~U[2026-06-01 09:00:00Z], by: "Ada", text: "At one."}
  |> GitStore.Schema.cast_parent(:comments, tides)
  |> Repo.insert()
```

The times are given here so that the files below have the names you see. Leave
`:at` out, and `autogenerate: true` sets it to the current time. Two comments
on the same note in the same second would have the same name, and the second one
would be refused.

```console
$ git -C data ls-files
notes/stars.md
notes/tides.md
notes/tides/comments/20260601T083000Z.md
notes/tides/comments/20260601T090000Z.md
settings.md
```

## Read it back

The singleton, by the name it has in `Notebook`:

```elixir
{:ok, settings} = GitStore.get(Repo, Notebook, :settings)
"en" = settings.language
```

A collection, sorted by file name. `:order`, `:limit` and `:offset` read a part
of it:

```elixir
{:ok, notes} = GitStore.load(Repo, Notebook, :notes)
["stars", "tides"] = Enum.map(notes, & &1.slug)

{:ok, [latest]} = GitStore.load(Repo, tides, :comments, order: :desc, limit: 1)
"At one." = latest.text
```

A collection isn't read with its document. `GitStore.preload/4` fills it in, for
one document or a list:

```elixir
{:ok, notes} = GitStore.preload(Repo, notes, :comments)
[0, 2] = Enum.map(notes, &length(&1.comments))
```

## Rename a note

The slug is the file's name, so changing it moves the file. The comments follow,
in the same commit:

```elixir
{:ok, tides} =
  tides
  |> Ecto.Changeset.change(slug: "tide-tables")
  |> Repo.update(message: "Rename the note on tides")
```

```console
$ git -C data ls-files
notes/stars.md
notes/tide-tables.md
notes/tide-tables/comments/20260601T083000Z.md
notes/tide-tables/comments/20260601T090000Z.md
settings.md
$ git -C data log -1 --format=%s
Rename the note on tides
```

A delete is different: it removes the note and **leaves its comments**. Delete
them too if you don't want them, in one transaction so that it makes one commit:

```elixir
{:ok, :ok} =
  Repo.transaction(
    fn ->
      {:ok, comments} = GitStore.load(Repo, tides, :comments)
      Enum.each(comments, &Repo.delete!/1)
      Repo.delete!(tides)
      :ok
    end,
    message: "Remove the note on tides"
  )
```

```console
$ git -C data ls-files
notes/stars.md
settings.md
```

## Names from users

A slug becomes a path. If it comes from a user, check it first:

```elixir
{:ok, "tides"} = GitStore.Schema.validate_safe_path("tides")
{:error, :unsafe_path} = GitStore.Schema.validate_safe_path("../../etc/passwd")
```

`GitStore.Schema` has the rest: collections in another directory, and what is
checked for you. Next: [Formats](formats.md).
