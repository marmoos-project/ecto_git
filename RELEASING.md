# Releasing

For maintainers.

## Rules

- A version is an annotated tag, `v<version>`, on a commit of `master` whose CI
  passed. It equals `@version` in `mix.exs`, and `CHANGELOG.md` has a dated
  section for it.
- **A pushed tag is never moved or deleted.** A fix is a new version.
- SemVer, in its 0.x form. The minor version moves when a public function, a
  behaviour or the format of the files changes in a way that users have to
  adapt to. The patch version moves for additions, fixes and dependency
  updates.
- `0.2.0` to `0.2.2` are taken by tags of an abandoned experiment. The minor
  version after 0.1 is 0.3.
- egit is pinned to a commit (`ref:` in `mix.exs`), so that a tag fixes the code
  it was tested with. A project that overrides egit uses the same commit.

## Steps

1. If egit moved: its `ref:` in `mix.exs`, `mix deps.update egit`, the suite.
2. Set `@version` in `mix.exs`, and the tag in the README and in
   `guides/getting-started.md`.
3. In `CHANGELOG.md`, rename `Unreleased` to the version and its date, open a new
   `Unreleased`, and update the links at the end.
4. Commit, push to `master`, and wait for CI.
5. `git tag -a v<version> -m "ecto_git <version>"`, then
   `git push origin v<version>`.
