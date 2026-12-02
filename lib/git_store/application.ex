defmodule GitStore.Application do
  @moduledoc false
  use Application

  alias GitStore.Consensus.Transport.Local

  @impl Application
  def start(_type, _args) do
    children = [
      GitStore.GitRepo.Worker,
      {Registry, keys: :unique, name: Local.registry()}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: GitStore.Supervisor)
  end
end
