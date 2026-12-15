# Getting started

This guide builds a small notebook: notes with a title and a text, each in a
Markdown file, with their history in git. You start from an empty project and
end with the log of what you did.

## A new project

You need Elixir 1.20, and what compiles a C++ library against libgit2:

| System | Packages |
|---|---|
| Debian, Ubuntu | `apt install build-essential pkg-config libgit2-dev` |
| Fedora | `dnf install gcc-c++ make pkgconf-pkg-config libgit2-devel` |
| macOS | `brew install pkg-config libgit2`, with the Xcode command line tools |

```sh
mix new notebook
cd notebook
```

Add the dependency in `mix.exs`:

<!-- not run -->
```elixir
defp deps do
  [
    {:git_store, github: "marmoos-project/ecto_git", tag: "v0.1.5"}
  ]
end
```

Then compile. `EGIT_HOST_NIF=1` is what builds the git library. Keep it set in
this terminal:

```sh
export EGIT_HOST_NIF=1
mix deps.get
mix compile
```

## A repo and a schema

Replace `lib/notebook.ex` with:

```elixir
defmodule Notebook.Repo do
  use Ecto.Repo, otp_app: :notebook, adapter: GitStore.Adapter
end

defmodule Notebook.Note do
  use GitStore.Schema

  import Ecto.Changeset

  @primary_key {:slug, :string, autogenerate: false}
  document "notes" do
    field :title, :string
    field :tags, {:array, :string}, default: []
    body :text
  end

  def changeset(note, attrs) do
    note
    |> cast(attrs, [:slug, :title, :tags, :text])
    |> validate_required([:slug, :title])
    |> unique_constraint(:slug, name: "notes_id_index")
  end
end
```

`Notebook.Repo` is an Ecto repo, with `GitStore.Adapter` in the place of a
database's adapter. `document` is Ecto's `schema` for a file: the fields go in
the YAML at the top of the file, and `body` names the field that holds the text
below. The primary key gives the file its name.

## Write a note

Start `iex -S mix`, then the repo:

```elixir
alias Notebook.{Note, Repo}

{:ok, _pid} = Repo.start_link(path: Path.expand("data"), author: {"Ada", "ada@example.com"})
```

- `:path` is the git repository, created if it isn't there. It must be absolute,
  hence `Path.expand/1`: your data doesn't move with the directory the program
  is started from.
- `:author` signs the commits. Without it, they take git's `user.name` and
  `user.email`, and a machine that has none can't commit.

Now a note, with a message for its commit:

```elixir
{:ok, note} =
  %Note{}
  |> Note.changeset(%{slug: "tides", title: "Tides", tags: ["sea"], text: "High water at noon."})
  |> Repo.insert(message: "Add a note on tides")
```

In another terminal, in the project's directory, here is the file:

```console
$ cat data/notes/tides.md
---
api_version: 1
slug: tides
tags:
  - sea
title: Tides
---
High water at noon.
```

`api_version` is GitStore's own, the version of the file's format.

## Read it, change it

There are no queries. You read a document by its path in the repository:

```elixir
{:ok, note} = GitStore.read(Repo, Note, "notes/tides.md")
"Tides" = note.title

{:error, :enoent} = GitStore.read(Repo, Note, "notes/stars.md")
```

An update takes a changeset, as with any repo:

```elixir
{:ok, note} =
  note
  |> Note.changeset(%{text: "High water at one."})
  |> Repo.update(message: "Correct the time")
```

Two notes can't have the same slug. The adapter reports it as a constraint
named `<source>_id_index`, whatever the key is called, and the changeset above
turns it into an error:

```elixir
{:error, changeset} =
  %Note{}
  |> Note.changeset(%{slug: "tides", title: "Tides again"})
  |> Repo.insert()

{"has already been taken", _details} = changeset.errors[:slug]
```

## Delete it

```elixir
{:ok, _note} = Repo.delete(note, message: "Remove the note on tides")
```

The file is gone, and git remembers it:

```console
$ git -C data log --format='%an: %s'
Ada: Remove the note on tides
Ada: Correct the time
Ada: Add a note on tides
$ git -C data show HEAD~1:notes/tides.md
---
api_version: 1
slug: tides
tags:
  - sea
title: Tides
---
High water at one.
```

## In an application

Put the options in the configuration, and the repo in your supervision tree:

<!-- not run -->
```elixir
# config/config.exs
import Config

config :notebook, Notebook.Repo,
  path: "/var/lib/notebook",
  author: {"Notebook", "notebook@example.com"}

# lib/notebook/application.ex
children = [Notebook.Repo]
```

`GitStore.Adapter` describes the options. Next:
[Laying out a repository](repository-layout.md).
