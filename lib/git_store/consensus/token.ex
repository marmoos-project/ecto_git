defmodule GitStore.Consensus.Token do
  @moduledoc """
  The right to write a repository's `main`, and who has it.

    * `repo` - the repository, its prefix (`"ship-…"`)
    * `holder` - the writer holding it
    * `epoch` - raised each time the token moves, from `1`
    * `fence` - the commit of `main` that gave it to `holder`: a handover,
      a "token kept" or a takeover commit, or the first commit of the
      repository for its creator (`GitStore.Consensus.History`)

  No registry knows who holds a token. The holder's own `.git/config` does
  (`GitStore.Consensus.Record`), and `main`'s history says who held it as of
  any commit (`GitStore.Consensus.History.holder/2`). See the consensus
  design, `docs/consensus.md` §4.

  ## Writer ids

  A writer id is given by the consumer (a device's UUID), and written in
  commit trailers and in `.git/config`: it must be a non-empty string without
  whitespace or control characters (`writer?/1`).
  """
  @enforce_keys [:repo, :holder, :epoch, :fence]
  defstruct [:repo, :holder, :epoch, :fence]

  @typedoc "A writer's id: `\"device-…\"`."
  @type writer :: String.t()

  @type t :: %__MODULE__{
          repo: String.t(),
          holder: writer(),
          epoch: pos_integer(),
          fence: GitStore.GitRepo.sha()
        }

  @doc "Whether `writer` is a valid writer id: see [Writer ids](#module-writer-ids)."
  @spec writer?(term()) :: boolean()
  def writer?(writer) when is_binary(writer) and writer != "" do
    String.valid?(writer) and not String.match?(writer, ~r/[\s\p{Cc}]/u)
  end

  def writer?(_writer), do: false

  @doc false
  @spec writer!(term()) :: writer()
  def writer!(writer) do
    if writer?(writer),
      do: writer,
      else: raise(ArgumentError, "invalid writer id: #{inspect(writer)}")
  end
end
