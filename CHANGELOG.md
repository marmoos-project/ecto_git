# Changelog

Versions follow SemVer, 0.x style: the minor version moves when a public
function or behaviour a consumer relies on is removed or changed, the patch
version for additions, fixes and dependency bumps. How to release:
[docs/releases.md](docs/releases.md).

## 0.1.4

- `:progress` on `GitStore.GitRepo.checkout/4`, `pull/3` and `push/3`:
  `{pid, ref}`, passed to egit, which sends `pid` the progress of the clone,
  fetch or push while it runs. Without it nothing is sent.
- egit bumped to `79f67d8` (egit 10.40: transfer progress).

## 0.1.3

- egit bumped to `6dc4b67`. (`mix.exs` still said `0.1.2` at this tag.)

## 0.1.2

- **Fix (speed)**: `GitStore.Codec.FrontMatter.protect_strings/1` checks the
  strings Ymlr writes plain in one YAML parse instead of one each. Writing
  a document of thousands of strings took seconds (Marmoos' Safetics
  checklist: 1.5 s for its 42 catalogs, 79 ms now). The output is
  byte-identical.
- `GitStore.Schema.to_document/1`: a document's mapping as `decode/1` reads
  back what `dump/1` writes, without writing and parsing it.

## 0.1.1

- **Fix**: the YAML writers (`GitStore.Codec.Yaml`, and front matter in
  `GitStore.Codec.FrontMatter`) quote strings that yamerl would read back as
  something else. Ymlr wrote `1.`, `.5` or `1.e3` plain, which came back as
  floats. Each string Ymlr would write plain is now decoded on its own, and is
  single-quoted if it does not decode to itself.
- `GitStore.Codec.FrontMatter.protect_strings/1`, public, so code writing
  YAML with Ymlr directly can apply the same quoting.

## 0.1.0

First tagged release.

- **Schemas** (`GitStore.Schema`): Ecto-style documents and collections
  stored as files in a git repository, with changesets; collections may sit
  in their own directory (`:dir`); `GitStore.Timestamp` fields.
- **Repos** (`GitStore.Schema.Repo`, `GitStore.GitRepo`): several
  repositories under one root, each addressed by its prefix; commits signed
  with an `:author`; transactions over several repositories, committed in
  the order they were first written to (not atomically). Remotes are
  reached over HTTPS with credentials and extra HTTP headers, which LFS
  requests carry too.
- **Codecs**: markdown with a YAML front matter (the default), and plain YAML
  files (`GitStore.Codec.Yaml`). An empty body reads as `nil`.
- **References** (`GitStore.Reference`): a field pointing at another
  repository, by its origin URL, checked out or not.
- **Medias**: LFS pointers in git and their objects in a local cache, with
  the LFS batch API for upload and download (`GitStore.Media`,
  `GitStore.LFS`, the default transfer over `Req`, optional).
- **Moving documents** with their collections to another collection or
  another repository (`GitStore.move/4`), LFS objects copied between
  repositories.
- **Linked worktrees** read and written like any checkout.
- egit is pinned to commit `fe25f82` of its `mob` branch.
