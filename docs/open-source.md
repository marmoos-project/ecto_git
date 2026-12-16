# Publishing GitStore on Hex

**State:** proposed. How this repository becomes a package that people can
find, understand and install. Once done, what lasts is in the README, the
guides and `RELEASING.md`, and this file is removed.

## 1. What is published

- **The name.** On Hex, `git_store` belongs to another package, whose OTP
  application has the same name. This one is `ecto_git`: the repository, the
  package and the application. Modules stay `GitStore.*`. The README says so
  early: one installs `:ecto_git` and uses `GitStore`. The repository was
  called `git_store` until 2026-12-15, and GitHub redirects its old address.
  The application is `:git_store` until 0.3.0.
- **egit from Hex.** Hex refuses git dependencies, so the first publication
  waits for an [egit](https://github.com/saleyn/egit) release with the
  process layer (`git_repo`, saleyn/egit#21) and refused pushes
  (saleyn/egit#20). GitStore then calls `:git_repo` and `:git` in place of
  `Egit.*`: egit's package is built by rebar3 and has no Elixir module.
- **The first version is 0.3.0.** Users adapt to a new egit, a new
  application name (`config :ecto_git, :lfs_transfer`) and the first branch
  (below). `v0.2.0` to `v0.2.2` are tags of an abandoned
  experiment, not on `master`.
- **A new repository starts on `master`**, or on the branch named by the repo
  option `:initial_branch`. Before 0.3.0 it starts on git's
  `init.defaultBranch`, so on a branch that depends on the machine. The
  option applies to every repository the Ecto repo creates (the root, or
  each prefix), and not to existing ones or to checkouts, which follow the
  server's `HEAD`.
- **Elixir `~> 1.19`**, down from `~> 1.20`: the suite passes on 1.19.5 with
  OTP 28 (285 tests). Nothing older was tried.

## 2. `mix.exs` and HexDocs

- `package`: `licenses: ["Apache-2.0"]`, links to GitHub and the changelog,
  `files` limited to `lib`, `guides`, `mix.exs`, `.formatter.exs`, `README.md`,
  `CHANGELOG.md`, `LICENSE`. `description` and `source_url` set.
  `.formatter.exs` exports `locals_without_parens` for `document`, `repo`,
  `collection` and `body`, so that users' schemas format as ours do.
- `ex_doc` in `:dev` only. `main: "readme"`, `source_ref: "v#{@version}"`,
  extras: README, the guides, the changelog.
- Modules in groups:

  | Group | Modules |
  |---|---|
  | (top) | `GitStore`, `GitStore.Adapter` |
  | Schemas | `GitStore.Schema`, `.Document`, `.Repo`, `.Collection`, `GitStore.Reference`, `GitStore.Timestamp` |
  | Medias | `GitStore.Media`, `GitStore.LFS`, `.Pointer`, `.Transfer`, `.Transfer.Req` |
  | Sync | `GitStore.GitRepo` |
  | Codecs | `GitStore.Codec`, `.Markdown`, `.Yaml`, `.FrontMatter` |

- `GitStore.Container` and the worker behind `GitStore.GitRepo` are internal:
  hidden from the docs, unless the published docs need to link to them.
- CI runs `mix docs --warnings-as-errors`, so a broken reference fails.

## 3. README

Rewritten: today's has a field type that no longer exists and a JSON codec
that never did. In order:

1. One sentence: an Ecto adapter that stores each record as a Markdown or
   YAML file in a git repository, and each write as a commit.
2. The smallest example: a schema, an insert, then the file and `git log`.
3. When to use it, and when not: no queries (`Repo.all`, `Repo.get` and
   `Ecto.Query` don't exist here: a document is read by its path or its
   collection), one transaction at a time per root, no merge commits.
4. Installation, with libgit2 and `pkg-config` per system.
5. Links to the guides, the changelog and the licence.

## 4. Guides

Seven pages in `guides/`, one idea each, read in a few minutes. All use the
same small domain, a **notebook**, so that each page adds only its subject.
Each shows the files or the history git ends up with: that is what makes the
library clear.

| Guide | What it builds | Shows |
|---|---|---|
| Getting started | a `Note` with a title and a body | the repo and its `:path` (absolute), `:author`; insert with `:message`, read, update, delete; the file, `git log` |
| Laying out a repository | a `Notebook`: its settings and its notes, each with comments | `repo`, `document`, `collection`, a singleton, `cast_parent/3`, `load/4`, `preload/4`; the tree of files; renaming a note moves its comments |
| Formats | the same settings as Markdown, then as YAML | `codec:`, the front matter, what is quoted, editing a file by hand and reading it back |
| Several repositories | a notebook per person, side by side | `flat: true`, `:prefix`, a `Reference` from one notebook to another |
| Transactions and moves | archive a note, then move it to another notebook | one commit for several writes, rollback, `move/4`; what happens when a commit fails between two repositories |
| Photos and large files | photos on a note | a media collection, `put`, `list`, `get`; `lfs_threshold` and the pointer git holds; `fetch` |
| Syncing two devices | a laptop and a phone sharing a notebook through a bare repository | `add_remote`, `push`, `checkout`, `pull`; both write, the push is refused, the pull is `{:error, :diverged}`, and what to do then |

Tried on 0.1.4, in scratch scripts, and working as the table says: the first
guide, the second, the prefixes, the rollback, a move to another repository, a
photo stored as a pointer, and the two-device sync. Not tried that way: the
`Reference`, a move to another collection, `fetch`. Two things that
the guides must say, as they surprise:

- a relative `:path` raises: the guides use `Path.expand/1`;
- if the server's `HEAD` names another branch than the one pushed, a checkout
  is empty. The sync guide sets `initial_branch: "main"`, as its server has.

**The guides are the tests.** `test/guides_test.exs` runs the `elixir` blocks
of each guide in order, in a temporary directory, keeping variables and
aliases from one block to the next (`Code.eval_quoted_with_env/3`; tried, it
works). A guide checks itself with matches: `{:ok, note} = …`. The commands of
`console` blocks run too, and print what the guide shows, so that no file or
log goes stale. A block not to be run, such as configuration, follows a
`<!-- not run -->` line. The README is run the same way.

Docs of the main functions (`GitStore.read/4`, `load/4`, `move/4`,
`Media.put/6`, `GitRepo.checkout/4`) each get a short example from the same
notebook, and a link to the guide.

## 5. Changelog

[Keep a Changelog](https://keepachangelog.com) layout: `## [0.3.0] -
2026-…`, sections Added, Changed, Fixed, an `Unreleased` section on top, and
links comparing tags.

- Dates for existing versions, from their tags: 0.1.0 2026-11-26, 0.1.1
  2026-11-29, 0.1.2 2026-11-30, 0.1.3 2026-12-03, 0.1.4 2026-12-04.
- A line for 0.2.0 to 0.2.2: tags of an abandoned experiment, not to be used.
- Reworded for outsiders: what changed for a user, without egit commit ids or
  the names of private projects.
- 0.3.0 opens with how to upgrade from a git dependency.

## 6. Releasing

`docs/releases.md` becomes `RELEASING.md`. A release is a commit that sets the
version and dates the changelog, then a tag `v<version>`, never moved.

`.github/workflows/release.yml`, on a tag `v*`:

1. **check**: the tag equals `mix.exs`'s version and the changelog has a dated
   section for it; then the CI job, shared through `workflow_call`.
2. **publish**: `mix hex.publish --yes` with Hex's
   [Workload Identity](https://hex.pm/docs/workload-identity)
   (`id-token: write`, GitHub environment `hex`, no stored key). Skipped when
   the version is already on Hex, as for the first one, published by hand.
3. **release**: a GitHub release whose text is the changelog section.

Hex stages what CI publishes: a maintainer approves it on hex.pm within 7
days. A bad version can be reverted for one hour (24 hours for a new
package); after that, `mix hex.retire` and a new version.

`ci.yml` runs on `master` and pull requests, not on tags (it failed on
`v0.1.4`), with Elixir 1.19 / OTP 28 and 1.20 / OTP 29, the docs build, and
`mix hex.build` once egit comes from Hex.

## 7. Tasks

- **29.1** — The repository reads as a public project: new README,
  `CONTRIBUTING.md`, the changelog of §5, `RELEASING.md`; references to
  private projects removed from comments, docs and `.credo.exs`; `.claude/`
  no longer tracked. Requires: none.
- **29.2** — `mix docs` builds HexDocs with grouped modules and no warning, and
  `mix.exs` has the package's metadata. Requires: 29.1.
- **29.3** — A reader gets started with a notebook, and CI runs the guides:
  the test of §4, with Getting started, Laying out a repository, and Formats.
  Requires: 29.2.
- **29.4** — The guides cover several repositories, transactions and moves,
  photos, and syncing two devices. Requires: 29.3, 29.5 for the sync guide.
- **29.5** — A new repository starts on `master`, or on the branch its repo
  config names (`:initial_branch`), whatever the machine's git config says.
  Tests run with `init.defaultBranch` set to another branch. Requires: none.
- **29.6** — CI covers pull requests and two Elixir versions, and a tag runs
  the release workflow of §6. Requires: 29.2.
- **29.7** — GitStore runs on egit from Hex, through `:git_repo`, under its
  Hex application name. Requires: 29.6; needs an egit release on Hex.
  `GitStore.Adapter.GitDir.settled?/1` (29.17) has to change with it: during a
  clone, `:git_repo` answers `not_ready` at once instead of making the caller
  wait, and `clone` on a path that has a process is `{error, already_open}`.
  The tests of 29.17 must pass there.
- **29.8** — 0.3.0 is on Hex with its docs, published by hand, and the next
  version is published from its tag. The sync guide's two notes on v0.1.5 go.
  Requires: 29.4, 29.7.
- **29.17** — A repository that was removed, or whose checkout timed out, can be
  checked out again without restarting the application. Requires: none.
