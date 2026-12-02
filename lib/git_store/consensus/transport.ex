defmodule GitStore.Consensus.Transport do
  @moduledoc """
  How writers reach each other, however the consumer can: a server relaying
  messages between the devices that reach it, the local network of a ship...
  A `GitStore.Consensus` service uses all its transports at once: a message
  goes out on the first that reaches its receiver, a broadcast on each.
  See `docs/consensus.md` §6.3.

  A transport is a module, given to the service with its options:

      {GitStore.Consensus,
       name: MyApp.Consensus,
       writer: device_id,
       transports: [{MyApp.RelayTransport, url: "..."}]}

  The service starts it as its child with `child_spec/1`, and calls it, with
  the same options each time: the transport's own, plus `:service`, the
  service's name, and `:writer`, this writer's id.

  ## Inbound messages

  A transport hands each message it receives to
  `GitStore.Consensus.deliver/3`, with the sender's writer id **as the
  transport authenticated it**: git_store trusts that id, nothing else. A
  message never names its sender itself. Whether that writer may have the
  repository is the consumer's to judge (its release policy).

  Messages are `GitStore.Consensus.Message` structs; a transport that
  carries them as JSON uses `GitStore.Consensus.Message.encode/1` and
  `GitStore.Consensus.Message.decode/2`, an offer's pack beside the JSON.

  `GitStore.Consensus.Transport.Local` is the reference implementation.
  """
  alias GitStore.Consensus.Message
  alias GitStore.Consensus.Token

  @typedoc "The transport's options, with `:service` and `:writer` added."
  @type opts :: keyword()

  @doc "The child the service starts for this transport."
  @callback child_spec(opts()) :: Supervisor.child_spec()

  @doc """
  Sends `message` to the writer `to`: `{:error, :not_connected}` when this
  transport does not reach it now. `:ok` means sent, not received.
  """
  @callback send(opts(), to :: Token.writer(), Message.t()) :: :ok | {:error, :not_connected}

  @doc """
  Sends `message` to every writer this transport reaches that may have the
  repository `repo` (all of them, for a transport that cannot tell).
  """
  @callback broadcast(opts(), repo :: String.t(), Message.t()) :: :ok

  @doc "The writers this transport reaches now, this one excepted."
  @callback reachable(opts()) :: [Token.writer()]

  @doc """
  How commits travel with its messages: `:git_remote`, through a git server
  both ends reach (an offer carries no pack); `:pack`, in the messages.
  """
  @callback carries() :: :git_remote | :pack
end
