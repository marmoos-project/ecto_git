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

## Installation

If [available in Hex](https://hex.pm/docs/publish), the package can be installed
by adding `git_store` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:git_store, "~> 0.1.0"}
  ]
end
```

Documentation can be generated with [ExDoc](https://github.com/elixir-lang/ex_doc)
and published on [HexDocs](https://hexdocs.pm). Once published, the docs can
be found at <https://hexdocs.pm/git_store>.

