defmodule GitStore.Adapter.Keeper do
  @moduledoc false
  # The Ecto repo's child. The `Egit.Repo` process belongs to egit's own
  # supervisor, registered by path, and is reached with `Egit.open/1`; this
  # process makes sure it is up and opens it again when it goes down. It must
  # not stop for that: Ecto supervises it with `max_restarts: 0`.
  #
  # With `flat: true`, the root is a plain directory holding the repositories:
  # this process only creates it. They are opened when written to.
  #
  # `initial_branch` is for a repository that is not there yet.
  use GenServer

  alias GitStore.Adapter.GitDir

  require Logger

  @retry 1_000

  def start_link(path, flat, initial_branch) do
    GenServer.start_link(__MODULE__, {path, flat, initial_branch})
  end

  @impl GenServer
  def init({path, true, initial_branch}) do
    case File.mkdir_p(path) do
      :ok -> {:ok, %{path: path, initial_branch: initial_branch, ref: nil}}
      {:error, reason} -> {:stop, reason}
    end
  end

  def init({path, false, initial_branch}) do
    case GitDir.open(path, initial_branch) do
      {:ok, repo} ->
        {:ok, %{path: path, initial_branch: initial_branch, ref: Process.monitor(repo)}}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{ref: ref} = state) do
    handle_info(:open, %{state | ref: nil})
  end

  def handle_info(:open, %{path: path, initial_branch: initial_branch} = state) do
    case GitDir.open(path, initial_branch) do
      {:ok, repo} ->
        {:noreply, %{state | ref: Process.monitor(repo)}}

      {:error, reason} ->
        Logger.warning("cannot open git repository #{path}: #{inspect(reason)}")
        Process.send_after(self(), :open, @retry)
        {:noreply, state}
    end
  end
end
