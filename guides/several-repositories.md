# Several repositories

One repository for everyone's notes means one history, shared by all. Here each
person gets a notebook of their own, with its own history, and can give it to
someone without giving the others. All of them go through the same Ecto repo.

## A directory of notebooks

```elixir
defmodule Notebook.Repo do
  use Ecto.Repo, otp_app: :notebook, adapter: GitStore.Adapter
end

defmodule Notebook do
  use GitStore.Schema

  repo "notebook" do
    collection :notes, Notebook.Note
  end
end

defmodule Notebook.Note do
  use GitStore.Schema

  import Ecto.Changeset

  @primary_key {:slug, :string, autogenerate: false}
  document "notes" do
    field :title, :string
    field :from, GitStore.Reference, repo: Notebook
    body :text
  end

  def changeset(note, attrs) do
    note
    |> cast(attrs, [:slug, :title, :from, :text])
    |> validate_required([:slug, :title])
  end
end
```

`from` says which notebook a note was copied from. A `GitStore.Reference` names
the layout of the repository it points to, so if you write both modules in one
file, `Notebook` goes first.

With `flat: true`, `:path` isn't a repository any more. It is a plain directory
that holds them side by side:

```elixir
alias Notebook.{Note, Repo}

{:ok, _pid} =
  Repo.start_link(path: Path.expand("data"), flat: true, author: {"Ada", "ada@example.com"})
```

## Choose one with a prefix

Ecto's `:prefix` is the name of the repository. The first insert creates it:

```elixir
{:ok, tides} =
  %Note{}
  |> Note.changeset(%{slug: "tides", title: "Tides", text: "High water at noon."})
  |> Repo.insert(prefix: "notebook-ada")

{:ok, _stars} =
  %Note{}
  |> Note.changeset(%{slug: "stars", title: "Stars", text: "Vega is up."})
  |> Repo.insert(prefix: "notebook-bob", author: {"Bob", "bob@example.com"})
```

Each has its own files and its own history:

```console
$ ls data
notebook-ada
notebook-bob
$ git -C data/notebook-ada log --format='%an: %s'
Ada: insert notes/tides.md
$ git -C data/notebook-bob log --format='%an: %s'
Bob: insert notes/stars.md
```

Reads take the prefix too:

```elixir
{:ok, [note]} = GitStore.load(Repo, Notebook, :notes, prefix: "notebook-bob")
"stars" = note.slug

{:error, :enoent} = GitStore.read(Repo, Note, "notes/stars.md", prefix: "notebook-ada")
```

A document remembers where it comes from, so an update or a delete doesn't need
it:

```elixir
{:ok, tides} =
  tides
  |> Note.changeset(%{text: "High water at one."})
  |> Repo.update()

"notebook-ada" = Ecto.get_meta(tides, :prefix)
```

A write with no prefix at all raises, as there is no notebook to choose.

## From one notebook to another

Bob copies Ada's note, and keeps where he found it:

```elixir
{:ok, copy} =
  %Note{}
  |> Note.changeset(%{
    slug: "tides",
    title: "Ada's tides",
    from: "../notebook-ada",
    text: tides.text
  })
  |> Repo.insert(prefix: "notebook-bob", author: {"Bob", "bob@example.com"})
```

```console
$ cat data/notebook-bob/notes/tides.md
---
api_version: 1
from:
  schema: notebook
  uri: ../notebook-ada
slug: tides
title: Ada's tides
---
High water at one.
```

The value is a `URI`, here relative to Bob's notebook: it works wherever the two
are side by side. It could also be the address of a server,
`https://example.com/notebook-ada.git`.

A reference isn't followed for you. `GitStore.GitRepo.prefix/2` gives the prefix
of the repository it names:

```elixir
"notebook-ada" = prefix = GitStore.GitRepo.prefix(Notebook, copy.from)
{:ok, original} = GitStore.read(Repo, Note, "notes/tides.md", prefix: prefix)
"Tides" = original.title
```

That function is also why the notebooks are called `notebook-ada` and
`notebook-bob`: `<layout>-<id>` is the name that a repository gets when it is
checked out from a server. Use the same form for those you create, and the
references between them hold on every machine.

Next: [Transactions and moves](transactions-and-moves.md).
