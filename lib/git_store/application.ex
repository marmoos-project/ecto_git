defmodule GitStore.Application do
  @moduledoc false
  use Application

  @impl Application
  def start(_type, _args) do
    children = [GitStore.GitRepo.Worker]
    Supervisor.start_link(children, strategy: :one_for_one, name: GitStore.Supervisor)
  end
end
