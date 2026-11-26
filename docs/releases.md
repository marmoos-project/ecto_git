# Releases

git_store is released by tag, so that marmoos_model, marmoos_app and
marmoos_backend pin a version instead of a commit. Global plan:
[plans/library-releases.md](https://github.com/marmoos-project/marmoos_doc/blob/main/plans/library-releases.md)
in marmoos_doc (workstream 21).

## 1. Rules

- A tag is `v<version>`, annotated, on a commit of `master` whose CI
  passed. `version:` in `mix.exs` equals it, and `CHANGELOG.md` has its
  entry. A pushed tag is never moved or deleted: a fix is a new version.
- SemVer, 0.x style: the minor version moves when a public function or
  behaviour that a consumer relies on is removed or changed; the patch
  version for additions, fixes and dependency bumps that change nothing
  visible.
- **egit is pinned by `ref:`** (a commit of its `mob` branch), not by
  `branch:`, so a tag also fixes the libgit2 it was tested with. Consumers
  override egit (its submodules) with the same commit.
- Releasing: set `version:`, write the changelog entry, update the egit
  `ref:` if it moved (and `mix deps.update egit`), push to `master`, wait for
  CI, then `git tag -a v<version> -m "git_store <version>"` and push the
  tag. The user pushes the tag.

## 2. The first release, `v0.1.0`

- `mix.exs` already says `0.1.0`.
- egit: `ref:` the commit marmoos_model's `mix.lock` uses at the time
  (`fe25f82` on 2026-11-26; this repository's own lock is on `9fce751`, older),
  then `mix deps.update egit` and the suite.
- `CHANGELOG.md`, its first entry: what git_store provides (schemas and
  changesets over git, the markdown + YAML front matter and plain YAML
  codecs, references between repositories, LFS medias with
  `GitStore.Media`, transactions over several repositories, moving a
  document with its collections, linked worktrees).
- README's "Installation": `{:git_store, github:
  "marmoos-project/git_store", tag: "v0.1.0"}`, and a pointer to this doc
  for releasing.

## 3. Tasks

- **21.1** — git_store `v0.1.0` is tagged, with a changelog, egit pinned by
  commit and the release rules in this doc. Requires: none. marmoos_model
  21.3 needs it.
