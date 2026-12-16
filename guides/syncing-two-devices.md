# Syncing two devices

Ada writes on a laptop and on a phone, each with its own copy of the notebook,
often offline. A server holds a third copy, and the two devices meet there. This
guide plays all three on one machine, up to the case where both have written.

## The server

A bare repository in a directory is enough for now. Its branch is `main`, as on
most servers:

```console
$ git init --quiet --bare --initial-branch=main server/ada.git
```

## The two devices

In real life, they run the same application with the same repo. Here, they are
two repos:

```elixir
defmodule Notebook.Laptop do
  use Ecto.Repo, otp_app: :notebook, adapter: GitStore.Adapter
end

defmodule Notebook.Phone do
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
  end
end
```

```elixir
alias GitStore.GitRepo
alias Notebook.{Laptop, Note, Phone}

options = [flat: true, initial_branch: "main", author: {"Ada", "ada@example.com"}]

{:ok, _pid} = Laptop.start_link([path: Path.expand("laptop")] ++ options)
{:ok, _pid} = Phone.start_link([path: Path.expand("phone")] ++ options)
```

`initial_branch: "main"` matters. A new repository starts on `master` otherwise,
and the server would then have the notes on a branch that nobody looks at: the
phone would get an empty notebook, without an error.

The option came after v0.1.5. With that version, set it in git, on each machine:
`git config --global init.defaultBranch main`.

## The laptop sends

The laptop has a note. `add_remote/3` tells its notebook where the server is,
and `push/3` sends the commits:

```elixir
Laptop.insert!(%Note{slug: "tides", title: "Tides"}, prefix: "notebook-ada")

server = "file://" <> Path.expand("server/ada.git")

{:ok, laptop} = GitRepo.read(Path.expand("laptop/notebook-ada"))
{:ok, laptop} = GitRepo.add_remote(laptop, "origin", server)
:ok = GitRepo.push(laptop)
```

## The phone receives

The phone has nothing yet. `checkout/4` clones the notebook:

```elixir
{:ok, phone} =
  server
  |> URI.new!()
  |> GitRepo.init()
  |> GitRepo.checkout(Phone, Notebook)

{:ok, [%Note{slug: "tides"}]} =
  GitStore.load(Phone, Notebook, :notes, prefix: "notebook-ada")
```

The prefix comes from the layout, `notebook`, and from the last part of the
address, `ada.git`.

From then on, `pull/3` gets what is new:

```elixir
Laptop.insert!(%Note{slug: "stars", title: "Stars"}, prefix: "notebook-ada")
:ok = GitRepo.push(laptop)

:ok = GitRepo.pull(phone)
{:ok, %Note{title: "Stars"}} =
  GitStore.read(Phone, Note, "notes/stars.md", prefix: "notebook-ada")
```

## Both write

The laptop writes and pushes. The phone, offline, writes too:

```elixir
Laptop.insert!(%Note{slug: "birds", title: "Birds"}, prefix: "notebook-ada")
:ok = GitRepo.push(laptop)

Phone.insert!(%Note{slug: "shells", title: "Shells"}, prefix: "notebook-ada")
```

Back online, the phone can't push, because the server has a commit that it
lacks:

```elixir
{:error, {:git, _message}} = GitRepo.push(phone)
```

The message is for a log. Don't look for a reason in it: pull, and the answer is
clear.

```elixir
{:error, :diverged} = GitRepo.pull(phone)
```

Each side has a commit that the other lacks. The library doesn't write merge
commits, so it stops there. The phone's notes are as they were, and what the
server has is fetched, as `origin/main`.

## With a `git` command

Replay the phone's commits after the server's. The two devices wrote different
files, so git needs no help:

```console
$ git -C phone/notebook-ada rebase --quiet origin/main
$ git -C phone/notebook-ada log --format=%s
insert notes/shells.md
insert notes/birds.md
insert notes/stars.md
insert notes/tides.md
```

```elixir
:ok = GitRepo.push(phone)
:ok = GitRepo.pull(laptop)

{:ok, notes} = GitStore.load(Laptop, Notebook, :notes, prefix: "notebook-ada")
["birds", "shells", "stars", "tides"] = Enum.map(notes, & &1.slug)
```

If both had changed the same lines of a note, the rebase would stop on a
conflict, and someone would have to choose.

## Without one

A phone has no `git` command. There, start again from the server's copy, and
bring back what it doesn't have. Both write once more:

```elixir
Laptop.insert!(%Note{slug: "clouds", title: "Clouds"}, prefix: "notebook-ada")
:ok = GitRepo.push(laptop)

Phone.insert!(%Note{slug: "waves", title: "Waves"}, prefix: "notebook-ada")
{:error, :diverged} = GitRepo.pull(phone)
```

Put the phone's notebook aside, and check it out again. With `flat: true`, the
one that is aside is a repository like the others, under another prefix:

```elixir
File.rename!(phone.path, Path.expand("phone/unsent"))

{:ok, phone} =
  server
  |> URI.new!()
  |> GitRepo.init()
  |> GitRepo.checkout(Phone, Notebook)
```

Then move the notes that the server never had, and push:

```elixir
{:ok, waves} = GitStore.read(Phone, Note, "notes/waves.md", prefix: "unsent")

{:ok, _waves} =
  GitStore.move(Phone, waves, {:prefix, "notebook-ada"}, message: "Add the note on waves")

:ok = GitRepo.push(phone)
File.rm_rf!("phone/unsent")
```

```console
$ git -C phone/notebook-ada log -3 --format=%s
Add the note on waves
insert notes/clouds.md
insert notes/shells.md
```

In an application:

- **Nothing must write to the notebook** between the rename and the end of the
  checkout.
- If the checkout fails, rename the directory back. Nothing is lost, and you can
  try again later.
- **Keep a list of what you haven't pushed.** The two copies don't say who is
  right: a note that only the phone has may be new, or deleted on the laptop.
  A note changed on the phone is in both, so `move/4` answers
  `{:error, :exists}`, and `replace: true` takes the phone's.

This needs a version after v0.1.5. With that one, the checkout that follows the
rename times out until the application restarts.

## Keep it rare

Both ways cost something. Better not to need them:

- Pull when the application starts and before a series of writes, and push right
  after.
- Give each device, or each person, a notebook that only they write to. The
  others read it. See [Several repositories](several-repositories.md).

## A real server

Only the address changes: `https://example.com/ada.git`. `checkout/4`, `push/3`
and `pull/3` take what the server asks for:

- `:credentials`, for example `%{type: :token, token: token}`;
- `:headers`, for a server that wants its own:
  `["Authorization: Bearer " <> token]`.

A server can also refuse a push for its own reasons, such as a protected branch.
That is `{:error, {:rejected, refs, messages}}`, with what it said. See
`GitStore.GitRepo` for this, the timeouts and the progress of a transfer.
