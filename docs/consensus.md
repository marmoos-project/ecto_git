# Consensus: who writes a repository's `main`

Workstream **22**. Global plan:
[plans/consensus.md](https://github.com/marmoos-project/marmoos_doc/blob/main/plans/consensus.md)
in marmoos_doc. This document is git_store's part, and the first phase of
that plan: the generic mechanism. How Marmoos's schemas use it
(marmoos_model), how the backend relays it and checks it at push time,
and how the app asks its user are the next phases and are not designed
here.

**State:** proposed.

## 1. Why

Today git_store commits on whatever branch a repository has checked out,
and `GitStore.GitRepo.pull/3` only fast-forwards. Nothing says who may
write `main`, so each consumer has made its own rule:

- the app's owned repositories are pushed to `main` from every device of
  the owner, and a second phone that wrote meanwhile is stuck in
  `:diverged`, with no way out but a reinstall;
- a shared voyage has a hand-made convention (the skipper pushes
  `user-<id>`, the server merges by hand: `shared/sync.md` §1);
- the backend's web UI writes `main` on the server under a lock.

The goal is one rule, in git_store, for every writer: **at most one writer
of a repository writes its `main` at a time: the one holding its token**.
Every other writer writes on its own branch, which is folded into `main`
when that is safe, and left for a person to merge when it is not. Whether
a writer without the token may write at all depends on how bad a collision
would be for what it writes: the **collision sensibility** of the schemas
involved.

**The token is held, and handed over, by the writers themselves.** No
server records who holds it. A writer that wants it asks the holder; the
holder (its user) accepts or refuses, and hands it over. A server is a
**relay** carrying those messages between devices that reach it, like any
other transport; it may also be a writer itself, holding tokens like any
device, never a registry of them. On a ship's wifi with no internet, two
devices on board hand the token to each other directly. **If the holder
cannot be reached, nobody gets the token**: no election, and no timeout
that moves it by itself; only a user, after a long silence, may take it
over (§7.4).

**Claiming is rare.** The token guards the few documents where a collision
is not acceptable, and those are rarely written: a ship's `meta.md`
changes a few times a season. Most writes cannot collide (two devices on
board both adding log entries, keyed by UUID or creation time) and never
need the token: they go on each writer's branch and reach `main` by
integration. The events (§8) make that quick: each write is announced, the
holder integrates, the others rebuild their branch on the new `main`, so
writers stay close to each other instead of drifting apart until a sync.

Properties:

1. **One writer of `main` at a time**, with a single exception: a
   takeover the user confirmed (§7.4).
2. **The data model keeps conflicting resources few.** Sensibility is
   declared per schema (§3), and a consumer's model is expected to make
   most of its documents `:free`; a design that needs the token for
   everyday writes is a modelling problem, not one for this mechanism.
3. **Safe handovers.** The holder gives up the token before it sends it,
   and the new holder holds it only once it has received it: a handover
   interrupted halfway leaves the token with nobody, never with two
   (§6.2).
4. **Offline.** A holder keeps its token without a network, as long as it
   likes. A writer without the token and without a network may still write
   what cannot collide badly.
5. **Liveness** depends on the holder being reachable and willing. A
   token stuck with nobody (an interrupted handover) is recovered as soon
   as the two writers reach each other again. A holder that stays out of
   reach can be taken over, by a user who accepts the risk of conflicts
   (§7.4).

Without a consensus service configured, git_store behaves exactly as
today: the whole mechanism is opt-in.

## 2. Vocabulary

- **Writer**: a process that commits to a root of repositories, with a
  stable id given by the consumer (a device id). Two phones of the same
  person are two writers.
- **Token**: the right to write a repository's `main`. Per repository
  (per prefix), never per document.
- **Epoch**: a counter per repository, raised each time the token moves.
- **Fence**: the commit on `main` that records a handover (§4.2): the new
  holder starts from it.
- **Claim**: a writer asking for the token.
- **Handover**: the holder giving the token to a claimant (§6.2).
- **Transport**: how writers reach each other (§6.3): the backend as a
  relay first, the local network next.
- **Writer branch**: the branch a writer commits on when it does not hold
  the token (§7).
- **Integration**: the holder applying a writer branch's commits to
  `main` (§7).

## 3. Collision sensibility

### 3.1 Values

| Value | Means | A writer without the token |
|---|---|---|
| `:free` | Two writers creating the same key is unlikely (a UUID, a creation time), and if it happens, giving one of them another key resolves it | writes on its branch, silently |
| `:branch` | A collision needs a person to merge | claims the token; meanwhile or if refused, writes on its branch, and is warned |
| `:forbid` | A collision is not acceptable | must get the token; otherwise the write is refused |

They are ordered `:free < :branch < :forbid`. **The sensibility of a write
is the highest of the paths it touches**: a transaction that adds a log
entry and changes `meta.md` is as sensitive as `meta.md`.

Sensibility is about **creating** a document. Changing or deleting an
existing document follows the same table, but a collision on it (the same
file changed on `main` meanwhile) is always resolved by hand, whatever its
sensibility (§7.2): two edits of one log entry cannot be merged by
renaming either of them.

### 3.2 Declaring it

- **Decided:** on a document schema, `use GitStore.Schema, collision:
  :free`. Its default for every place it is used.
- **Decided:** where a schema is used, overriding it for that place only:
  `collection(:logbook, LogEntry, collision: :free)` (in a repo or a
  document block), `document(:meta, Meta, collision: :branch)` (in a repo
  block). The most specific declaration wins: place, then schema, then the
  inferred default.
- **Decided:** on a repo, `repo "ship", collision: :branch do`: the
  sensibility of a path no schema of the layout describes (a stray file, a
  path the codec does not read). Default `:branch`.
- **Inferred default**, when nothing is declared:

  | Schema | Default |
  |---|---|
  | `@primary_key :singleton` | `:forbid` |
  | an autogenerated `:binary_id` key | `:free` |
  | an autogenerated `GitStore.Timestamp` key | `:free` |
  | any other key (given by the caller: a section id, a prefix) | `:branch` |
  | `GitStore.Media` collection at a repository's root | `:branch` (file names are the caller's) |
  | `GitStore.Media` collection of a document | the document's: its paths are under the document's own key |

