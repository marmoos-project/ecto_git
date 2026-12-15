# Changelog

All notable changes to this project are listed here, in the format of
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

Versions follow [SemVer](https://semver.org), in its 0.x form: the minor
version moves when something you rely on changes or goes, the patch version
for additions and fixes. See
[RELEASING.md](https://github.com/marmoos-project/ecto_git/blob/master/RELEASING.md).

## [Unreleased]

### Changed

- **A new repository starts on `master`, whatever git's `init.defaultBranch`
  says.** Name another branch with the new repo option `:initial_branch`. This
  changes something for you if `init.defaultBranch` is set on your machines:
  set `:initial_branch` to the same name to keep it. Existing repositories keep
  their branch.

### Added

- `:initial_branch`, an option of the repo config: the branch that a repository
  starts on. Name the one your server has, often `main`: a repository pushed on
  another branch is checked out empty by the next device.
- Elixir 1.19 is supported.
- HexDocs, with an example at the top of the main modules.
- Seven guides, from a first note to two devices that share a notebook.
- `mix format` keeps `document`, `repo`, `collection` and `body` without
  parentheses in a project that has `import_deps: [:git_store]` in its
  `.formatter.exs`.

### Fixed

- `GitStore.GitRepo.checkout/4` clones again a repository whose directory was
  removed or renamed while the application runs. It waited for its whole
  `:timeout` before, every time, until the application restarted.
- `checkout/4`, called again after a timeout, or twice at once, waits for the
  clone that is running and uses it.
- An insert creates again a repository whose directory was removed. It raised
  `cannot create git repository`.

## [0.1.5] - 2026-12-15

No code change since 0.1.4.

### Added

- The Apache-2.0 licence.

### Changed

- The repository is now `marmoos-project/ecto_git`. Its old address,
  `marmoos-project/git_store`, redirects here. The OTP application is still
  `:git_store`, and the modules are still `GitStore.*`.

## 0.2.0 to 0.2.2

Tags of an experiment, since abandoned. They are not on `master`, and no later
version contains them. Don't use them.

## [0.1.4] - 2026-12-04

### Added

- Progress of network operations: `GitStore.GitRepo.checkout/4`, `pull/3` and
  `push/3` take `:progress`, a `{pid, ref}`, and `pid` receives messages while
  git transfers.

## [0.1.3] - 2026-12-03

### Changed

- egit updated, with HTTPS on iOS. `mix.exs` still says `0.1.2` at this tag.

### Fixed

- A write could undo what the `git` command had committed or staged in the same
  repository while the repo was running (egit).

## [0.1.2] - 2026-11-30

### Added

- `GitStore.Schema.to_document/1`: a document as a plain map, as its file would
  be read back, without writing or parsing it.

### Fixed

- Writing a document of thousands of strings took seconds. The strings are now
  checked in one parse instead of one each, and the files are the same to the
  byte.

## [0.1.1] - 2026-11-29

### Added

- `GitStore.Codec.FrontMatter.protect_strings/1`, for code that writes YAML with
  Ymlr itself and wants the same quoting.

### Fixed

- Strings such as `1.`, `.5` or `1.e3` were written without quotes and read back
  as numbers. They are now quoted, in front matter and in plain YAML.

## [0.1.0] - 2026-11-26

First tagged version.

### Added

- Schemas (`GitStore.Schema`): documents and collections stored as files in a
  git repository, with Ecto's changesets. A collection may name its directory
  (`:dir`), and `GitStore.Timestamp` gives keys made from the creation time.
- Repositories (`GitStore.Schema.Repo`, `GitStore.Adapter`): several under one
  root, each chosen by its prefix. Commits are signed with an `:author`.
  Transactions may write to several repositories, committed in the order they
  were first written to, not atomically. Linked worktrees work as any checkout.
- Codecs: Markdown with a YAML front matter, the default, and plain YAML
  (`GitStore.Codec.Yaml`).
- References (`GitStore.Reference`): a field that points at another repository
  by its address, checked out or not.
- Sync (`GitStore.GitRepo`): checkout, push and pull over HTTPS, with
  credentials and extra HTTP headers.
- Medias (`GitStore.Media`, `GitStore.LFS`): files of a document or a
  repository, the large ones as git LFS pointers with their content in a local
  cache. The default transfer uses Req, which is optional.
- Moves (`GitStore.move/4`): a document and its collections go to another
  collection or repository.

[Unreleased]: https://github.com/marmoos-project/ecto_git/compare/v0.1.5...master
[0.1.5]: https://github.com/marmoos-project/ecto_git/compare/v0.1.4...v0.1.5
[0.1.4]: https://github.com/marmoos-project/ecto_git/compare/v0.1.3...v0.1.4
[0.1.3]: https://github.com/marmoos-project/ecto_git/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/marmoos-project/ecto_git/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/marmoos-project/ecto_git/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/marmoos-project/ecto_git/releases/tag/v0.1.0
