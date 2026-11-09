# GitStore: implementation plan

GitStore is the generic layer that `marmoos_model` already implements under
`Marmoos.Model.*`: Ecto schemas stored as files in git repositories, related
through directories and submodules. The plan is to **lift that code out
first, unchanged**, and only then add the concepts in `README.md` (codec, node,
root, collection, reference) on top of it. Every step keeps both projects'
test suites green.

## Open questions (to settle before phase 3)

These are inconsistencies between `README.md` and what `marmoos_model` does
today. Each has a recommendation. Details are under
[Inconsistencies](#inconsistencies).

1. **Where does a repository live?** README: the root's *source* names the
   working tree. Model: the Ecto *prefix* (instance id) names it, in a flat
   root. Recommended: keep the prefix. Optionally group by source
   (`<root>/<source>/<id>`), but that changes the submodule URLs.
2. **`__name__`, `__parent__`, `__repo__` as virtual fields.** Ecto never
   passes virtual fields to the adapter, so `update`/`delete` could not find
   the file. Recommended: keep `dir` as a real primary-key field that is not
   stored, use `__meta__.prefix` for the repository, and expose names through
   functions (`GitStore.path/1`, `GitStore.repo/1`).
3. **`{:reference, Ship}` as a field** holding origin, remotes and `head`, or
   gitlinks plus `.gitmodules` as today? Recommended: gitlinks stay the
   storage. `Reference` is the *loaded* value, and `head` is local state that
   is never written.
4. **DSL names.** `node` clashes with `Kernel.node/0,1` and `@path` with the
   `:path` primary key. Recommended: `document`/`root` (or keep `schema`), and
   `@root_file`.

## Phase 0: bootstrap

- [ ] `git init` git_store (it is not a repository yet), with `.formatter.exs`,
      credo, and CI copied from `marmoos_model`.
- [ ] `mix.exs`: add `elixirc_paths(:test)` with `test/support`, and `docs`.
      Keep the deps (ecto, egit, yaml_elixir, ymlr, mime, stream_data).
      `signalk_client` stays in the model.
- [ ] Remove the `hello/0` stub and its test.

## Phase 1: lift and rename (mechanical, no behaviour change)

Copy the files across (different repositories, so note the source commit in
the commit message), rename the modules, and fix references. No API changes in
this phase.

| From (`marmoos_model`) | To (`git_store`) | Notes |
|---|---|---|
| `Marmoos.Model.Schema` | `GitStore.Schema` | `schema/2`, `body/1`, `dir/1`, relations, `dump/1`, `load/2` |
| `Marmoos.Model.Git` | `GitStore` (or `GitStore.Git`) | `read/4`, `load/4`, `preload/4`, `link/5`, `unlink/5`, `write/2` |
| `Marmoos.Model.Git.Adapter` | `GitStore.Adapter` | Schema, Storage, Transaction |
| `Marmoos.Model.Git.Adapter.Keeper` | `GitStore.Adapter.Keeper` | |
| `Marmoos.Model.Git.Gitmodules` | `GitStore.Gitmodules` | |
| `Marmoos.Model.Formatter` | `GitStore.Formatter` | becomes `GitStore.Codec` in phase 2 |
| `Marmoos.Model.Formatter.Markdown` | `GitStore.Formatter.Markdown` | |
| `Marmoos.Model.FrontMatter` | `GitStore.FrontMatter` | |
| `Marmoos.Model.Media` | `GitStore.Media` | `medias_path` made generic in phase 5 |

These stay in `marmoos_model`: Voyage, Ship, User (+ cards, Link), Persona,
Task (+ Comment), Maintenance (+ Comment), LogEntry, `Signalk`,
`Schema.Utils.when_valid/2` (a changeset helper, not storage), and the
StreamData generators.

Tests:

- [ ] Move the generic ones: `schema_test`, `dir_layout_test`, `path_key_test`,
      `relations_test`, `git_test`, `media_test`, `front_matter_test`, and all of
      `test/.../git/*`. They already define local schemas.
- [ ] `formatter/markdown_test.exs` uses `LogEntry`: rewrite it with a local
      schema before moving it.
- [ ] Keep `task`, `log_entry`, `signalk`, `model`, `persona` and `generators`
      tests in the model.
- [ ] Factor the per-test tmp repo setup (repeated across the adapter tests)
      into `GitStore.Case` in `test/support`, and export it for consumers
      (`marmoos_model` tests use it too).

Switch `marmoos_model` over:

- [ ] `{:git_store, path: "../git_store"}`. Drop `egit`, `yaml_elixir`, `ymlr`
      and `mime` as direct deps if nothing else uses them.
- [ ] `use Marmoos.Model.Schema` → `use GitStore.Schema` in every model. Or
      keep a 5-line `Marmoos.Model.Schema` that sets Marmoos defaults (see
      phase 6, `api_version`), if per-project defaults are wanted.
- [ ] Move the generic half of `marmoos_model/README.md` (Git adapter, Design
      decisions, Dumpers/loaders, Ecto.Adapter.Schema/Transaction, Media) into
      `git_store/README.md` or module docs. Leave the data layout and the YAML
      schemas in the model README.
- [ ] Both suites green. Tag this as the "pure extraction" commit.

## Phase 2: Codec / Layout split

`Formatter` mixes two jobs: `path/3` (where a document lives) and
`encode`/`decode`/`ext`/`embedded_format` (how it is written). README already
calls the second one *Codec*.

- [ ] `GitStore.Codec` behaviour: `ext/0`, `embedded_format/0`,
      `encode(document, body)`, `decode(binary)`, `body?/0` (YAML and JSON
      have no body).
- [ ] Move path building (`Schema.path/4` today) into the adapter/`GitStore.Layout`.
      It is the same for every codec: `<dir or source>/<pk joined by _>.<ext>`.
- [ ] Codecs: `Markdown` (front matter, default), `Yaml`, `Json`. `body/1` on
      a schema whose codec has no body is a compile error.
- [ ] `use GitStore.Schema, codec: …`, with `formatter:` still accepted
      (deprecated) until the model has switched.

## Phase 3: DSL from README (`node`/`root`/`collection`)

Sugar over the existing macros, not a second implementation:

| README | Expands to (current model) |
|---|---|
| `root "ship" do … end` | `@primary_key {:path, "meta"}` + `schema "/" do … end` |
| `node "tasks" do … end` | `schema "tasks" do … end` |
| `collection :comments, Comment` | `has_many :comments, Comment, layout: :dir` (`:path`, `:path_key`, `:inverse` passed through) |
| `field :ship, {:reference, Ship}` | `belongs_to :ship, Ship, layout: :submodule` (see phase 4) |
| `__parent__` | the `dir/1` field (real primary key field, not stored) |

- [ ] Settle open questions 1, 2 and 4 first.
- [ ] Add the inverse side to the DSL. README has no `belongs_to`, but
      `Git.load/4` of a `belongs_to layout: :dir`, `link/5` and
      `check_inverses/1` all rely on it.
- [ ] Keep `schema/2`, `has_many/3` and `belongs_to/3` working. Marmoos models
      can migrate later or never.

## Phase 4: references

- [ ] `GitStore.Reference` struct: `id` (repository prefix), `url` (from
      `.gitmodules`), `commit` (gitlink sha), `head` (local: `nil` if not
      fetched). Built by `load/4` for `:submodule` relations, in place of
      `{:error, {:not_fetched, id}}` when the caller asks for references only
      (`load(..., as: :reference)`).
- [ ] Decide on remote URLs. `Gitmodules.id/1` only accepts `../<id>` for
      safety. README's "origin url + other remotes" needs either a remotes map
      stored in the *referencing* repository, or the referenced repository's
      own `git remote` config. Recommended: the latter, read when it is
      checked out.

## Phase 5: generic media

- [ ] `GitStore.Media` reads a field named in the root's options
      (`root "ship", media: :medias_path`) instead of hard-coding
      `:medias_path` (`media.ex:219`).
- [ ] Media on non-root documents? Not needed by Marmoos. Leave it out unless
      a use appears.

## Phase 6: versioning

- [ ] `api_version` is a module constant (`@api_version 1` in `Schema`), so
      every schema of every app shares version 1. Make it a `use` option per
      schema.
- [ ] Optional `migrate(version, document) :: {:ok, document}` callback, run by
      `load/2` before `check_api_version`, instead of refusing older
      documents. Write back on next update only (no mass rewrite).

## Phase 7: `Ecto.Adapter.Queryable` (model step 6)

- [ ] `Repo.all(from s in Schema, prefix: id)`: glob the layout's paths,
      decode, and filter/sort/limit in memory. Support `where` on equality and
      comparisons, `order_by`, `limit`/`offset`. Raise on joins.
- [ ] `Repo.get/3` by primary key, which is one file read.
- [ ] Then drop the `prepare_transaction/2` shim in `__before_compile__`.

## Phase 8: sync

egit already exposes `clone`, `fetch`, `pull`, `push` (async, `{:egit, repo, …}`
messages).

- [ ] `GitStore.Sync.fetch_reference/3`: clone a referenced repository next to
      its parent, which turns `{:not_fetched, id}` into a readable repository.
- [ ] `pull`/`push` per prefix, under the root lock (`Adapter.with_lock/2`).
- [ ] Conflict policy on documents. Sorted keys and one document per file
      already minimise conflicts. Define a front-matter-aware merge, or fall
      back to last-writer-wins with a conflict copy.
- [ ] Commit notifications (`:telemetry` or a `Registry`), so the awen
      connector can react to commits without polling.

## Phase 9: consumers

- [ ] `marmoos_app`: delete `MarmoosApp.Git.Adapter` and `MarmoosApp.Git.Repo`,
      and depend on `marmoos_model` (see Inconsistencies, marmoos_app).
- [ ] Path resolution: the app config says `path: {:document, "logbook"}`, and
      the adapter requires an absolute path. Resolve it in the app's
      `Repo.init/2` with `Mob.Storage.dir/1`, so GitStore never depends on Mob.

## Inconsistencies

### README vs marmoos_model

- **Repository naming.** README: "source is used to name the git working
  tree". Model: `<root>/<prefix>`, prefix = instance id. With README's rule,
  two ships would share one working tree. Gitmodules URLs (`../<id>`) assume
  the flat layout.
- **`__name__ = <source>-<id>`.** Model: `<source>/<pk fields joined by _>.<ext>`.
  The source is a *directory*, not a name prefix. Primary keys may hold
  directories (`backlog/1762509600` for tasks), which a `-`-joined name
  cannot express.
- **Virtual `__parent__`/`__repo__`.** These cannot work as virtual fields (see
  open question 2). `__repo__` also duplicates `__meta__.prefix`.
- **Root file.** README: `meta` "by default, can be overridden with `@path`".
  Model: `@primary_key {:path, "meta"}`. Same idea, different spelling. `@path`
  reads like the primary key field.
- **Reference.** README stores origin, remotes and `head` in the field. Model
  stores a gitlink and a `.gitmodules` entry, and allows only relative
  `../<id>` URLs (path-traversal safety, `Gitmodules.id/1`). `head` is
  per-device state, and writing it would create spurious commits and merge
  conflicts.
- **`collection`** has no options in the README, but the model needs
  `:path`, `:path_key` (task comments move with their status) and `:inverse`.
- **Codecs.** README lists YAML and JSON. Only Markdown exists, and `body/1`
  assumes a body section.

### Inside marmoos_model (fix during phase 1)

- README's `Formatter` callback list omits `ext/0` and `embedded_format/0`, and
  mixes `Git.read/3` and `read/4`.
- `Adapter` moduledoc starts with a stub line ("Repository is defined by a
  directory").
- Unique-constraint name is always `"<source>_id_index"`, even when the
  primary key is `path`, and for a root document it gives `"/_id_index"`.
  `check_filters/4` also drops a hard-coded `:id`. Name it after the primary
  key, and document the name since changesets depend on it (`Task`,
  `Comment`, `Card`).
- `storage_down/1` is a silent no-op. Return `{:error, :not_supported}`, or
  implement it for flat roots.
- `Schema.path/4` (layout) lives in `Schema` but is only called through the
  formatter: phase 2 fixes this.

### marmoos_app

- `MarmoosApp.Git.Adapter` is an older, partial copy: it starts `Egit.Repo`
  directly, which clashes with egit's own supervisor registering by path (the
  reason `Keeper` exists). It also has no Schema behaviour and uses
  `Mob.Storage` inside the adapter.
- `MarmoosApp.Logbook.Entry` calls `FrontMatter.parse/1` and aliases
  `MarmoosApp.Logbook.Repo`, and neither exists.
- The app README's "data model" (commit `e63ff31`) is stale against the
  model README: `crew/<uuid>.yaml`, a Persona repository, string `version`
  instead of integer `api_version`, comments inlined as `---` sections,
  `<yyyy>/<mm>/<dd>` paths. Replace it with a link to `marmoos_model/README.md`.
- `awen/docs/arch.md` talks of "the logbook/maintenance git repo" (singular).
  There is one repository per Voyage/Ship/User now.

## Improvements (beyond the README)

- **Pathspec commits in egit.** The adapter commits the whole index and relies
  on the global lock. A pathspec commit would make it safe alongside other
  writers, such as sync and awen.
- **Telemetry** spans on read, write, commit and transaction, as Ecto's own
  adapters emit.
- **Compile-time layout check.** Detect overlapping relation directories
  across schemas sharing a repository, not just within one schema
  (`check_paths!/2`).
- **`Git.load/4` pagination** lists and sorts the whole directory on each
  call. That is fine for logbooks of a few thousand entries. If it grows, keep
  ids sortable and read the tree from `HEAD` via egit instead of `File.ls`.
- **Second-resolution ids** collide within one second. This is deliberate and
  accepted (the changeset reports it), so do not "fix" it in the extraction.
- **Property tests.** The model's StreamData generators prove round-trips for
  every model schema. Add a generic generator (random schema × random struct
  → `dump`/`load` identity) to GitStore's own suite.
