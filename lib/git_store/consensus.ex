defmodule GitStore.Consensus do
  @moduledoc """
  The consensus service of a root of repositories: who writes each one's
  `main`. See `docs/consensus.md` for the design.

  This is its frame: the writer's transports (`GitStore.Consensus.Transport`)
  and its events.

      children = [
        {GitStore.Consensus,
         name: MyApp.Consensus,
         writer: device_id,
         transports: [{MyApp.RelayTransport, []}]}
      ]

  Options:

    * `:name` - an atom, required: the service's name
    * `:writer` - this writer's id, required (`GitStore.Consensus.Token`)
    * `:transports` - `{module, opts}` each, started in order as children

  ## Events

  `subscribe/2` subscribes the calling process to the events of one
  repository, by its prefix, or of all of them (`:all`). Each arrives as
  `{GitStore.Consensus, prefix, event}`, `event` one of `t:event/0`:

  | Event | When |
  |---|---|
  | `{:written, ref, sha, writer}` | `ref` of the repository moved to `sha`: written here, or announced by another writer |
  | `{:holder, writer, epoch}` | the token moved (to this writer: it may write `main` now) |
  | `{:claimed, claimant, ref}` | to the holder: `claimant` asks for the token, to answer with `ref` |
  | `{:claim, :refused \\| :unreachable}` | to the claimant: its pending claim ended without the token |
  | `{:takeover_possible, holder, since}` | the holder has been out of reach since `since` |
  | `{:token_lost, epoch}` | this writer's token was taken over |
  | `{:conflict, writer, commit, paths}` | a commit of `writer` does not apply on `main` |
  | `{:integrated, writer, sha}` | a writer branch was folded into `main`, up to `sha` |

  Events are notifications, not data: everything they say is learnt again
  on the next fetch. A writer that missed them is late, never wrong.
  """
  use Supervisor

  alias GitStore.Consensus.Message
  alias GitStore.Consensus.Token
  alias GitStore.GitRepo

  @typedoc "A service, by its name."
  @type service :: atom()

  @type event ::
          {:written, ref :: String.t(), GitRepo.sha(), Token.writer()}
          | {:holder, Token.writer(), epoch :: pos_integer()}
          | {:claimed, claimant :: Token.writer(), reference()}
          | {:claim, :refused | :unreachable}
          | {:takeover_possible, holder :: Token.writer(), since :: DateTime.t()}
          | {:token_lost, epoch :: pos_integer()}
          | {:conflict, Token.writer(), commit :: GitRepo.sha(), paths :: [Path.t()]}
          | {:integrated, Token.writer(), GitRepo.sha()}

  @doc "Starts the service: see the options above."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    opts = Keyword.validate!(opts, [:name, :writer, transports: []])
    name = opts[:name]

    unless is_atom(name) and name != nil,
      do: raise(ArgumentError, ":name must be an atom, got: #{inspect(name)}")

    Token.writer!(opts[:writer])
    Supervisor.start_link(__MODULE__, opts, name: name)
  end

  @impl Supervisor
  def init(opts) do
    name = opts[:name]

    transports =
      for {module, transport_opts} <- opts[:transports] do
        {module, Keyword.merge(transport_opts, service: name, writer: opts[:writer])}
      end

    meta = [writer: opts[:writer], transports: transports]
    registry = {Registry, keys: :duplicate, name: registry(name), meta: meta}
    children = [registry | Enum.map(transports, fn {module, opts} -> module.child_spec(opts) end)]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp registry(service), do: Module.concat(service, Registry)

  @doc "This service's writer id."
  @spec writer(service()) :: Token.writer()
  def writer(service), do: meta!(service, :writer)

  defp meta!(service, key) do
    {:ok, value} = Registry.meta(registry(service), key)
    value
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
  writer}` of its repository. Any other message goes to the processes that
  handle that repository's messages (the service's, from 22.5): each gets
  `{GitStore.Consensus.Message, from, message}`; with none, it is dropped.
  `{:error, :invalid_sender}` when `from` is not a writer id.
  """
  @spec deliver(service(), Token.writer(), Message.t()) :: :ok | {:error, :invalid_sender}
  def deliver(service, from, message) do
    cond do
      not Token.writer?(from) ->
        {:error, :invalid_sender}

      match?(%Message.Written{}, message) ->
        %Message.Written{repo: repo, ref: ref, sha: sha, writer: writer} = message
        publish(service, repo, {:written, ref, sha, writer})

      true ->
        Registry.dispatch(registry(service), {:inbox, Message.repo(message)}, fn entries ->
          for {pid, _value} <- entries, do: send(pid, {Message, from, message})
        end)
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
end
