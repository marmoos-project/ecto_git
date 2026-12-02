# GitStore

GitStore app provides Ecto-style structures and adapter for storing data in a git repository.

GitStore handle multiple git repositories with relations between them.

## Concepts

### Codec

Structured file are dumped / loaded with custom codec : mardown (with yaml frontmatter), yaml, JSON, ...

Default is markdown with yaml frontmatter.

### Reference

GitStore provides a specific field type for storing reference to other git repositories, checked out or not.

```elixir
node ... do
  field :ship, {:reference, Ship}
end
```

A `GitStore.Reference` stores:
- git id
- `origin`: origin url
- eventually, other remote urls map
- `head`: `nil` if not checked out, git ref else 

### Moving documents

A document's collections follow it when an update changes its primary key.
To move it elsewhere with the same primary key, `GitStore.move/4`:

```elixir
# To another collection of the same repository: archiving.
{:ok, archived} = GitStore.move(Repo, entry, {:collection, Ship, :archive})

# To the same path in another repository of the root.
{:ok, moved} = GitStore.move(Repo, entry, {:prefix, "equipment-1"})
```

The document moves with its directory (its comments, medias...), in one
commit per repository, or as part of the caller's `Repo.transaction/2`.
Within a repository, files are renamed, and git shows renames. Between
repositories, the LFS object of each moved pointer is copied to the target's
cache, pending upload; an object the source has not cached is refused
(`{:error, {:not_cached, paths}}`) before anything is written. An occupied
target is `{:error, :exists}`, unless `replace: true`.

A transaction commits its repositories in the order it first wrote to each,
not atomically: if one commit fails, those before it keep theirs. A move
between repositories writes the target first, so a failure leaves the
document in both, never in neither.

### Consensus

Opt-in: who writes a repository's `main` when several writers (devices, a
server) share it. At most one writer at a time holds a repository's token
and writes `main`; the others write their own branch, which the holder
integrates. The token moves from writer to writer with the holder's
consent, over transports the application provides; there is no registry.
Whether a writer without the token may write depends on the **collision
sensibility** of what it writes (`:free`, `:branch`, `:forbid`), declared
on the schemas.

An application starts a `GitStore.Consensus` service beside its Ecto repo,
and names it in the repo's config:

```elixir
config :my_app, MyApp.Repo, path: root, flat: true, consensus: MyApp.Consensus

children = [
  MyApp.Repo,
  {GitStore.Consensus,
   name: MyApp.Consensus,
   repo: MyApp.Repo,
   writer: device_id,
   transports: [{MyApp.RelayTransport, []}],
   layouts: [MyApp.Ship],
   release_policy: &MyApp.ask_user/2}
]
```

then writes through `GitStore.Consensus.write/4`, which says where the
write went:

```elixir
{:ok, entry, :main | {:branch, _}} =
  GitStore.Consensus.write(MyApp.Consensus, "ship-1", [LogEntry], fn ->
    MyApp.Repo.insert!(%LogEntry{message: "Cast off"}, prefix: "ship-1")
  end)
```

The moduledocs of `GitStore.Consensus` (options, claims, integration,
takeover, events), `GitStore.Consensus.Transport` and `GitStore.Schema`
("Collision sensibility") are the reference; the design is in
[docs/consensus.md](docs/consensus.md). Without the service and the
`consensus:` option, nothing changes.

## Installation

Not published to Hex. Pin a tag:

```elixir
def deps do
  [
    {:git_store, github: "marmoos-project/git_store", tag: "v0.2.0"}
  ]
end
```

egit is pinned by commit in this `mix.exs`; a project that overrides egit
(for its submodules, to build the NIF) uses the same commit. What each
version changes is in [CHANGELOG.md](CHANGELOG.md), and how a version is
released in [docs/releases.md](docs/releases.md).
