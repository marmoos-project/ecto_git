# GitStore

GitStore app provides Ecto-style structures and adapter for storing data in a git repository.

GitStore handle multiple git repositories with relations between them.

## Concepts

### Codec

Structured file are dumped / loaded with custom codec : mardown (with yaml frontmatter), yaml, JSON, ...

Default is markdown with yaml frontmatter.

### Node

A node defines an Ecto schema that is stored in a git repository. 

```elixir
git_node "task" do
  field ...

  collection :comments, TaskComment
end
```

A node can define a collection, ~ie~ a list of objects of a given schema. This is represented by a `has_many` Ecto relationship.

In reverse, node's parent is defined with `parent` macro (a `belongs_to` relationship underneath).

### Root

Root defines the root node, ~ie~ schema stored at the root of the repository, in a special file called `meta` (by default, can be overriden with `@path` module attribute).

```elixir
@path "root"

root "<source>" do
  field ...
  field ...

  collection :logbook, OtherSchema
end
```

As for other nodes, source is used to name the git working tree inside GitStore root directory.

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

