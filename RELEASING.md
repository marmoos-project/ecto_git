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
4. `scripts/release.sh check v<version>` says whether the two agree.
5. Commit, push to `master`, and wait for CI.
6. `git tag -a v<version> -m "ecto_git <version>"`, then
   `git push origin v<version>`.
7. **Approve the version on hex.pm within 7 days.** Until then nobody else sees
   it, and after that it expires: run the workflow again.

The tag starts `release.yml`. It makes the check of step 4, runs CI, sends the
package and its docs to Hex, and creates the GitHub release from the changelog's
section. The GitHub release doesn't wait for the approval.

Publishing needs egit on Hex: Hex refuses a package that depends on a git
repository. A tag pushed before that fails at the publishing job, and makes no
GitHub release.

## A bad version

- Not approved yet: reject it on hex.pm.
- Published less than an hour ago (24 hours for the very first version):
  `mix hex.publish --revert <version>`.
- Later: `mix hex.retire ecto_git <version> invalid --message "<why>"`. It can
  still be downloaded, with a warning.

In every case the tag stays, and the fix is a new version.

## The first version

Hex doesn't let a workflow create a package. So, once:

1. Do steps 1 to 5. Then, on that commit, `mix hex.build --unpack` to look at
   what is in the package, and `mix hex.publish`. hex.pm may ask for an approval
   here too: go on once the version shows on <https://hex.pm/packages/ecto_git>.
2. On hex.pm, with two-factor authentication on: the package's Settings, Workload
   identities. Repository owner `marmoos-project`, repository `ecto_git`,
   workflow `release.yml`, environment `hex`.
3. On GitHub: an environment named `hex`, for tags `v*` only. Without that rule, a
   branch could publish with its own version of the workflow.
4. Push the tag. The workflow finds the version on Hex, and only creates the
   GitHub release.

There is no key to store. If a `HEX_API_KEY` is added to the workflow one day, it
takes the place of the workload identity.
