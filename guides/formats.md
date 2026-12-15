# Formats

A document is a file that people read and edit too. This guide shows the two
formats, what they do to your values, and what happens when someone edits a file
by hand.

## Markdown

It is the default: the fields in YAML between two `---` lines, sorted by name,
then the body.

```elixir
defmodule Notebook.Repo do
  use Ecto.Repo, otp_app: :notebook, adapter: GitStore.Adapter
end

defmodule Notebook.Note do
  use GitStore.Schema

  @primary_key {:slug, :string, autogenerate: false}
  document "notes" do
    field :title, :string
    field :written_on, :date
    field :place, :string
    body :text
  end
end

alias Notebook.{Note, Repo}

{:ok, _pid} = Repo.start_link(path: Path.expand("data"), author: {"Ada", "ada@example.com"})

{:ok, _note} =
  Repo.insert(%Note{
    slug: "tides",
    title: "Tides",
    written_on: ~D[2026-06-01],
    text: "High water at noon."
  })
```

```console
$ cat data/notes/tides.md
---
api_version: 1
slug: tides
title: Tides
written_on: 2026-06-01
---
High water at noon.
```

`place` isn't there: a `nil` field is left out. A field you add to a schema later
is `nil` in the files written before.

## YAML

Settings have no text to speak of. `codec:` stores them as plain YAML:

```elixir
defmodule Notebook.Settings do
  use GitStore.Schema, codec: GitStore.Codec.Yaml

  defmodule Reminder do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field :at, :time
      field :text, :string
    end
  end

  @primary_key :singleton
  document "settings" do
    field :language, :string
    field :version, :string
    field :wifi, :string
    embeds_many :reminders, Reminder
  end
end

alias Notebook.Settings

{:ok, _settings} =
  Repo.insert(%Settings{
    language: "en",
    version: "1.10",
    wifi: "yes",
    reminders: [%Settings.Reminder{at: ~T[08:00:00], text: "Tides: check the time"}]
  })
```

```console
$ cat data/settings.yaml
api_version: 1
language: en
reminders:
  - at: 08:00:00
    text: 'Tides: check the time'
version: '1.10'
wifi: 'yes'
```

Embedded schemas are nested. Strings that YAML would read as something else are
quoted: without quotes, `1.10` is the number 1.1, and some readers take `yes` for
true. You get back what you wrote:

```elixir
{:ok, settings} = GitStore.read(Repo, Settings, "settings.yaml")
"1.10" = settings.version
[%Settings.Reminder{at: ~T[08:00:00]}] = settings.reminders
```

A schema with this codec has no `body`. Take it for what is all structure, and
Markdown for what has a text.

## Edited by hand

Open `data/notes/tides.md` in an editor, change the text, and add a key that the
schema doesn't have. Here, with a few lines of Elixir:

```elixir
path = Path.expand("data/notes/tides.md")

edited =
  path
  |> File.read!()
  |> String.replace("title: Tides", "title: Tides\nmood: curious")
  |> String.replace("noon", "one")

File.write!(path, edited)
```

It is a git repository like any other: commit the change with `git`.

```console
$ git -C data commit --quiet --all --message "Correct the time, by hand"
$ git -C data log --format=%s
Correct the time, by hand
insert settings.yaml
insert notes/tides.md
```

The next read has it. The repo doesn't need to be restarted:

```elixir
{:ok, note} = GitStore.read(Repo, Note, "notes/tides.md")
"High water at one." = note.text
```

An update only writes the fields that changed. The key that the schema doesn't
know is still there:

```elixir
{:ok, _note} = note |> Ecto.Changeset.change(title: "Tides at Brest") |> Repo.update()
```

```console
$ cat data/notes/tides.md
---
api_version: 1
mood: curious
slug: tides
title: Tides at Brest
written_on: 2026-06-01
---
High water at one.
```

A file that can't be read is an error, and not a crash:

```elixir
File.write!(path, "---\ntitle: [Tides\n---\n")
{:error, {:invalid_yaml, _message}} = GitStore.read(Repo, Note, "notes/tides.md")
```

In a collection, `GitStore.load/4` stops at such a file, or skips it with
`ignore_errors: true`.

`GitStore.Codec` is the behaviour to implement for another format. Next:
[Several repositories](several-repositories.md).