- **Decided: `rekey:`**, beside `collision:`, says whether a colliding
  `:free` document may be given another key at integration (§7.2). Default
  `true` for an autogenerated key, `false` otherwise. A consumer sets it
  `false` on a schema whose ids are referred to (by other documents, or
  outside git): a rekey would leave those references dangling. A collision
  on a schema that is not rekeyed is resolved by hand, as `:branch`.

### 3.3 Reading it

- `GitStore.Schema.collision/1`: a schema's own (declared or inferred).
- `GitStore.Consensus.Sensibility.of_path(repo_layout, rel)`: a path's,
  resolved through the layout as `GitStore.read/4` resolves a document's
  source (collections nested in documents included).
- `of_paths(repo_layout, rels)`: the highest; what the service and the
  adapter's guard use (§5).

## 4. The token

```elixir
%GitStore.Consensus.Token{repo: "ship-…", holder: "device-…", epoch: 7, fence: "<sha>"}
```

### 4.1 Held by the writers

- **Decided: no registry.** The holder's own record is the token. Nothing
  expires: a phone at sea keeps it as long as it likes. It moves only by a
  handover the holder accepted (§6.2).
- **Decided: the creator holds epoch 1.** The writer that creates a
  repository holds its token from its first commit, offline. Names are
  UUIDs generated by the creator, so no two writers create the same
  repository. With `consensus: [writer: id]` in the Ecto repo's config,
  `GitStore.Adapter` gives that first commit the trailers
  `GitStore-Token: <id>` and `GitStore-Epoch: 1`, so it is the fence, and
  records the token (22.3).
- **On the writer**, in the repository's `.git/config`, so that it
  survives a restart and needs nothing else on the device:

  ```ini
  [gitstore "consensus"]
      holder = device-…        ; this writer, while it holds the token
      epoch = 7
      fence = <sha>
      given = device-… 8       ; a handover sent and not yet confirmed (§6.2)
      accepted = device-… 8    ; an offer accepted, its grant not received (§6.2)
      unreachable = <time>     ; the first unreachable claim, UTC (§7.4)
  ```

  `GitStore.Consensus.Record` reads and writes it, through
  `GitStore.GitRepo`'s `get_config/2`, `put_config/3` and
  `delete_config/2`; `GitStore.Consensus.Token` is its token.

### 4.2 Written in `main`'s history

**Decided:** every handover is a commit on `main`, made by the giving
holder as its last write: an empty commit whose trailers say where the
token went.

