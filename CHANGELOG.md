# Changelog

Versions follow SemVer, 0.x style: the minor version moves when a public
function or behaviour a consumer relies on is removed or changed, the patch
version for additions, fixes and dependency bumps. How to release:
[docs/releases.md](docs/releases.md).

## 0.2.2

- **The consensus on a git server** (`GitStore.Consensus`, `remote: nil`):
  for a writer whose repositories are the git server's own, the ones
  others push to (marmoos_backend). Nothing is pushed before an offer or an
  announcement, the claimant fetching from that repository; the branches
  and `main` others announce are read from its own refs, where their pushes
  put them. Before, such a writer's every handover failed on the missing
  remote and fell back to "token kept".
- **Fix**: a writer following an announced `main` rebuilds its writer branch
  only when that branch is not on `main` already, instead of on every
  announcement of a `main` it has.

## 0.2.1

Tests only, no library change: the library is the same as 0.2.0's, and
`mix.exs` still says `0.2.0` at this tag. The consensus integration tests
wait for a whole follow (main, then the rebuilt writer branch) instead of
racing it, and the test suite compiles without type warnings.

## 0.2.0

**The consensus**, opt-in: at most one writer of a repository writes its
`main` at a time, the one holding its token; the others write their own
branch, integrated by the holder. Without a `GitStore.Consensus` service and
`consensus:` in the repo config, nothing changes. Design:
[docs/consensus.md](docs/consensus.md).

- **Collision sensibility** of schemas and places: `collision:` and
  `rekey:` options on `use GitStore.Schema`, `collection/3`, the new
  `document/3` and `repo/3`, inferred when absent;
  `GitStore.Schema.collision/1`, `rekey?/1`;
  `GitStore.Consensus.Sensibility` resolves them for a path.
- **The token**: `GitStore.Consensus.Token`, its record in `.git/config`
  (`GitStore.Consensus.Record`), and its moves written in `main`'s history
  as commits with trailers (`GitStore.Consensus.History`, `holder/2`,
  `adopt/3`).
- **The service**, `GitStore.Consensus`: `intent/3`, `write/4`, claims
  and the four-message handover (`answer/3`, a release policy), `adopt/2`,
  `status/2`, integration of writer branches (`integrate/3`, `resolve/5`,
  rekeying colliding `:free` documents), writers following `main`,
  takeover of a lost holder (`take_over/2`) and the stale holder it
  leaves, `announce/2`, events (`subscribe/2`).
- **Transports**: the `GitStore.Consensus.Transport` behaviour,
  `GitStore.Consensus.Message` (JSON-able, packs beside), and
  `GitStore.Consensus.Transport.Local` for tests.
- **The adapter**, with `consensus: MyApp.Consensus`: what a transaction
  wrote is checked against the branch checked out before anything is
  committed (`{:error, {:consensus, sensibility, paths}}`, or
  `GitStore.Consensus.Refused` outside a transaction); every commit carries
  its trailers; a repository it creates starts on the service's `main`,
  held by its creator.
- **`GitStore.GitRepo`**: writer branches (`create_branch/3`,
  `checkout_branch/2`, `push_branch/4` with `force:`, `fetch_ref/4`,
  `reset_branch/3`, `resolve/2`, `add_worktree/3`), cherry-picks keeping
  their author (`cherry_pick/3`, `rebuild/4`), trailers (`trailers/1`,
  `with_trailers/2`), packs (`pack/3`, `unpack/3`), config
  (`get_config/2`, `put_config/3`, `delete_config/2`), commits
  (`commit_empty/3`, `commit_files/4`, `commit_info/2`, `commits/3`,
  `changes/3`, `read_file/3`, `log/2`). `current_branch/1` reads a linked
  worktree's.
- egit is pinned to commit `6dc4b67` of its `mob` branch (pack builder
  and indexer, refs set without a checkout, commits with an author, empty
  commits, config deletion, linked worktrees, and the index read again
  when another process changed it).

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
