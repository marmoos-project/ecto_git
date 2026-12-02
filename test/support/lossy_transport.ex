defmodule GitStore.Test.LossyTransport do
  @moduledoc false
  # Transport.Local, but a message may be lost on the way: `drop/2` loses
  # the next messages of a type, silently (send still answers :ok, as a
  # message lost in the network). Every message sent is logged (`sent/0`).
  # The rules and the log live in an Agent the test starts (`start_link/0`).
  @behaviour GitStore.Consensus.Transport

  alias GitStore.Consensus.Transport.Local

  @agent __MODULE__.Rules

  def start_link, do: Agent.start_link(fn -> %{drops: %{}, sent: []} end, name: @agent)

  def child_spec(opts) when is_list(opts), do: Local.child_spec(opts)

  @doc "Loses the next `count` messages of the struct `type` (`:infinity`)."
  def drop(type, count \\ 1), do: Agent.update(@agent, &put_in(&1, [:drops, type], count))

  def deliver_all, do: Agent.update(@agent, &%{&1 | drops: %{}})

  @doc "The messages sent, oldest first, as {from, to, message}."
  def sent, do: Agent.get(@agent, &Enum.reverse(&1.sent))

  def send(opts, to, message), do: forward(opts, to, message)

  defp forward(opts, to, message) do
    if to in Local.reachable(opts) do
      Agent.update(@agent, &%{&1 | sent: [{opts[:writer], to, message} | &1.sent]})
      if lost?(message), do: :ok, else: Local.send(opts, to, message)
    else
      {:error, :not_connected}
    end
  end

  defp lost?(%type{}) do
    Agent.get_and_update(@agent, fn state ->
      case state.drops[type] do
        nil -> {false, state}
        :infinity -> {true, state}
        1 -> {true, update_in(state.drops, &Map.delete(&1, type))}
        n -> {true, put_in(state, [:drops, type], n - 1)}
      end
    end)
  end

  def broadcast(opts, _repo, message) do
    for to <- reachable(opts), do: forward(opts, to, message)
    :ok
  end

  def reachable(opts), do: Local.reachable(opts)

  def carries, do: :pack
end

defmodule GitStore.Test.RemoteTransport do
  @moduledoc false
  # LossyTransport whose commits go through the git remote both ends have.
  @behaviour GitStore.Consensus.Transport

  alias GitStore.Test.LossyTransport

  defdelegate child_spec(opts), to: LossyTransport
  defdelegate send(opts, to, message), to: LossyTransport
  defdelegate broadcast(opts, repo, message), to: LossyTransport
  defdelegate reachable(opts), to: LossyTransport

  def carries, do: :git_remote
end
