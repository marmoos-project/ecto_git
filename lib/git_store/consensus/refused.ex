defmodule GitStore.Consensus.Refused do
  @moduledoc """
  Raised by a write outside a transaction that the consensus refuses (see
  [Consensus](GitStore.Adapter.html#module-consensus)): `sensibility` is that
  of the `paths` refused. In a transaction, the refusal is the
  transaction's `{:error, {:consensus, sensibility, paths}}` instead.
  """
  defexception [:sensibility, :paths]

  @impl Exception
  def message(%{sensibility: sensibility, paths: paths}),
    do: "the consensus refuses a #{sensibility} write here: #{Enum.join(paths, ", ")}"
end
