# ecto_git

An [Ecto](https://hexdocs.pm/ecto) adapter that stores each record as a
Markdown or YAML file in a git repository, and each write as a commit.

You keep schemas, changesets, `Repo.insert/2` and `Repo.transaction/2`. Your
data is files that people can read, edit and diff, with their history.

The repository is `ecto_git` and the modules are `GitStore.*`: the project was
called `git_store` at first, and its OTP application still is, up to 0.1.4.

## Example

```elixir
# lib/notebook.ex
defmodule Notebook.Repo do
  use Ecto.Repo, otp_app: :notebook, adapter: GitStore.Adapter
end

defmodule Notebook.Note do
  use GitStore.Schema

  @primary_key {:slug, :string, autogenerate: false}
  document "notes" do
    field :title, :string
    field :tags, {:array, :string}
    body :text
  end
end
```

In `iex -S mix`:

```elixir
alias Notebook.{Note, Repo}

{:ok, _pid} = Repo.start_link(path: Path.expand("data"), author: {"Ada", "ada@example.com"})

note = %Note{slug: "tides", title: "Tides", tags: ["sea"], text: "High water at noon."}
{:ok, note} = Repo.insert(note, message: "Add a note on tides")

{:ok, _note} =
  note
  |> Ecto.Changeset.change(text: "High water at one.")
  |> Repo.update(message: "Correct the time")

{:ok, %Note{title: "Tides"}} = GitStore.read(Repo, Note, "notes/tides.md")
```

`data/` is now a git repository, with the note in `data/notes/tides.md`:

```markdown
---
api_version: 1
slug: tides
tags:
  - sea
title: Tides
---
High water at one.
```

```console
$ git -C data log --format='%an: %s'
Ada: Correct the time
Ada: Add a note on tides
```

In an application, put `:path` (always absolute) and `:author` in the repo's
config, and the repo in your supervision tree, as any Ecto repo.

## What it does

- **Documents**: Markdown with a YAML front matter, or plain YAML
  (`GitStore.Codec.Yaml`).
- **Collections**: a document's own documents, such as comments, in a directory
  beside it. They follow it when it is renamed (`GitStore.Schema`).
- **Several repositories** under one Ecto repo, each chosen by its prefix, with
  references between them (`GitStore.Adapter`, `GitStore.Reference`).
- **Transactions**: several writes in one commit per repository, or none.
- **Moves** between collections or repositories (`GitStore.move/4`).
- **Photos and other files**, the large ones as git LFS pointers
  (`GitStore.Media`).
- **Sync** with a remote over HTTPS: checkout, push, pull
  (`GitStore.GitRepo`).

## When to use it

It suits data that people also want outside the application: notes, logbooks,
catalogs, settings, content reviewed in pull requests. It also suits devices
that work offline and sync later.

It doesn't replace a database:

- **No queries.** There is no `Repo.all/2`, `Repo.get/3` or `Ecto.Query`. You
  read a document by its path, or a whole collection (`GitStore.read/4`,
  `GitStore.load/4`).
- **One transaction at a time** for each Ecto repo. Every write outside a
  transaction is a commit.
- **No merge commits.** A pull only fast-forwards. When both sides have new
  commits it answers `{:error, :diverged}`, and your application decides.
- A transaction over several repositories isn't atomic: see "Repositories" in
  `GitStore.Adapter`.

## Installation

It isn't on Hex yet. Depend on a tag:

```elixir
def deps do
  [
    {:git_store, github: "marmoos-project/ecto_git", tag: "v0.1.4"}
  ]
end
```

It needs Elixir 1.20. Git operations go through
[egit](https://github.com/saleyn/egit), which compiles a C++20 library against
the libgit2 of your system:

| System | Packages |
|---|---|
| Debian, Ubuntu | `apt install build-essential pkg-config libgit2-dev` |
| Fedora | `dnf install gcc-c++ make pkgconf-pkg-config libgit2-devel` |
| macOS | `brew install pkg-config libgit2`, with the Xcode command line tools |

**The version of egit used here builds that library only for `MIX_ENV=test`.**
Set `EGIT_HOST_NIF=1` whenever you compile in another environment:

```console
$ export EGIT_HOST_NIF=1
$ mix deps.get
$ mix deps.compile egit --force
```

Without it everything compiles, but the repo doesn't start: it stops with
`:nif_not_loaded`.

CI runs on Ubuntu. Fedora and macOS are not tested.

## More

- [CHANGELOG.md](CHANGELOG.md): what each version changes.
- [docs/yaml_codec.md](docs/yaml_codec.md): how plain YAML documents are
  written.
- [CONTRIBUTING.md](CONTRIBUTING.md): running the tests, proposing a change.

## License

[Apache-2.0](LICENSE).
