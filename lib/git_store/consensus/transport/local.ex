defmodule GitStore.Consensus.Transport.Local do
  @moduledoc """
  A `GitStore.Consensus.Transport` between the services of one BEAM, each
  known by its writer id: for tests, and the reference behaviour of a
  transport.

      {GitStore.Consensus,
       name: A.Consensus, writer: "device-a",
       transports: [{GitStore.Consensus.Transport.Local, []}]}

  Every message goes through JSON on the way (`GitStore.Consensus.Message`),
  an offer's pack beside it, as a real transport would carry them, and is
  handed to the receiver's `GitStore.Consensus.deliver/3` with the sender's
  id. Commits travel in the messages (`carries/0` is `:pack`).

  Any two writers reach each other, until `disconnect/2` separates them (a
  partition, both ways); `reconnect/2` joins them again. A writer id is
  registered once per BEAM: two services with the same writer cannot both
  use this transport.
  """
  @behaviour GitStore.Consensus.Transport

  use GenServer

  alias GitStore.Consensus
  alias GitStore.Consensus.Message

  @registry __MODULE__.Writers

  @doc false
  def registry, do: @registry

  @impl GitStore.Consensus.Transport
  def child_spec(opts) do
    %{id: {__MODULE__, opts[:writer]}, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl GenServer
  def init(opts) do
    case Registry.register(@registry, opts[:writer], opts[:service]) do
      {:ok, _owner} -> {:ok, nil}
      {:error, {:already_registered, _pid}} -> {:stop, {:already_registered, opts[:writer]}}
    end
  end

  @impl GitStore.Consensus.Transport
  def send(opts, to, message) do
    from = opts[:writer]

    with true <- to != from and connected?(from, to),
         [{_pid, service}] <- Registry.lookup(@registry, to) do
      {:ok, message} = wire(message)
      Consensus.deliver(service, from, message)
      :ok
    else
      _unreachable -> {:error, :not_connected}
    end
  end

  # Through JSON and back, as a transport carries it.
  defp wire(message) do
    {map, pack} = Message.encode(message)
    map |> JSON.encode!() |> JSON.decode!() |> Message.decode(pack)
  end

  @impl GitStore.Consensus.Transport
  def broadcast(opts, _repo, message) do
    for to <- reachable(opts), do: send(opts, to, message)
    :ok
  end

  @impl GitStore.Consensus.Transport
  def reachable(opts) do
    from = opts[:writer]

    @registry
    |> Registry.select([{{:"$1", :_, :_}, [], [:"$1"]}])
    |> Enum.filter(&(&1 != from and connected?(from, &1)))
    |> Enum.sort()
  end

  @impl GitStore.Consensus.Transport
  def carries, do: :pack

  @doc "Separates the writers `a` and `b`: neither reaches the other."
  @spec disconnect(String.t(), String.t()) :: :ok
  def disconnect(a, b), do: Registry.put_meta(@registry, partition(a, b), true)

  @doc "Joins the writers `a` and `b` again after `disconnect/2`."
  @spec reconnect(String.t(), String.t()) :: :ok
  def reconnect(a, b), do: Registry.delete_meta(@registry, partition(a, b))

  defp connected?(a, b), do: Registry.meta(@registry, partition(a, b)) == :error

  defp partition(a, b), do: {:partition, min(a, b), max(a, b)}
end