```
consensus: token to device-b

GitStore-Token: device-b
GitStore-Epoch: 8
```

Every other commit the holder writes on `main` carries `GitStore-Epoch:
<epoch>`. So anyone with a recent `main` knows who held the token as of
that commit, and which epoch each commit was written in
(`GitStore.Consensus.History.holder/2`, from the last commit naming a
holder; the epoch trailer on every other commit is 22.6's):

- a claimant addresses its claim to that holder first (§6.1);
- a writer that sees, on a fetched `main`, an epoch above its own learns
  that its token is stale (§7.4);
- the consumer's git server can refuse a push to `main` whose new commits
  carry an epoch below the one `main` already has, or a holder other than
  the one its last handover named (the backend phase's check).

A "token kept" commit (§6.2) and a takeover (§7.4) carry the same two
trailers, the takeover with `GitStore-Takeover: <old holder>` besides.
Each is an empty commit (`GitStore.GitRepo.commit_empty/3`, egit's
`allow_empty`), written by `GitStore.Consensus.History`.

## 5. Asking to write

### 5.1 `intent/3`

`GitStore.Consensus.intent(service, prefix, sensibility | [rel])` answers
where a write of that sensibility may go, now:

| Holds the token | Sensibility | Answer |
|---|---|---|
| yes | any | `{:ok, :main}` |
| no | `:free` | `{:ok, {:branch, name}}`, no claim |
| no | `:branch` | claims; received in time: `{:ok, :main}`; otherwise `{:ok, {:branch, name}, reason}` (warn the user) |
| no | `:forbid` | claims; received in time: `{:ok, :main}`; otherwise `{:error, reason}` |

`reason`:

- `:pending`: the claim reached the holder, whose user has not answered
  yet. The service waits at most `:claim_wait` (default `3_000` ms) before
  answering this; the handover may still come, and is then announced by
  the event `{:holder, self, epoch}` (§8), so a screen can enable its form
  then.
- `:refused`: the holder said no.
- `:unreachable`: no transport reaches the holder (no network, holder off
  board or not connected). Nobody gets the token, unless the user takes it
  over (§7.4).
- `{:not_synced, error}`: received, but the commits up to the fence could
  not be fetched yet (§6.2).

Further:

- **Refusals are cached** per repository for `:claim_ttl` (default
  `5_000` ms): an `intent/3` in that time gets the last `:refused` or
  `:unreachable` without sending anything. A pending claim is not asked
  again while it is pending.
- **Claims coalesce**: concurrent intents on one repository wait for the
  one claim in flight.
- It **does not write**: a screen may call it to know whether to enable a
  form, and show why not.

### 5.2 Writing: the checkout follows the token

**Decided:** a writer's checkout is `main` while it holds the token, and
its writer branch otherwise. The adapter keeps committing on whatever is
checked out, as today; what changes is who moves the checkout.

**Decided: `:writer_checkout`**, for a writer whose checkout must stay on
`main` (a git server, whose checkout is what others push to and what its
pages read): `{:worktree, fun}` keeps the writer branch in a linked
worktree at `fun.(prefix)`, and a write without the token goes there; the
default, `:switch`, moves the checkout as above.

- `GitStore.Consensus.write(service, prefix, sensibility | [rel], fun)`
  calls `intent/3`, switches the checkout as answered, **outside** any
  transaction (a claim waits on the network, and a checkout cannot move
  with files staged), then runs `fun` in `Repo.transaction/2`.
- **The guard.** With `consensus: MyApp.Consensus` in the Ecto repo's
  config, the adapter checks, at commit, the paths the transaction
  actually wrote: their sensibility must be allowed on the branch checked
  out (anything on `main` for the holder; `:free` and `:branch` on a
  writer branch). Otherwise it rolls back with `{:error, {:consensus,
  sensibility, paths}}`. This catches a model function that writes more
  than it declared.
- Trailers added to every commit: on `main`, `GitStore-Epoch`; on a
  writer branch, `GitStore-Writer: <id>` and `GitStore-Collision:
  free|branch`, read by integration.
- As built (22.6): `write/4` also takes the document schemas written
  (their `Schema.collision/1`), and returns `{:ok, result, :main |
  {:branch, name}}`, or `{:ok, result, {:branch, name}, reason}` when the
  intent warned. The guard checks every repository of a transaction before
  committing any, so a refusal commits none; outside a transaction it
  raises `GitStore.Consensus.Refused`. A writer without the token writing
  `main` is refused too. With a worktree, `write/4` points the prefix at
  the worktree for `fun`'s process only. **A repository nobody holds** (no
  record, no holder in `main`'s history) is not under the consensus: the
  guard and `intent/3` leave it as before (`{:ok, :main}`), until a writer
  adopts it. One created by the adapter is created on `:main` and held by
  its creator. The repo config is `consensus: MyApp.Consensus`, the
  service's name, which replaced 22.3's `consensus: [writer: id]`.

## 6. Claims, handovers, transports

### 6.1 Claiming

The claimant sends `{:claim, repo, claimant, have}` (`have`: its `main`
commit) on every transport it has (§6.3), addressed to the holder named
by the last handover on its `main` (§4.2), or to every reachable peer when
it has none. Only the holder answers; a writer that does not hold the
token answers `{:not_holder, hint}` with the holder its own `main` names,
which may be more recent.

The holder's **policy** decides: `:release_policy`, a function of the
consumer given the repository and the claimant, returning `:accept`,
`:refuse`, or `{:ask, ref}`. `{:ask, ref}` is the normal case for the app:
it notifies its user ("another device wants to write *Ship*"), even in the
background, and answers later with `GitStore.Consensus.answer(service,
ref, :accept | :refuse)`. The claimant sees `:pending` meanwhile. A claim
not answered within `:answer_timeout` (default 10 minutes) is refused.

### 6.2 The handover

Four messages, so that the token is never held twice:

```text
holder A                                   claimant B
   │  ◄────────── claim(have) ─────────────── │
   │  (user accepts)                          │
   │  stops writing main; commits the fence   │
   │  "token to B, epoch n+1"                 │
   │  ─────── offer(token, commits) ────────► │  fetches/applies commits up to the fence
   │  ◄─────────── accept(n+1) ────────────── │  (B does not hold yet)
   │  records given = B n+1; drops the token; │
   │  checks out its writer branch            │
   │  ─────────── grant(n+1) ───────────────► │  holds: token in .git/config, checks out main
```

- **A gives up before it sends.** From A's `grant` on, A no longer holds;
  B holds only once it has the `grant`. A lost `grant` leaves the token
  with nobody, never with both.
- **Recovery of a lost `grant`**: B, having accepted, asks A again
  (`{:grant?, n+1}`) whenever it reaches it; A answers from its `given`
  record, kept until B confirms (`{:granted, n+1}`), for as long as it
  takes. B asks every `:claim_ttl`, and records `accepted = A n+1` before
  sending `accept`, so it asks again after a restart. A `grant?` reaching
  A while the offer is still open stands for the lost `accept`.
- **An offer that gets no `accept`** within `:offer_timeout` (default
  60 s) is cancelled: A commits `token kept, epoch n+2` on `main` and goes
  on. B, not holding yet, cannot have written `main`; a late `accept` of
  `n+1` is answered `{:cancelled, n+1}`.
- **While handing over** (between the fence and the `grant` or the
  cancel), A does not write `main`: its writes go to its writer branch,
  as for a writer without the token.
- **The commits travel with the offer**: through the git server when the
  transport is the relay (A pushes `main` up to the fence before
  offering; B fetches it), or as a pack in the offer when the transport
  cannot reach a git server (on board, §6.3). B accepts only once it has
  the fence commit; failing that, it does not accept, and the offer is
  cancelled.

### 6.3 Transports

`GitStore.Consensus.Transport`, a behaviour, so that writers reach each
other however the consumer can:

```elixir
@callback child_spec(opts) :: Supervisor.child_spec()
@callback send(opts, writer, message) :: :ok | {:error, :not_connected}
@callback broadcast(opts, repo, message) :: :ok
@callback reachable(opts) :: [writer]
@callback carries() :: :git_remote | :pack
# inbound messages are handed to GitStore.Consensus.deliver/3, with the
# sender's writer id as the transport authenticated it
```

`opts` are the transport's own options with `:service` and `:writer`
added: the service starts each transport as its child, and several writers
may share one BEAM (`Transport.Local`, tests). Messages are
`GitStore.Consensus.Message` structs (`Claim`, `NotHolder`, `Refused`,
`Offer`, `Accept`, `Grant`, `GrantQuery` for `grant?`, `Granted`,
`Cancelled`, `Written`); none names its sender. `Message.encode/1` gives a
JSON-able map and an offer's pack beside it, `Message.decode/2` reads them
back (22.4).

- **The sender's identity is the transport's to prove**, and the
  claimant's right to the repository is the receiving consumer's to judge
  (its `:release_policy`). git_store trusts the writer id a transport
  hands it, nothing else.
- `carries/0`: `:git_remote`, commits go through a git server both sides
  reach (the relay); `:pack`, commits go in the messages (§6.4).
- A service uses all its transports at once: a claim goes out on each,
  and the first holder's answer wins (there is only one holder).
- Implementations: **`Transport.Local`** in git_store (writers in one
  BEAM: tests, and the reference for the others). The backend relay over
  the device channel and the ship's local network (discovery, e.g. mDNS,
  and authenticated connections between devices) are the consumers'
  (phase 3).

### 6.4 Commits without a git server

On board without internet there is no git remote both devices reach. The
offer, the integration of a writer branch (§7.2) and following `main`
(§7.3) then carry commits as a **pack**: the objects from the receiver's
`have` up to the commit sent, built with libgit2's pack builder and
indexed on arrival. The receiving side keeps them as remote-tracking refs
named after the sender (`refs/remotes/peer/<writer>/main`), exactly as a
fetch would. egit compiles libgit2's `pack-objects.c` and `indexer.c` but
exposes neither: that is an egit change (22.2).

## 7. Writer branches and integration

### 7.1 The writer branch

- Its name is the `:branch_name` option, a function of the writer id;
  default `"writer/<writer id>"`. Marmoos chooses its naming in the model
  phase (today's `user-<id>` is per user, writers are per device).
- Only its writer commits to it; a forced update of one's own writer
  branch is normal (§7.3). A consumer's git server must allow that, and
  refuse anyone else's.
- It starts from `main` at the moment the writer lost or never had the
  token.

### 7.2 Integration, by the holder

When a writer branch moves (an event, §8), the holder gets it (a fetch,
or a pack) and applies its commits not yet in `main`, oldest first, each
as a new commit on `main` with the original author and the trailers
`GitStore-Integrated: <writer>/<sha>` and `GitStore-Epoch`. Per commit:

- **applies cleanly**: done;
- **an inserted document whose path `main` already has**, of sensibility
  `:free` and `rekey: true` (§3.2): the document is given a new key (a
  UUID: a new one; a `GitStore.Timestamp`: the next free time at its
  truncation, `…T103001Z` for a taken `…T103000Z`, §11), its collections
  moved with it, then applied;
- **anything else** (a changed file also changed on `main`, a `:branch`
  insert colliding, any `:forbid` path, which only a stale holder
  writes): integration of that writer branch **stops** there; the event
  `{:conflict, writer, commit, paths}` goes to the holder's subscribers.
  The consumer merges by hand (its UI), then calls
  `GitStore.Consensus.resolve(service, prefix, writer, commit, :merged |
  :dropped)`, and integration resumes.

`:integrate` option: `:auto` (on each event) or `:manual` (only when the
consumer calls `integrate/3`, e.g. after a review), or a function of the
prefix giving either, for a writer whose repositories differ (a server
reviewing shared voyages by hand and integrating the rest).

cherry-pick is in egit (`c_src/git_cherry_pick.hpp`), as are branches and
checkouts; what git_store needs from them is listed in 22.2.

As built (22.7):

- A rekeyed commit is applied file by file (each file checked against
  `main` since the commit's parent), the document's key rewritten in its
  file too, and carries `GitStore-Rekeyed: <old path> <new path>`: the
  writer's later commits on that document follow the rename, in that
  integration or a later one (renames are read back from `main`'s
  trailers). Identical content is no collision.
- `resolve/5` writes an empty commit `consensus: merged|dropped
  <writer>/<sha>` with that commit's `GitStore-Integrated` trailer and
  `GitStore-Resolved`, so the writer drops it from its branch too.
- `integrate/3` and `resolve/5` return the commits applied, or `{:error,
  {:conflict, commit, paths}}`; the holder's `status/2` lists `conflicts`,
  and every writer's its `ahead` count.
- Commits travel with the announcement (`Message.Written`): pushed first
  for a `:git_remote` transport; for a `:pack` one, a pack from a `base`:
  the writer's `main` for its branch, and for `main`, the commit each
  writer last announced its branch from (or everything, when unknown). A
  pack whose base the receiver lacks is ignored. `announce/2` announces
  again, for writers meeting after being apart.
- The layouts (`:layouts`) are needed to rekey; without one, a collision
  stops integration like any conflict.
- Known limit: rebuilding a writer branch (§7.3) replays its commits by
  cherry-pick, without the renames: a local edit of a document rekeyed
  meanwhile conflicts there, and waits for the holder like any conflict.

### 7.3 Following `main`

When `main` moves (an event, a fetch, a pack), a writer without the token
rebuilds its writer branch on it: commits already integrated (a
`GitStore-Integrated` trailer on `main` names them) are dropped, the rest
are cherry-picked onto `main`, and the branch is moved (and force-pushed
where there is a remote). A commit that no longer applies stays where it
is and is reported as for §7.2: the holder will meet it at integration
anyway.

### 7.4 Takeover, and the stale holder it leaves

**Decided: a holder out of reach can be taken over, by a user who agrees
to it.** A phone lost, broken or reset would otherwise take the token with
it, and nobody would write that repository's `main` again.

- A claim that has been `:unreachable` for `:takeover_after` (default
  24 h, counted from the first unreachable claim, across restarts: it is
  kept in `.git/config`) makes the service publish `{:takeover_possible,
  holder, since}`. The consumer asks its user: "*device* has not been
  reachable since *date*. Take over writing? Changes made on it meanwhile
  may conflict."
- On yes, the consumer calls `GitStore.Consensus.take_over(service,
  prefix)`: a commit `token taken over by <writer>` on its `main`, with
  the epoch above the highest it has seen and the trailer
  `GitStore-Takeover: <old holder>`; it holds from then on. The
  consumer's policy may refuse it (who has the right to take over is the
  consumer's, e.g. a ship's owner).
- This is the one case where two writers may each believe they hold the
  token: the old one, if it was alive and writing, until it next fetches
  `main`. The user accepted that.
- **Two takeovers of one epoch** (two devices taking over the same lost
  holder): the higher epoch wins; at the same epoch, the takeover commit
  that reached the git server first, and without a server, the smaller
  writer id. The loser is a stale holder like any other.

**A stale holder** is a writer whose token was taken over. A handover never
makes one: the giver drops the token before granting. It learns it from a
fetched `main` carrying a higher epoch (§4.2), from a peer's answer, or
from its server refusing its push to `main`. It then:

1. moves its own commits after the last common commit from `main` to its
   writer branch, and resets `main` to the fetched one;
2. checks out its writer branch, and drops its token from `.git/config`;
3. publishes `{:token_lost, epoch}`, so the consumer can tell the user.

Its commits are then integrated like any writer's: `:forbid` paths always
by hand.

As built (22.8):

- `:takeover_after` and a `:clock` option (tests). The first unreachable
  claim to the holder `main` names is `unreachable` in the record, cleared
  by any answer from it; `{:takeover_possible, holder, since}` is published
  when a claim ends `:unreachable` past the delay. `take_over/2` answers
  `{:error, :too_early}` (writing nothing), `:holder` or `:no_holder`
  otherwise; its epoch is one above the highest in `main`'s history and
  the record.
- A holder finds itself stale from an announced `main` (`Message.Written`)
  whose holder wins by the tie rule (read from the git server: it got that
  one first; from a pack: the smaller writer id), from a `not_holder`
  naming a higher epoch, or from its push of `main` refused at the remote
  (it fetches `main` and compares). Its writer branch is set to its old
  `main` and rebuilt on the new one (on its own fence when the new `main`
  is not at hand); what that branch had of its own before is kept at
  `refs/gitstore/stale/<epoch>`.
- Integration stops on any `:forbid` path (§7.2), whoever wrote it.
- A writer commit keeps its identity through rebuilds of its branch: a
  rebuild adds `GitStore-Origin: <first sha>`, and `GitStore-Integrated`
  names that. Without it, a commit rebuilt between a conflict and its
  `resolve/5` was never dropped from its writer's branch.

## 8. Events (pubsub)

`GitStore.Consensus.subscribe(service, prefix)` (and `:all`), on a
`Registry` of the service; messages `{GitStore.Consensus, prefix, event}`:

| Event | When |
|---|---|
| `{:written, ref, sha, writer}` | `main` or a writer branch moved: locally at commit; from others through the transports |
| `{:holder, writer, epoch}` | the token moved (to this writer: it may write `main` now) |
| `{:claimed, claimant, ref}` | to the holder: someone asks, `answer/3` with `ref` |
| `{:claim, :refused \| :unreachable}` | to the claimant: its pending claim ended without the token |
| `{:takeover_possible, holder, since}` | the holder has been unreachable for `:takeover_after`: ask the user (§7.4) |
| `{:token_lost, epoch}` | this writer was a stale holder (§7.4) |
| `{:conflict, writer, commit, paths}` | integration or a rebase stopped (§7.2, §7.3) |
| `{:integrated, writer, sha}` | a writer branch was folded into `main` |

- The service subscribes itself: a `:written` of `main` makes a writer
  without the token rebase (§7.3), of a writer branch makes an `:auto`
  holder integrate (§7.2).
- **A holder announces its writes** on its transports (`{:written, …}`,
  broadcast to the repository's peers) after each commit on `main` and
  each push. Through the relay, the git server can also emit it after a
  push it accepted (backend phase).
- **Events are notifications, not data**: everything they say is learnt
  again on the next fetch. A writer that missed them is late, never
  wrong.

## 9. The service

```elixir
children = [
  {GitStore.Consensus,
   name: MyApp.Consensus,
   repo: MyApp.Repo,
   writer: device_id,
   transports: [{MyApp.RelayTransport, []}, {MyApp.LanTransport, []}],
   branch_name: &"writer/#{&1}",
   release_policy: &MyApp.ask_user/2,
   claim_wait: 3_000,
   claim_ttl: 5_000,
   answer_timeout: 600_000,
   offer_timeout: 60_000,
   takeover_after: 86_400_000,
   integrate: :auto,
   main: "main",
   remote: "origin",
   git_opts: [],
   layouts: [MyApp.Ship],
   idle_timeout: 60_000}
]
```

(22.5) `:repo` is required; `:main` names the branch the token guards (a
repository created by libgit2 without `init.defaultBranch` has `master`);
`:remote` is where a `:git_remote` transport's commits go; `:git_opts` are
`GitStore.GitRepo`'s network options, or a function of the prefix;
`:layouts` let `intent/3` take paths. `release_policy` refuses by default.
`takeover_after` is 22.8's.

- A supervisor: the `Registry` of §8, and a `DynamicSupervisor` of one
  `GitStore.Consensus.RepoServer` per repository in use, started on demand
  and stopped when idle. It holds that repository's token, `given` record,
  claim cache and claim in flight, and serialises what moves its checkout
  (handovers, integration, rebases) against the root's transaction lock:
  it runs them in a transaction of `:repo`, so `intent/3` raises inside
  one. An inbound message for a repository checked out here starts its
  server.
- A claim goes to the holder `main` names (or the writer this one gave the
  token to); with none, it is broadcast, and nobody answering within
  `:claim_wait` is `:unreachable`. A `not_holder` hint is followed once.
  While the holder hands the token over, its own intents answer
  `:pending`.
- Network operations go through `GitStore.GitRepo` and its worker, with
  the same `:timeout`, `:credentials`, `:headers`, `:lfs_transfer`
  options.
- `status(service, prefix)`: holds or not, epoch, fence, the holder its
  `main` names, a claim pending either way, writer branch commits not
  integrated, conflicts pending. What a sync badge reads.

## 10. Failure cases

| Case | Result |
|---|---|
| holder, no network | writes `main`; pushes and announces when it can |
| no token, holder unreachable | `:free` on its branch; `:branch` on its branch, warned; `:forbid` refused (`:unreachable`). Nobody gets the token |
| holder's user does not answer | `:pending`, then refused after `:answer_timeout` |
| `grant` lost | token with nobody; the claimant asks again when it reaches the giver (§6.2) |
| `accept` lost | offer cancelled at `:offer_timeout`; the giver keeps the token at epoch `n+2` |
| crash during a handover | the giver's `given` and the claimant's accepted epoch are in `.git/config`; both resume from there |
| holder's push to `main` refused as not a fast-forward | cannot happen while there is one holder: logged as an error, the service stops writing `main` and fetches to look for a higher epoch (§7.4) |
| integration conflict | the writer branch waits; the holder's consumer is told (§7.2) |
| holder lost for good (a lost phone) | after `:takeover_after`, the user may take over (§7.4) |

## 11. Compatibility and formats

- **Opt-in**: no service, no change. Repositories written before are read
  as before.
- **Adopting it on an existing repository**: some writer must start as
  holder at epoch 1, with no fence commit before it. Which one is the
  consumer's (model and app phases); git_store gives
  `GitStore.Consensus.adopt(service, prefix)`, which writes the first
  handover commit to itself, and refuses if `main` already has one
  (`GitStore.Consensus.History.adopt/3`, `{:error, :adopted}`).
- Documents do not change. Trailers are in commit messages, the token in
  `.git/config`.
- **Rekeying a `GitStore.Timestamp` key** (§7.2) takes the next free time
  in the document's directory: the key keeps its format, so no file name
  changes, and a reader of any version reads it. The cost is a key up to a
  few seconds later than the creation, which `inserted_at` still gives
  exactly. (Decided in marmoos_model's phase, over an index suffix,
  `20261111T103000Z-1`, which would have been a format change.)
- **Version**: a minor bump, `v0.2.0` (new behaviours, new options, the
  adapter's guard), per [releases.md](releases.md).

## 12. Settled in review

- **A lost token** is taken over after a timeout, by a user warned that
  conflicts may follow (§7.4). Part of `v0.2.0`.
- **Integration is the holder's**, and waits for it to be reachable:
  accepted, since what reaches it is mostly `:free` and merges without
  help.
- **One token per repository**, never per collection or document.
- **Two claimants at once**: the holder answers one claim at a time; the
  second is refused with `{:not_holder, hint}` once the token has moved,
  and claims again from the new holder. No queue.

No question is open in git_store's phase.

## 13. Tasks

Workstream 22, in this repository. git_store has no milestone of its own:
its tasks are filed here, linked from the global plan.

- **22.1** — A schema has a collision sensibility and a `rekey:` flag,
  declared on the schema or where it is used, inferred otherwise (nested
  media collections take their document's), and a write's sensibility is
  the highest of its paths (§3). Requires: none.
- **22.2** — `GitStore.GitRepo` creates, checks out and force-pushes a
  writer branch, fetches a named ref, cherry-picks a commit with trailers
  and its author, rebuilds a branch on `main` dropping integrated commits,
  and builds and applies a pack between two commits (§6.4, §7). Requires:
  none. Needs egit 22.60 (a pack builder and indexer, a ref moved
  without a checkout, a commit with its own author); branch, checkout and
  cherry-pick are already in egit.
- **22.3** — The token: `Token`, its `.git/config` record, the handover
  commit and the epoch trailer on every `main` commit, `adopt/2`, and
  reading the holder and epoch from `main`'s history (§4, §11). Requires:
  none. Needed egit's empty commits and config deletion; the epoch trailer
  on every commit went to 22.6, which writes every commit's trailers.
- **22.4** — The `Transport` behaviour, `Transport.Local`, `deliver/3`
  and the service's events (§6.3, §8). Requires: none.
- **22.5** — The `GitStore.Consensus` service: claims (addressed by the
  history's holder, coalesced, refusals cached), the holder's policy and
  `answer/3`, the four-message handover with its recovery and cancel,
  commits carried by the git remote or by pack, the checkout following the
  token or a writer worktree (`:writer_checkout`), `intent/3` and
  `status/2` (§5.1, §5.2, §6.1, §6.2, §9). Requires:
  22.1, 22.2, 22.3, 22.4.
- **22.6** — `GitStore.Consensus.write/4` and the adapter's guard at
  commit (`consensus:` in the repo config), and the trailers on every
  commit (§5.2). Requires: 22.1, 22.5.
- **22.7** — Integration of writer branches by the holder (`:auto` and
  `:manual`, rekeying UUIDs and `Timestamp`s to the next free time,
  conflicts and `resolve/5`), and writers without the token following
  `main` (§7.2, §7.3). Requires: 22.2, 22.5.
- **22.8** — A holder out of reach for `:takeover_after` can be taken
  over (`:takeover_possible`, `take_over/2`, the tie rule), and a stale
  holder moves its commits to its writer branch and publishes
  `:token_lost` (§7.4). Requires: 22.5, 22.7.
- **22.9** — git_store `v0.2.0`: README section, CHANGELOG, tag. Requires:
  22.1–22.8.

marmoos_model's tasks of this workstream are 22.10–22.14.
