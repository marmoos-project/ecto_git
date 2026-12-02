# Consensus: who writes a repository's `main`

git_store's part of workstream 22
([plans/consensus.md](https://github.com/marmoos-project/marmoos_doc/blob/main/plans/consensus.md)
in marmoos_doc): the generic mechanism. How Marmoos's schemas use it
(marmoos_model), how the backend relays it and checks it at push time, and
how the app asks its user are the consumers'.

**State:** built, in `v0.2.0`. The moduledocs of `GitStore.Consensus`,
`GitStore.Adapter` ("Consensus"), `GitStore.Schema` ("Collision
sensibility") and the `GitStore.Consensus.*` modules are the reference;
this document is the design they implement.

## 1. Why

Before it, git_store committed on whatever branch a repository had checked
out, and `GitStore.GitRepo.pull/3` only fast-forwards. Nothing said who may
write `main`, so each consumer made its own rule: an owner's second phone
that wrote meanwhile was stuck in `:diverged`; a shared voyage had a
hand-made convention (the skipper pushes `user-<id>`, the server merges by
hand); the backend's web UI writes `main` on the server under a lock.

The rule: **at most one writer of a repository writes its `main` at a
time: the one holding its token**. Every other writer writes on its own
branch, folded into `main` when that is safe and left for a person to merge
when it is not. Whether a writer without the token may write at all depends
on how bad a collision would be for what it writes: the **collision
sensibility** of the schemas involved.

**The token is held, and handed over, by the writers themselves.** No
server records who holds it. A writer that wants it asks the holder; the
holder (its user) accepts or refuses, and hands it over. A server is a
**relay** carrying those messages, like any other transport; it may also be
a writer itself, never a registry. On a ship's wifi with no internet, two
devices on board hand the token to each other directly. **If the holder
cannot be reached, nobody gets the token**: no election, no timeout that
moves it by itself; only a user, after a long silence, may take it over
(§7.4).

**Claiming is rare.** The token guards the few documents where a collision
is not acceptable, and those are rarely written (a ship's `meta.md`). Most
writes cannot collide (log entries keyed by UUID or creation time) and never
need the token: they go on each writer's branch and reach `main` by
integration. Each write is announced (§8), the holder integrates, the
others rebuild their branch on the new `main`: writers stay close to each
other instead of drifting apart until a sync.

Properties:

1. **One writer of `main` at a time**, with a single exception: a takeover
   the user confirmed (§7.4).
2. **The data model keeps conflicting resources few.** Sensibility is
   declared per schema (§3); a design that needs the token for everyday
   writes is a modelling problem, not one for this mechanism.
3. **Safe handovers.** The holder gives up the token before it sends it,
   and the new holder holds it only once it has received it: a handover
   interrupted halfway leaves the token with nobody, never with two (§6.2).
4. **Offline.** A holder keeps its token without a network, as long as it
   likes. A writer without the token and without a network may still write
   what cannot collide badly.
5. **Liveness** depends on the holder being reachable and willing. A token
   stuck with nobody (an interrupted handover) is recovered as soon as the
   two writers reach each other again; a holder that stays out of reach can
   be taken over (§7.4).

**Opt-in**: without a `GitStore.Consensus` service and `consensus:` in the
Ecto repo's config, git_store behaves as before.

## 2. Vocabulary

- **Writer**: a process that commits to a root of repositories, with a
  stable id given by the consumer (a device id). Two phones of one person
  are two writers.
- **Token**: the right to write a repository's `main`. Per repository (per
  prefix), never per document.
- **Epoch**: a counter per repository, raised each time the token moves.
- **Fence**: the commit on `main` that gave the token to its holder (§4.2).
- **Claim**: a writer asking for the token.
- **Handover**: the holder giving the token to a claimant (§6.2).
- **Transport**: how writers reach each other (§6.3).
- **Writer branch**: the branch a writer commits on when it does not hold
  the token (§7).
- **Integration**: the holder applying a writer branch's commits to
  `main` (§7.2).

## 3. Collision sensibility

### 3.1 Values

| Value | Means | A writer without the token |
|---|---|---|
| `:free` | Two writers creating the same key is unlikely (a UUID, a creation time), and if it happens, giving one of them another key resolves it | writes on its branch, silently |
| `:branch` | A collision needs a person to merge | claims the token; meanwhile or if refused, writes on its branch, and is warned |
| `:forbid` | A collision is not acceptable | must get the token; otherwise the write is refused |

They are ordered `:free < :branch < :forbid`. **The sensibility of a write
is the highest of the paths it touches**: a transaction adding a log entry
and changing `meta.md` is as sensitive as `meta.md`.

Sensibility is about **creating** a document. A change or a deletion that
collides (the same file changed on `main` meanwhile) is always resolved by
hand (§7.2): two edits of one log entry cannot be merged by renaming either.

### 3.2 Declaring it

- On a document schema: `use GitStore.Schema, collision: :free`.
- Where a schema is used, for that place only: `collection(:logbook,
  LogEntry, collision: :free)` (in a repo or a document block),
  `document(:meta, Meta, collision: :branch)` (in a repo block). Place,
  then schema, then the inferred default.
- On a repo: `repo "ship", collision: :branch do`, for a path no schema of
  the layout describes. Default `:branch`.
- **Inferred**, when nothing is declared:

  | Schema | Default |
  |---|---|
  | `@primary_key :singleton` | `:forbid` |
  | an autogenerated key: `:binary_id`, the unset `@primary_key`, a `GitStore.Timestamp` with `autogenerate: true` | `:free` |
  | any other key (given by the caller) | `:branch` |
  | `GitStore.Media` collection at a repository's root | `:branch` |
  | `GitStore.Media` collection of a document | the document's |

- **`rekey:`**, beside `collision:`: whether a colliding `:free` document
  may be given another key at integration (§7.2). Default `true` for an
  autogenerated key, `false` otherwise. A consumer sets it `false` on a
  schema whose ids are referred to (by other documents, or outside git). A
  collision on a schema that is not rekeyed is resolved by hand.

A wrong value or an unknown option is a compile error.

### 3.3 Reading it

- `GitStore.Schema.collision/1`, `rekey?/1`: a schema's own.
- `GitStore.Consensus.Sensibility.of_path(repo_layout, rel)`: a path's,
  resolved through the layout as `GitStore.read/4` resolves a document
  (collections nested in documents included); `rekey?/2` the same way;
  `document/2` names the collection document at a path.
- `of_paths(repo_layout, rels)`: the highest; what `intent/3` and the
  adapter's guard use (§5).

## 4. The token

```elixir
%GitStore.Consensus.Token{repo: "ship-…", holder: "device-…", epoch: 7, fence: "<sha>"}
```

A writer id is a non-empty string without whitespace or control characters
(`Token.writer?/1`): it is written in trailers and in `.git/config`.

### 4.1 Held by the writers

- **No registry.** The holder's own record is the token. Nothing expires:
  a phone at sea keeps it as long as it likes. It moves by a handover the
  holder accepted (§6.2), or a takeover (§7.4).
- **The creator holds epoch 1.** A repository the adapter creates with a
  consensus configured is created on the `:main` branch; its first commit
  carries `GitStore-Token: <creator>` and `GitStore-Epoch: 1` (it is the
  fence), and the creator records the token. Names are UUIDs generated by
  the creator, so no two writers create the same repository.
- **On the writer**, in the repository's `.git/config`, so that it survives
  a restart (`GitStore.Consensus.Record`, through `GitStore.GitRepo`'s
  `get_config/2`, `put_config/3`, `delete_config/2`):

  ```ini
  [gitstore "consensus"]
      holder = device-…        ; this writer, while it holds the token
      epoch = 7
      fence = <sha>
      given = device-… 8       ; a handover sent and not yet confirmed (§6.2)
      accepted = device-… 8    ; an offer accepted, its grant not received (§6.2)
      unreachable = <time>     ; the first unreachable claim, UTC (§7.4)
  ```

### 4.2 Written in `main`'s history

Every move of the token is a commit on `main`, made by the writer giving it
(or taking it), as its last write in the epoch it ends: an empty commit
(`GitStore.GitRepo.commit_empty/3`) whose trailers say where the token went
(`GitStore.Consensus.History`):

```
consensus: token to device-b

GitStore-Token: device-b
GitStore-Epoch: 8
```

| Commit | Subject | Trailers |
|---|---|---|
| handover | `consensus: token to <writer>` | `GitStore-Token`, `GitStore-Epoch` |
| offer cancelled | `consensus: token kept` | the same, to the holder itself, at `n+2` |
| takeover | `consensus: token taken over by <writer>` | the same, and `GitStore-Takeover: <old holder>` |
| adoption | `consensus: token to <writer>` | epoch 1 (§11) |
| creation | the first write | epoch 1 (§4.1) |

Every other commit with a consensus carries `GitStore-Epoch: <epoch>` on
`main`, `GitStore-Writer` and `GitStore-Collision` on a writer branch (§5.2).
So anyone with a recent `main` knows who held the token as of any commit
(`History.holder/2`, from the last commit naming a holder):

- a claimant addresses its claim to that holder (§6.1);
- a holder that sees, on an announced `main`, an epoch above its own learns
  that it is stale (§7.4);
- the consumer's git server can refuse a push to `main` whose new commits
  carry an epoch below the one `main` already has, or a holder other than
  the one its last token commit named (the backend's check).

## 5. Asking to write

### 5.1 `intent/3`

`GitStore.Consensus.intent(service, prefix, sensibility | [rel])` answers
where a write of that sensibility may go, now (paths are resolved with the
service's `:layouts`):

| Holds the token | Sensibility | Answer |
|---|---|---|
| yes | any | `{:ok, :main}` |
| no | `:free` | `{:ok, {:branch, name}}`, no claim |
| no | `:branch` | claims; received in time: `{:ok, :main}`; otherwise `{:ok, {:branch, name}, reason}` (warn the user) |
| no | `:forbid` | claims; received in time: `{:ok, :main}`; otherwise `{:error, reason}` |

`reason`:

- `:pending`: the claim reached the holder, whose user has not answered
  yet. The service waits at most `:claim_wait` (default `3_000` ms); the
  handover may still come, announced by `{:holder, self, epoch}` (§8). A
  holder handing its token over answers its own intents `:pending` too.
- `:refused`: the holder said no.
- `:unreachable`: no transport reaches the holder. Nobody gets the token,
  unless the user takes it over (§7.4).
- `{:not_synced, error}`: offered, but the commits up to the fence could
  not be had (§6.2).

Further:

- **Refusals are cached** for `:claim_ttl` (default `5_000` ms): an intent
  in that time gets the last `:refused` or `:unreachable` without sending
  anything. A pending claim is not sent again.
- **Claims coalesce**: concurrent intents on one repository wait for the
  one claim in flight.
- It **does not write**: a screen may call it to know whether to enable a
  form.
- **A repository nobody holds** (no record, no holder in `main`'s history)
  is not under the consensus: `{:ok, :main}`, as before, until a writer
  adopts it (§11).
- It **raises inside a transaction** of the Ecto repo: the service takes
  the transaction lock to move the checkout, and would wait forever.

### 5.2 Writing: the checkout follows the token

A writer's checkout is `main` while it holds the token, and its writer
branch otherwise; the adapter commits on whatever is checked out. With
`writer_checkout: {:worktree, fun}`, for a writer whose checkout must stay
on `main` (a git server, whose checkout is what others push to and what its
pages read), the writer branch lives in a linked worktree at `fun.(prefix)`
(egit's `worktree_add/4`).

- `GitStore.Consensus.write(service, prefix, declared, fun)`: `declared`
  is a sensibility, the paths written, or the schemas written. It calls
  `intent/3`, moves the checkout as answered **outside** any transaction (a
  claim waits on the network, and a checkout cannot move with files
  staged), and runs `fun` in a transaction; with a worktree, the prefix
  points at it for `fun`'s process only. It returns `{:ok, result, :main |
  {:branch, name}}`, or `{:ok, result, {:branch, name}, reason}` when the
  intent warned.
- **The guard.** With `consensus: MyApp.Consensus` (the service's name) in
  the Ecto repo's config, the adapter checks, before it commits, the paths
  each repository's transaction actually wrote, against the branch checked
  out: on `main`, only the holder writes; on a writer branch, no `:forbid`
  path. Every repository of the transaction is checked before any is
  committed: a refusal restores them all, and the transaction is `{:error,
  {:consensus, sensibility, paths}}` (a write outside one raises
  `GitStore.Consensus.Refused`). This catches a function that writes more
  than it declared. A repository nobody holds is not checked.
- **Trailers on every commit**: on `main`, `GitStore-Epoch`; on a writer
  branch, `GitStore-Writer: <id>` and `GitStore-Collision: free|branch`
  (the highest of its paths).
- After each commit, the adapter tells the service, which announces it
  (§8).

## 6. Claims, handovers, transports

### 6.1 Claiming

The claimant sends a claim (`Message.Claim`, with `have`, its `main`
commit) to the holder its `main` names, or to the writer it gave the token
to; with neither, it broadcasts it. Only the holder answers; a writer that
does not hold the token answers `not_holder` with the holder its own `main`
names, which may be more recent, and the claimant follows that hint once.

The holder's **policy** decides: `:release_policy`, a function of the
repository and the claimant, returning `:accept`, `:refuse` (the default),
or `{:ask, ref}`. `{:ask, ref}` is the app's case: the event `{:claimed,
claimant, ref}` lets it notify its user, and it answers later with
`answer(service, ref, :accept | :refuse)`. The claimant sees `:pending`
meanwhile. A claim not answered within `:answer_timeout` (default 10
minutes) is refused. The holder answers one claim at a time; another
meanwhile is refused, and claims again from whoever then holds. No queue.

### 6.2 The handover

Four messages, so that the token is never held twice:

```text
holder A                                   claimant B
   │  ◄────────── claim(have) ─────────────── │
   │  (policy, or its user, accepts)          │
   │  commits the fence "token to B, n+1";    │
   │  checks out its writer branch            │
   │  ─────── offer(n+1, fence, commits) ───► │  fetches or unpacks up to the fence,
   │                                          │  checks the fence names it at n+1;
   │  ◄─────────── accept(n+1) ────────────── │  records accepted = A n+1 (does not hold yet)
   │  records given = B n+1, drops the token  │
   │  ─────────── grant(n+1) ───────────────► │  moves main to the fence, checks it out,
   │                                          │  records the token
   │  ◄────────── granted(n+1) ────────────── │
   │  forgets given                           │
```

- **A gives up before it sends.** From the grant on, A no longer holds; B
  holds only once it has the grant. A lost grant leaves the token with
  nobody, never with both.
- **A lost grant**: B asks again (`grant?`) every `:claim_ttl`, and after a
  restart, from its `accepted` record; A answers from its `given` record,
  kept until B confirms. A `grant?` reaching A while its offer is still
  open stands for a lost `accept`.
- **An offer that gets no accept** within `:offer_timeout` (default 60 s)
  is cancelled: A commits "token kept" at `n+2` on `main` and goes on; a
  late accept of `n+1` is answered `cancelled`. A holder that stopped
  between the fence and the accept does the same when it restarts.
- **While handing over**, A writes on its writer branch.
- **The commits travel with the offer**: through the git server for a
  `:git_remote` transport (A pushes `main` first; B fetches it), or as a
  pack in the offer for a `:pack` one. B accepts only once it has the fence
  and the fence names B at that epoch; failing that, it does not accept
  (`{:not_synced, error}`), and the offer is cancelled.

### 6.3 Transports

`GitStore.Consensus.Transport`, a behaviour:

```elixir
@callback child_spec(opts) :: Supervisor.child_spec()
@callback send(opts, writer, message) :: :ok | {:error, :not_connected}
@callback broadcast(opts, repo, message) :: :ok
@callback reachable(opts) :: [writer]
@callback carries() :: :git_remote | :pack
# inbound messages are handed to GitStore.Consensus.deliver/3, with the
# sender's writer id as the transport authenticated it
```

- `opts` are the transport's own options with `:service` and `:writer`
  added; the service starts each transport as its child.
- Messages are `GitStore.Consensus.Message` structs: `Claim`, `NotHolder`,
  `Refused`, `Offer`, `Accept`, `Grant`, `GrantQuery` (`grant?`),
  `Granted`, `Cancelled`, `Written`. None names its sender. `encode/1`
  gives a JSON-able map and the pack to carry beside it; `decode/2` reads
  them back, checking every field.
- **The sender's identity is the transport's to prove**, and the claimant's
  right to the repository the consumer's to judge (its policy). git_store
  trusts the writer id a transport hands it, nothing else.
- `carries/0`: `:git_remote`, commits go through a git server both ends
  reach (the relay); `:pack`, commits go in the messages (§6.4).
- A message goes out on the first transport that reaches its receiver; a
  broadcast on every transport.
- `Transport.Local` is git_store's: writers in one BEAM, through JSON on
  the way, with partitions for tests (`disconnect/2`, `reconnect/2`). The
  backend relay and the ship's local network are the consumers'.

### 6.4 Commits without a git server

On board without internet there is no git remote both devices reach. The
offer, the announcement of a writer branch and that of `main` then carry
commits as a **pack** (`GitStore.GitRepo.pack/3`, libgit2's pack builder;
`unpack/3`, its indexer, through egit): the objects from a `base` the
receiver has up to the commit sent. The receiver keeps them as
remote-tracking refs named after the sender
(`refs/remotes/peer/<writer>/<branch>`), as a fetch would. A writer
branch's pack starts from the writer's `main`; a pack of `main` sent to a
writer starts from the commit that writer last announced its branch from,
or holds everything when that is unknown. A pack whose base the receiver
lacks is ignored.

## 7. Writer branches and integration

### 7.1 The writer branch

- Its name is `:branch_name`, a function of the writer id; default
  `"writer/<writer id>"`.
- Only its writer commits to it; a forced update of one's own writer branch
  is normal (§7.3). A consumer's git server must allow that, and refuse
  anyone else's.
- It is created from `main` when the writer first needs it.

### 7.2 Integration, by the holder

The holder integrates a writer branch when it is announced (`integrate:
:auto`), or on `integrate(service, prefix, writer)` (`:manual`, the
default), or as a function of the prefix chooses. It takes the branch's
commits that `main` neither has nor has integrated, oldest first, each as a
new commit on `main` with its original author and the trailers
`GitStore-Integrated: <writer>/<sha>` and `GitStore-Epoch`. Per commit:

- **applies cleanly**: cherry-picked;
- **only inserts documents that `main` has at that key**, `:free` and
  `rekey: true`: each gets a new key (a UUID: a new one; a
  `GitStore.Timestamp`: the next free time at its truncation, `…T103001Z`
  for a taken `…T103000Z`), its collections and the key in its file with
  it, and the commit carries `GitStore-Rekeyed: <old path> <new path>`. The
  writer's later commits on that document follow the rename, in that
  integration or a later one. Identical content is no collision;
- **anything else** (a file also changed on `main`, a collision that cannot
  be rekeyed, any `:forbid` path, which only a stale holder writes off
  `main`): integration of that branch **stops** there, and `{:conflict,
  writer, commit, paths}` is published. The consumer merges by hand, then
  calls `resolve(service, prefix, writer, commit, :merged | :dropped)`: an
  empty commit on `main` records it (`consensus: merged|dropped
  <writer>/<sha>`, with its `GitStore-Integrated` trailer), and
  integration goes on.

A commit rekeyed, or touching a renamed document, is applied file by file:
each file must be unchanged on `main` since the commit's parent, or it is a
conflict. The layouts (`:layouts`) are needed to rekey; without one, a
collision stops like any conflict.

A writer commit keeps its identity through rebuilds of its branch (§7.3): a
rebuild adds `GitStore-Origin: <first sha>` to each commit it replays, and
`GitStore-Integrated` names that identity.

### 7.3 Following `main`

When the holder announces `main`, a writer without the token gets it (a
fetch, or a pack), moves its own `main` there (only forward), and rebuilds
its writer branch on it (`GitStore.GitRepo.rebuild/4`): commits already
integrated are dropped, the rest cherry-picked, the branch moved, then
force-pushed where there is a remote, and announced. A commit that no
longer applies leaves the branch as it was, and is published as a
conflict; the holder meets it at integration anyway.

Known limit: a rebuild replays commits without the renames of §7.2: a local
edit of a document rekeyed meanwhile conflicts there, and waits for the
holder like any conflict.

### 7.4 Takeover, and the stale holder it leaves

A holder out of reach can be taken over, by a user who agrees to it: a
phone lost, broken or reset would otherwise take the token with it.

- The first claim that finds the holder `main` names unreachable is
  recorded (`unreachable` in `.git/config`, across restarts); any answer
  from that holder clears it. A claim ending `:unreachable` once
  `:takeover_after` (default 24 h) has passed publishes
  `{:takeover_possible, holder, since}`. The consumer asks its user:
  "*device* has not been reachable since *date*. Take over writing? Changes
  made on it meanwhile may conflict."
- On yes, the consumer calls `take_over(service, prefix)`: a takeover
  commit on its `main`, at an epoch above the highest it has seen; it holds
  from then on. Before the delay it is `{:error, :too_early}` and writes
  nothing. Who may take over is the consumer's to decide.
- This is the one case where two writers may each believe they hold the
  token: the old one, if alive and writing, until it learns otherwise. The
  user accepted that.
- **Two takeovers at one epoch**: the takeover the git server got first
  wins; without a server, the smaller writer id. The loser is a stale
  holder.

**A stale holder** is a writer whose token was taken over; a handover never
makes one. It learns it from an announced `main` whose holder wins (a
higher epoch, or the tie rule), from a `not_holder` naming a higher epoch,
or from its push of `main` refused at the remote (it fetches `main` and
compares). It then:

1. sets its writer branch to its old `main`, resets `main` to the new one
   (to its own fence when the new one is not at hand), and rebuilds the
   branch on it: its commits since the last common one are on its writer
   branch. What that branch had of its own before is kept at
   `refs/gitstore/stale/<epoch>`;
2. checks out its writer branch, and drops its token;
3. publishes `{:token_lost, epoch}`, so the consumer can tell the user.

Its commits are then integrated like any writer's: `:forbid` paths always
by a person.

## 8. Events (pubsub)

`subscribe(service, prefix | :all)`, on a `Registry` of the service;
messages `{GitStore.Consensus, prefix, event}`:

| Event | When |
|---|---|
| `{:written, ref, sha, writer}` | `main` or a writer branch moved: here, or announced by another writer |
| `{:holder, writer, epoch}` | the token moved (to this writer: it may write `main` now) |
| `{:claimed, claimant, ref}` | to the holder: someone asks; `answer/3` with `ref` |
| `{:claim, reason}` | to the claimant: its claim ended without the token (`:refused`, `:unreachable`, `{:not_synced, error}`) |
| `{:takeover_possible, holder, since}` | the holder has been unreachable for `:takeover_after` (§7.4) |
| `{:token_lost, epoch}` | this writer was a stale holder (§7.4) |
| `{:conflict, writer, commit, paths}` | integration, or a rebuild, stopped (§7.2, §7.3) |
| `{:integrated, writer, sha}` | a writer branch was folded into `main`, up to `sha` |

- **Every commit is announced**: the holder's on `main`, the others' on
  their writer branch (`Message.Written`, pushed first for a `:git_remote`
  transport, with a pack for a `:pack` one). An announced writer branch
  makes an `:auto` holder integrate it; an announced `main` makes a writer
  without the token follow it. `announce(service, prefix)` announces again,
  for writers meeting after being apart. A git server can also emit
  `written` after a push it accepted (the backend's).
- **Events are notifications, not data**: everything they say is learnt
  again on the next announcement. A writer that missed them is late, never
  wrong.

## 9. The service

```elixir
children = [
  MyApp.Repo,   # GitStore.Adapter, flat: true, consensus: MyApp.Consensus
  {GitStore.Consensus,
   name: MyApp.Consensus,
   repo: MyApp.Repo,
   writer: device_id,
   transports: [{MyApp.RelayTransport, []}, {MyApp.LanTransport, []}],
   layouts: [MyApp.Ship, MyApp.Voyage],
   branch_name: &"writer-#{&1}",
   release_policy: &MyApp.ask_user/2,
   integrate: :auto}
]
```

Other options, with their defaults: `claim_wait: 3_000`, `claim_ttl:
5_000`, `answer_timeout: 600_000`, `offer_timeout: 60_000`,
`takeover_after: 86_400_000`, `writer_checkout: :switch`, `main: "main"`
(a repository libgit2 creates without `init.defaultBranch` has `master`),
`remote: "origin"` (`nil` for a writer whose repositories are the git
server's own: nothing pushed, others' branches read from its own refs),
`git_opts: []` (`GitStore.GitRepo`'s network options,
or a function of the prefix), `idle_timeout: 60_000`, `clock:
&DateTime.utc_now/0` (for tests). See the moduledoc of
`GitStore.Consensus`.

- A supervisor: the `Registry` of §8, the transports, and a
  `DynamicSupervisor` of one `GitStore.Consensus.RepoServer` per repository
  in use, started on demand (an inbound message starts one for a
  repository checked out here) and stopped when idle. It holds that
  repository's claim in flight, refusal cache, the claim it asks about,
  the handover it makes, and integration conflicts; and it serialises what
  moves its checkout (handovers, integration, rebuilds) against the Ecto
  repo's transaction lock, by running them in a transaction.
- When a server starts on a repository under the consensus, its checkout
  is moved to follow the token, and an interrupted handover resumed from
  `.git/config`.
- `status(service, prefix)`: holds or not, its token, the holder its `main`
  names, its claim (pending or accepted), the claim it handles, `given`,
  its writer branch and how many commits it is ahead of `main`, conflicts
  pending. What a sync badge reads.

## 10. Failure cases

| Case | Result |
|---|---|
| holder, no network | writes `main`; announces (and pushes) when asked to again |
| no token, holder unreachable | `:free` on its branch; `:branch` on its branch, warned; `:forbid` refused (`:unreachable`). Nobody gets the token |
| holder's user does not answer | `:pending`, then refused after `:answer_timeout` |
| `offer` or `accept` lost | offer cancelled at `:offer_timeout` (or a `grant?` stands for the accept); the giver keeps the token at `n+2` |
| `grant` lost | token with nobody; the claimant asks again until it reaches the giver (§6.2) |
| `granted` lost | the giver keeps `given`; a later `grant?` is answered again |
| crash during a handover | `given`, `accepted` and the fence are in `.git/config` and `main`; both resume from there |
| holder's push to `main` refused | it fetches `main`: stale if the holder there wins (§7.4), else logged |
| integration conflict | that writer branch waits; the holder's consumer is told (§7.2) |
| holder lost for good | after `:takeover_after`, the user may take over (§7.4) |

## 11. Compatibility and formats

- **Opt-in**: no service, no change. Repositories written before are read
  as before, and written as before until adopted.
- **Adopting an existing repository**: some writer starts as holder at
  epoch 1, with `adopt(service, prefix)`: the first handover commit, to
  itself; `{:error, :adopted}` if `main` already names a holder. Which
  writer adopts is the consumer's.
- Documents do not change. Trailers are in commit messages, the token in
  `.git/config`.
- **Rekeying a `GitStore.Timestamp` key** takes the next free time in the
  document's directory: the key keeps its format, so a reader of any
  version reads it. The cost is a key up to a few seconds later than the
  creation, which `inserted_at` still gives exactly.
- egit: pinned by commit (`docs/releases.md`); the consensus needs its
  pack builder and indexer, refs set without a checkout, commits with an
  author, empty commits, config deletion and linked worktrees.
