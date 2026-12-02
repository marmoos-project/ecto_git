defmodule GitStore.Consensus do
  @moduledoc """
  The consensus service of a root of repositories: at most one writer of a
  repository writes its `main` at a time, the one holding its token
  (`GitStore.Consensus.Token`). See `docs/consensus.md` for the design.

      children = [
        MyApp.Repo,
        {GitStore.Consensus,
         name: MyApp.Consensus,
         repo: MyApp.Repo,
         writer: device_id,
         transports: [{MyApp.RelayTransport, []}],
         branch_name: &"writer-\#{&1}",
         release_policy: &MyApp.ask_user/2}
      ]

  The token is held, and handed over, by the writers themselves: a writer
  that wants it claims it from its holder (`intent/3`), whose policy
  accepts, refuses, or asks its user (`answer/3`), and the token moves in
  four messages so that it is never held twice (§6.2). The writer's own
  record of it is in each repository's `.git/config`
  (`GitStore.Consensus.Record`), so the service resumes from there after a
  restart.

  ## Options

    * `:name` - an atom, required: the service's name
    * `:repo` - the Ecto repo (`GitStore.Adapter`, `flat: true`) whose
      repositories this service handles, by their prefix; required
    * `:writer` - this writer's id, required (`GitStore.Consensus.Token`)
    * `:transports` - `{module, opts}` each (`GitStore.Consensus.Transport`),
      started in order as children
    * `:branch_name` - the writer branch of a writer id,
      `&"writer/\#{&1}"` by default
    * `:release_policy` - `(prefix, claimant -> :accept | :refuse | {:ask,
      ref})`: what the holder does with a claim. `{:ask, ref}` publishes
      `{:claimed, claimant, ref}` and waits for `answer/3`. Refuses every
      claim by default
    * `:claim_wait` - ms an intent waits for a claim's outcome, `3_000`
    * `:claim_ttl` - ms a refusal (or an unreachable holder) is answered
      again without a claim, `5_000`
    * `:answer_timeout` - ms the holder waits for `answer/3` before
      refusing, `600_000`
    * `:offer_timeout` - ms the holder waits for an offer's acceptance
      before keeping the token, `60_000`
    * `:writer_checkout` - `:switch` (the default): the checkout is `main`
      while holding the token, the writer branch otherwise. `{:worktree,
      fun}`: the checkout stays on `main`, and the writer branch is checked
      out in a linked worktree at `fun.(prefix)` (a git server)
    * `:integrate` - `:auto`, `:manual` (the default), or a function of the
      prefix giving either: whether the holder integrates a writer branch
      as soon as it is announced, or only on `integrate/3`
    * `:main` - the branch the token guards, `"main"`
    * `:remote` - the git remote commits go through for a `:git_remote`
      transport, `"origin"`; `nil` for a writer whose repositories are the
      git server's own (others push to them): nothing is pushed, and the
      branches others announce are read from its own refs
    * `:git_opts` - the network options of `GitStore.GitRepo` (`:timeout`,
      `:credentials`, `:headers`, `:lfs_transfer`), or a function of the
      prefix returning them; `[]`
    * `:layouts` - the repo layouts (`GitStore.Schema.Repo`) whose paths
      `intent/3` may be given, found by prefix (`<name>-<id>`); `[]`
    * `:idle_timeout` - ms after which a repository's server, with nothing
      in flight, stops; `60_000`
    * `:takeover_after` - ms of unreachable claims after which the holder
      may be taken over (`take_over/2`), `86_400_000` (a day)
    * `:clock` - the current time, `&DateTime.utc_now/0`: for tests

  ## Writing

  `intent/3` answers where a write of a given sensibility may go now
  (§5.1):

  | Holds the token | Sensibility | Answer |
  |---|---|---|
  | yes | any | `{:ok, :main}` |
  | no | `:free` | `{:ok, {:branch, name}}`, no claim |
  | no | `:branch` | claims; received in time: `{:ok, :main}`; otherwise `{:ok, {:branch, name}, reason}` |
  | no | `:forbid` | claims; received in time: `{:ok, :main}`; otherwise `{:error, reason}` |

  `reason` is `:pending` (the holder's user has not answered: the handover
  may still come, announced by `{:holder, writer, epoch}`), `:refused`,
  `:unreachable`, or `{:not_synced, error}` (offered, but the commits up to
  the fence could not be had). A `:refused` or `:unreachable` is answered
  again for `:claim_ttl` without sending anything; concurrent intents wait
  for the one claim in flight.

  While the token is being handed over (from the fence commit to the grant
  or the cancel), the holder writes on its writer branch too. A repository
  nobody holds (no record, no holder in `main`'s history) is not under the
  consensus: `{:ok, :main}`, as before, until a writer adopts it
  (`adopt/2`).

  ## Integration

  Writers without the token commit on their writer branch. Each commit, on
  `main` by the holder or on a writer branch, is announced to the other
  writers (`Message.Written`, after a push for a `:git_remote` transport,
  with a pack for a `:pack` one). The holder integrates a writer branch
  when announced (`integrate: :auto`) or on `integrate/3`: a commit that
  applies is cherry-picked; one that only inserts `:free`, `rekey: true`
  documents that `main` already has at that key gives them a new key (a
  new UUID, or the next free `GitStore.Timestamp` at its truncation), their
  collections and the key in their file with them (`GitStore-Rekeyed: <old>
  <new>`); anything else stops integration of that branch at that commit,
  for the consumer to merge (`resolve/5`). Writers without the token follow
  `main` when the holder announces it: their `main` moves to the holder's,
  and their branch is rebuilt on it (`GitStore.GitRepo.rebuild/3`),
  dropping what was integrated.

  ## Takeover

  A holder out of reach keeps its token: nobody gets it, until a user takes
  it over (`take_over/2`) once claims have found it unreachable for
  `:takeover_after`; `{:takeover_possible, holder, since}` tells the
  consumer when. Two writers may then each believe they hold it: the old
  holder, until it learns of the takeover from an announced `main` with a
  higher epoch, a peer's `not_holder`, or its push of `main` refused. Two
  takeovers at one epoch: the one the git server got first wins, and
  without a server, the smaller writer id. The loser is a **stale holder**:
  its commits since the last one `main` has move to its writer branch, its
  `main` is reset, its token dropped, and `{:token_lost, epoch}` published.
  Its commits are then integrated as any writer's, `:forbid` paths always
  by a person (`resolve/5`).

  `write/4` asks `intent/3`, moves the checkout as answered, and runs the
  writes in a transaction; with `consensus: MyApp.Consensus` in the Ecto
  repo's config, the adapter checks what they actually wrote (see
  [Consensus](GitStore.Adapter.html#module-consensus)).

  ## The checkout

  The checkout follows the token: when this writer gets it, `main` is moved
  to the fence and checked out; when it hands it over, its writer branch is
  checked out (created from `main` if absent). With `writer_checkout:
  {:worktree, fun}`, `main` stays checked out and the writer branch lives in
  its worktree. Those moves, and the commits the service makes on `main`,
  hold the Ecto repo's transaction lock: never call `intent/3` inside a
  transaction.

  ## Events

  `subscribe/2` subscribes the calling process to the events of one
  repository, by its prefix, or of all of them (`:all`). Each arrives as
  `{GitStore.Consensus, prefix, event}`, `event` one of `t:event/0`:

  | Event | When |
  |---|---|
  | `{:written, ref, sha, writer}` | `ref` of the repository moved to `sha`: written here, or announced by another writer |
  | `{:holder, writer, epoch}` | the token moved (to this writer: it may write `main` now) |
  | `{:claimed, claimant, ref}` | to the holder: `claimant` asks for the token, to answer with `ref` |
  | `{:claim, reason}` | to the claimant: its claim ended without the token |
  | `{:takeover_possible, holder, since}` | the holder has been out of reach since `since` |
  | `{:token_lost, epoch}` | this writer's token was taken over |
  | `{:conflict, writer, commit, paths}` | a commit of `writer` does not apply on `main` |
  | `{:integrated, writer, sha}` | a writer branch was folded into `main`, up to `sha` |

  Events are notifications, not data: everything they say is learnt again
  on the next fetch. A writer that missed them is late, never wrong.
  """
  use Supervisor

  alias GitStore.Adapter
  alias GitStore.Consensus.Message
  alias GitStore.Consensus.RepoServer
  alias GitStore.Consensus.Sensibility
  alias GitStore.Consensus.Token
  alias GitStore.GitRepo
  alias GitStore.Utils

  @typedoc "A service, by its name."
  @type service :: atom()

  @typedoc "Why a claim did not give the token: see [Writing](#module-writing)."
  @type reason :: :pending | :refused | :unreachable | {:not_synced, term()}

  @type event ::
          {:written, ref :: String.t(), GitRepo.sha(), Token.writer()}
          | {:holder, Token.writer(), epoch :: pos_integer()}
          | {:claimed, claimant :: Token.writer(), reference()}
          | {:claim, :refused | :unreachable | {:not_synced, term()}}
          | {:takeover_possible, holder :: Token.writer(), since :: DateTime.t()}
          | {:token_lost, epoch :: pos_integer()}
          | {:conflict, Token.writer(), commit :: GitRepo.sha(), paths :: [Path.t()]}
          | {:integrated, Token.writer(), GitRepo.sha()}

  @type intent ::
          {:ok, :main}
          | {:ok, {:branch, String.t()}}
          | {:ok, {:branch, String.t()}, reason()}
          | {:error, reason() | {:not_found, String.t()}}

  @defaults [
    transports: [],
    branch_name: nil,
    release_policy: nil,
    claim_wait: 3_000,
    claim_ttl: 5_000,
    answer_timeout: 600_000,
    offer_timeout: 60_000,
    writer_checkout: :switch,
    integrate: :manual,
    main: "main",
    remote: "origin",
    git_opts: [],
    layouts: [],
    idle_timeout: 60_000,
    takeover_after: 86_400_000,
    clock: nil
  ]

  @doc "Starts the service: see [Options](#module-options)."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    config = config!(opts)
    Supervisor.start_link(__MODULE__, config, name: config.name)
  end

  defp config!(opts) do
    opts = Keyword.validate!(opts, [:name, :repo, :writer | @defaults])
    config = Map.merge(%{name: nil, repo: nil, writer: nil}, Map.new(opts))

    config = %{
      config
      | branch_name: config.branch_name || (&"writer/#{&1}"),
        release_policy: config.release_policy || fn _prefix, _claimant -> :refuse end,
        clock: config.clock || (&DateTime.utc_now/0)
    }

    for {key, valid?, what} <- checks(), do: check!(valid?.(config[key]), key, what)
    config
  end

  defp checks do
    positive = &(is_integer(&1) and &1 > 0)
    name = &(is_binary(&1) and &1 != "")

    [
      {:name, &(is_atom(&1) and &1 != nil), "an atom"},
      {:repo, &(is_atom(&1) and &1 != nil), "an Ecto repo"},
      {:writer, &Token.writer?/1, "a writer id"},
      {:transports, &transports?/1, "a list of {module, opts}"},
      {:claim_wait, positive, "a positive integer"},
      {:claim_ttl, positive, "a positive integer"},
      {:answer_timeout, positive, "a positive integer"},
      {:offer_timeout, positive, "a positive integer"},
      {:idle_timeout, positive, "a positive integer"},
      {:takeover_after, &(is_integer(&1) and &1 >= 0), "a non-negative integer"},
      {:clock, &is_function(&1, 0), "a function returning a DateTime"},
      {:integrate, &(&1 in [:auto, :manual] or is_function(&1, 1)),
       ":auto, :manual or a function of the prefix"},
      {:main, name, "a branch name"},
      {:remote, &(is_nil(&1) or name.(&1)), "a remote name, or nil"},
      {:git_opts, &(is_list(&1) or is_function(&1, 1)),
       "a keyword list or a function of the prefix"},
      {:layouts, &is_list/1, "a list of repo layouts"},
      {:writer_checkout, &writer_checkout?/1, ":switch or {:worktree, fun}"},
      {:branch_name, &is_function(&1, 1), "a function of the writer id"},
      {:release_policy, &is_function(&1, 2), "a function of the prefix and the claimant"}
    ]
  end

  defp transports?(transports) do
    is_list(transports) and
      Enum.all?(transports, &match?({m, o} when is_atom(m) and is_list(o), &1))
  end

  defp writer_checkout?(:switch), do: true
  defp writer_checkout?({:worktree, fun}), do: is_function(fun, 1)
  defp writer_checkout?(_other), do: false

  defp check!(true, _key, _what), do: :ok
  defp check!(false, key, what), do: raise(ArgumentError, "#{inspect(key)} must be #{what}")

  @impl Supervisor
  def init(config) do
    transports =
      for {module, transport_opts} <- config.transports do
        {module, Keyword.merge(transport_opts, service: config.name, writer: config.writer)}
      end

    config = %{config | transports: transports}
    meta = [writer: config.writer, transports: transports, config: config]

    children =
      [
        {Registry, keys: :duplicate, name: registry(config.name), meta: meta},
        {Registry, keys: :unique, name: servers(config.name)},
        {DynamicSupervisor, name: supervisor(config.name), strategy: :one_for_one}
      ] ++ Enum.map(transports, fn {module, opts} -> module.child_spec(opts) end)

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp registry(service), do: Module.concat(service, Registry)
  defp servers(service), do: Module.concat(service, Servers)
  defp supervisor(service), do: Module.concat(service, RepoSupervisor)

  @doc false
  def config(service), do: meta!(service, :config)

  @doc false
  def server_name(service, prefix), do: {:via, Registry, {servers(service), prefix}}

  @doc "This service's writer id."
  @spec writer(service()) :: Token.writer()
  def writer(service), do: meta!(service, :writer)

  defp meta!(service, key) do
    {:ok, value} = Registry.meta(registry(service), key)
    value
  end

  @doc """
  Where a write to the repository `prefix` may go now, given its
  sensibility, or the paths it writes (resolved with `:layouts`, see
  `GitStore.Consensus.Sensibility.of_paths/2`): see
  [Writing](#module-writing). It does not write: a screen may call it to
  know whether to enable a form.

  Raises `ArgumentError` inside a transaction of the service's Ecto repo.
  """
  @spec intent(service(), String.t(), Sensibility.t() | [Path.t()]) :: intent()
  def intent(service, prefix, sensibility_or_paths) do
    config = config(service)

    if Adapter.in_transaction?(Utils.adapter_meta(config.repo)),
      do: raise(ArgumentError, "intent/3 cannot claim inside a transaction")

    sensibility = sensibility!(config, prefix, sensibility_or_paths)
    call(service, prefix, {:intent, sensibility}, config.claim_wait + 5_000)
  end

  defp sensibility!(_config, _prefix, sensibility) when sensibility in [:free, :branch, :forbid],
    do: sensibility

  defp sensibility!(config, prefix, paths) when is_list(paths) do
    layout =
      Enum.find(config.layouts, &String.starts_with?(prefix, &1.__git_schema__(:name) <> "-")) ||
        raise ArgumentError, "no layout in :layouts for #{inspect(prefix)}"

    Sensibility.of_paths(layout, paths)
  end

  @doc """
  Writes the repository `prefix` where the consensus allows: asks
  `intent/3` for `declared` (a sensibility, the paths written, or the
  document schemas written, `GitStore.Schema.collision/1`), moves the
  checkout there (or selects the writer branch's worktree), **outside** any
  transaction, then runs `fun` in a transaction of the service's Ecto repo.

  Returns `fun`'s result and where it was written, `{:ok, result, :main |
  {:branch, name}}`, with the intent's reason when it warns: `{:ok, result,
  {:branch, name}, reason}` (a `:branch` write that could not claim the
  token). `{:error, reason}` for an intent refused (`:forbid`), or the
  transaction's error: `{:consensus, sensibility, paths}` when `fun` wrote
  more than it declared (see [Consensus](GitStore.Adapter.html#module-consensus)).
  """
  @spec write(service(), String.t(), Sensibility.t() | [Path.t()] | [module()], (-> result)) ::
          {:ok, result, :main | {:branch, String.t()}}
          | {:ok, result, {:branch, String.t()}, reason()}
          | {:error, term()}
        when result: term()
  def write(service, prefix, declared, fun) when is_function(fun, 0) do
    config = config(service)

    case intent(service, prefix, declared(declared)) do
      {:ok, target} -> run(service, config, prefix, target, fun, [])
      {:ok, target, reason} -> run(service, config, prefix, target, fun, [reason])
      {:error, reason} -> {:error, reason}
    end
  end

  defp declared([module | _] = schemas) when is_atom(module) do
    schemas |> Enum.map(&GitStore.Schema.collision/1) |> Enum.reduce(:free, &Sensibility.max/2)
  end

  defp declared(declared), do: declared

  defp run(service, config, prefix, target, fun, warning) do
    with {:ok, worktree} <- call(service, prefix, {:checkout, target}, :infinity) do
      case Adapter.with_checkout(config.repo, prefix, worktree, fn ->
             config.repo.transaction(fun)
           end) do
        {:ok, result} -> List.to_tuple([:ok, result, target | warning])
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Integrates the writer branch of `writer` into `main`, as the holder:
  its commits `main` does not have, oldest first, each applied with its
  author and the trailers `GitStore-Integrated: <writer>/<sha>` and
  `GitStore-Epoch`. See [Integration](#module-integration).

  Returns the commits applied, `[{original, new}]`. `{:error, {:conflict,
  commit, paths}}` when it stopped at `commit` (published as `{:conflict,
  writer, commit, paths}`), until `resolve/5`; `{:error, :not_holder}`.
  """
  @spec integrate(service(), String.t(), Token.writer()) ::
          {:ok, [{GitRepo.sha(), GitRepo.sha()}]} | {:error, term()}
  def integrate(service, prefix, writer),
    do: call(service, prefix, {:integrate, writer}, :infinity)

  @doc """
  Resolves the conflict integration of `writer`'s branch stopped at
  (`commit`): `:merged`, the consumer wrote the merge on `main` itself;
  `:dropped`, the commit is left out. A commit on `main` records it
  (`consensus: merged|dropped <writer>/<sha>`, with its
  `GitStore-Integrated` trailer, so `writer` drops it from its branch too),
  then integration goes on: the result is `integrate/3`'s.
  `{:error, :not_found}` when integration is not stopped at `commit`.
  """
  @spec resolve(service(), String.t(), Token.writer(), GitRepo.sha(), :merged | :dropped) ::
          {:ok, [{GitRepo.sha(), GitRepo.sha()}]} | {:error, term()}
  def resolve(service, prefix, writer, commit, how) when how in [:merged, :dropped],
    do: call(service, prefix, {:resolve, writer, commit, how}, :infinity)

  @doc """
  Takes over the token of the repository `prefix` from a holder that has
  been out of reach for `:takeover_after`, counted from this writer's
  first unreachable claim (kept in `.git/config` across restarts, cleared
  when the holder answers). The consumer asks its user first: changes the
  old holder made meanwhile may conflict. See [Takeover](#module-takeover).

  A takeover commit on `main` (`consensus: token taken over by <writer>`,
  `GitStore-Takeover: <old holder>`), at an epoch above the highest this
  writer has seen; it holds the token from then on. `{:error,
  :too_early}` before `:takeover_after`, writing nothing; `{:error,
  :holder}` when it holds the token already.
  """
  @spec take_over(service(), String.t()) :: {:ok, Token.t()} | {:error, term()}
  def take_over(service, prefix), do: call(service, prefix, :take_over, :infinity)

  @doc """
  Announces again what this writer has of the repository `prefix` to the
  writers its transports reach: `main` if it holds the token, its writer
  branch otherwise. Each commit is announced already: call it when writers
  meet again after being apart (a network back, a peer found).
  """
  @spec announce(service(), String.t()) :: :ok | {:error, term()}
  def announce(service, prefix), do: call(service, prefix, :announce, :infinity)

  @doc false
  # The adapter committed the repository `prefix` at `path`: the server
  # announces it. Never waits: the caller holds the transaction lock.
  @spec committed(service(), String.t(), Path.t()) :: :ok
  def committed(service, prefix, path) do
    case Registry.lookup(servers(service), prefix) do
      [{pid, _value}] ->
        GenServer.cast(pid, {:committed, path})

      [] ->
        {:ok, _pid} =
          Task.start(fn ->
            with {:ok, pid} <- server(service, prefix),
                 do: GenServer.cast(pid, {:committed, path})
          end)

        :ok
    end
  end

  @doc """
  Answers a claim the release policy asked about with `{:ask, ref}`:
  `:accept` hands the token over, `:refuse` refuses it.
  `{:error, :not_found}` when no claim waits for `ref` (answered, timed out).
  """
  @spec answer(service(), reference(), :accept | :refuse) :: :ok | {:error, :not_found}
  def answer(service, ref, answer) when answer in [:accept, :refuse] do
    case Registry.lookup(registry(service), {:answer, ref}) do
      [{pid, _value} | _] -> GenServer.call(pid, {:answer, ref, answer})
      [] -> {:error, :not_found}
    end
  end

  @doc false
  def register_answer(service, ref), do: Registry.register(registry(service), {:answer, ref}, nil)

  @doc false
  def unregister_answer(service, ref), do: Registry.unregister(registry(service), {:answer, ref})

  @doc """
  Adopts the repository `prefix`, written before it had a consensus: this
  writer holds its token at epoch 1, from a first handover commit on
  `main` (`GitStore.Consensus.History.adopt/3`). `{:error, :adopted}` if
  `main` already names a holder.
  """
  @spec adopt(service(), String.t()) :: {:ok, Token.t()} | {:error, term()}
  def adopt(service, prefix), do: call(service, prefix, :adopt, :infinity)

  @doc """
  What this writer knows of the repository `prefix`'s token: a map with

    * `:holds` - whether it holds it, and may write `main`
    * `:token` - its token while it holds it, else `nil`
    * `:holder` - the holder `main`'s history names (a `Token`, or `nil`)
    * `:claim` - its own claim: `nil`, `:pending` or `{:accepted, epoch}`
    * `:claimed_by` - a claim it is asking about or handing the token to
    * `:given` - a handover it sent, not yet confirmed: `{writer, epoch}`
    * `:branch` - its writer branch, and `:ahead`, its commits not in `main`
  """
  @spec status(service(), String.t()) :: {:ok, map()} | {:error, term()}
  def status(service, prefix), do: call(service, prefix, :status, 30_000)

  # A server that just stopped may still be registered: once more.
  defp call(service, prefix, request, timeout, retries \\ 3) do
    with {:ok, pid} <- server(service, prefix), do: GenServer.call(pid, request, timeout)
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal] and retries > 0 ->
      Process.sleep(10)
      call(service, prefix, request, timeout, retries - 1)
  end

  # The repository's server, started if it is not.
  defp server(service, prefix) do
    case Registry.lookup(servers(service), prefix) do
      [{pid, _value}] ->
        {:ok, pid}

      [] ->
        case DynamicSupervisor.start_child(supervisor(service), {RepoServer, {service, prefix}}) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, {:not_found, _prefix} = reason} -> {:error, reason}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @doc """
  Subscribes the calling process to the events of the repository `prefix`,
  or of every repository with `:all`. Subscribing twice delivers twice.
  """
  @spec subscribe(service(), String.t() | :all) :: :ok
  def subscribe(service, prefix) when is_binary(prefix) or prefix == :all do
    {:ok, _owner} = Registry.register(registry(service), {:events, prefix}, nil)
    :ok
  end

  @doc "Unsubscribes the calling process from `prefix` (or `:all`)."
  @spec unsubscribe(service(), String.t() | :all) :: :ok
  def unsubscribe(service, prefix) when is_binary(prefix) or prefix == :all,
    do: Registry.unregister(registry(service), {:events, prefix})

  @doc """
  Publishes `event` of the repository `prefix` to its subscribers and to
  those of `:all`.
  """
  @spec publish(service(), String.t(), event()) :: :ok
  def publish(service, prefix, event) when is_binary(prefix) do
    for key <- [{:events, prefix}, {:events, :all}] do
      Registry.dispatch(registry(service), key, fn entries ->
        for {pid, _value} <- entries, do: send(pid, {__MODULE__, prefix, event})
      end)
    end

    :ok
  end

  @doc """
  Hands a message a transport received to the service, `from` the writer id
  the transport authenticated (`GitStore.Consensus.Transport`).

  A `Message.Written` is published as the event `{:written, ref, sha,
  writer}` of its repository. Every message goes to the repository's
  server, started if the repository is checked out here, as
  `{GitStore.Consensus.Message, from, message}`; a message about a
  repository this writer does not have is dropped. `{:error,
  :invalid_sender}` when `from` is not a writer id.
  """
  @spec deliver(service(), Token.writer(), Message.t()) :: :ok | {:error, :invalid_sender}
  def deliver(service, from, message) do
    if Token.writer?(from) do
      with %Message.Written{repo: repo, ref: ref, sha: sha, writer: writer} <- message,
           do: publish(service, repo, {:written, ref, sha, writer})

      prefix = Message.repo(message)
      key = {:inbox, prefix}

      if Registry.lookup(registry(service), key) == [], do: server(service, prefix)

      Registry.dispatch(registry(service), key, fn entries ->
        for {pid, _value} <- entries, do: send(pid, {Message, from, message})
      end)
    else
      {:error, :invalid_sender}
    end
  end

  @doc false
  # The calling process handles the messages of the repository `prefix`.
  @spec register_inbox(service(), String.t()) :: :ok
  def register_inbox(service, prefix) when is_binary(prefix) do
    {:ok, _owner} = Registry.register(registry(service), {:inbox, prefix}, nil)
    :ok
  end

  @doc """
  Sends `message` to the writer `to` on the first transport that reaches
  it, in the order they were given: `{:error, :not_connected}` if none does.
  """
  @spec send(service(), Token.writer(), Message.t()) :: :ok | {:error, :not_connected}
  def send(service, to, message) do
    Enum.find_value(meta!(service, :transports), {:error, :not_connected}, fn {module, opts} ->
      if module.send(opts, to, message) == :ok, do: :ok
    end)
  end

  @doc "Broadcasts `message` about the repository `prefix` on every transport."
  @spec broadcast(service(), String.t(), Message.t()) :: :ok
  def broadcast(service, prefix, message) do
    for {module, opts} <- meta!(service, :transports),
        do: :ok = module.broadcast(opts, prefix, message)

    :ok
  end

  @doc "The writers some transport reaches now."
  @spec reachable(service()) :: [Token.writer()]
  def reachable(service) do
    service
    |> meta!(:transports)
    |> Enum.flat_map(fn {module, opts} -> module.reachable(opts) end)
    |> Enum.uniq()
  end

  @doc false
  # The first transport reaching `to`: commits go as it carries them.
  @spec transport_to(service(), Token.writer()) :: {module(), keyword()} | nil
  def transport_to(service, to) do
    Enum.find(meta!(service, :transports), fn {module, opts} -> to in module.reachable(opts) end)
  end
end
