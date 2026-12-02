defmodule GitStore.Consensus.Guard do
  @moduledoc false
  # What GitStore.Adapter checks before it commits a repository, with
  # `consensus:` in its repo config: the paths the transaction wrote against
  # the branch checked out, and the trailers of the commit. See
  # GitStore.Consensus, "The guard".

  alias GitStore.Consensus
  alias GitStore.Consensus.History
  alias GitStore.Consensus.Record
  alias GitStore.Consensus.Sensibility
  alias GitStore.Consensus.Token
  alias GitStore.GitRepo

  @type result ::
          {:ok, [GitRepo.trailer()]}
          | {:create, Token.writer(), [GitRepo.trailer()]}
          | {:error, {:consensus, Sensibility.t(), [Path.t()]}}

  @doc false
  # `rels`, the paths written in the repository at `path`, the prefix
  # `prefix`.
  @spec check(Consensus.service(), Path.t(), String.t(), [Path.t()]) :: result()
  def check(service, path, prefix, rels) do
    config = Consensus.config(service)
    git_repo = %GitRepo{path: path}

    case GitRepo.resolve(git_repo, "HEAD") do
      {:error, _unborn} -> {:create, config.writer, History.creation_trailers(config.writer)}
      {:ok, _sha} -> check(config, git_repo, prefix, rels, GitRepo.current_branch(path))
    end
  end

  defp check(%{main: main} = config, git_repo, prefix, rels, {:ok, main}) do
    {:ok, record} = Record.read(git_repo)

    case {record.token, History.holder(git_repo, main)} do
      {%Token{epoch: epoch}, _history} -> {:ok, [{"GitStore-Epoch", Integer.to_string(epoch)}]}
      # Not under a consensus: written as before.
      {nil, {:ok, nil}} -> {:ok, []}
      {nil, _holder} -> {:error, {:consensus, sensibility(config, prefix, rels), rels}}
    end
  end

  defp check(config, _git_repo, prefix, rels, {:ok, _writer_branch}) do
    layout = layout!(config, prefix)
    by_path = Map.new(rels, &{&1, Sensibility.of_path(layout, &1)})

    case for({rel, :forbid} <- by_path, do: rel) do
      [] ->
        collision = by_path |> Map.values() |> Enum.reduce(:free, &Sensibility.max/2)

        {:ok,
         [{"GitStore-Writer", config.writer}, {"GitStore-Collision", Atom.to_string(collision)}]}

      forbidden ->
        {:error, {:consensus, :forbid, Enum.sort(forbidden)}}
    end
  end

  defp check(config, _git_repo, prefix, rels, {:error, _detached}),
    do: {:error, {:consensus, sensibility(config, prefix, rels), rels}}

  defp sensibility(config, prefix, rels), do: Sensibility.of_paths(layout!(config, prefix), rels)

  @doc false
  # The repo layout of `prefix`, `<name>-<id>`, among the service's.
  @spec layout!(map(), String.t()) :: module()
  def layout!(config, prefix) do
    layout(config, prefix) || raise ArgumentError, "no layout in :layouts for #{inspect(prefix)}"
  end

  @doc false
  @spec layout(map(), String.t()) :: module() | nil
  def layout(config, prefix),
    do: Enum.find(config.layouts, &String.starts_with?(prefix, &1.__git_schema__(:name) <> "-"))
end
