# Changelog

Versions follow SemVer, 0.x style: the minor version moves when a public
function or behaviour a consumer relies on is removed or changed, the patch
version for additions, fixes and dependency bumps. How to release:
[docs/releases.md](docs/releases.md).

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
