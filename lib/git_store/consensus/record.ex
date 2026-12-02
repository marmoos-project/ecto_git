defmodule GitStore.Consensus.Record do
  @moduledoc """
  A writer's consensus record of a repository, in its `.git/config`, so
  that it survives a restart and needs nothing else on the device:

  ```ini
  [gitstore "consensus"]
      holder = device-a          ; this writer, while it holds the token
      epoch = 7
      fence = <sha>
      given = device-b 8         ; a handover sent and not yet confirmed
      accepted = device-a 8      ; an offer accepted, its grant not received
      unreachable = 2026-12-02T10:00:00Z
  ```

    * `token` - the token, while this writer holds it (`holder`, `epoch`
      and `fence`, all three or none)
    * `given` - a handover this writer sent and that its receiver has not
      confirmed yet: the receiver and the epoch given
    * `accepted` - an offer this writer accepted and whose grant it has not
      received yet: the giver and the epoch offered. It does not hold the
      token, and asks the giver again until it has the grant
    * `unreachable_since` - when a claim of this writer first found the
      holder unreachable, for the takeover delay

  `read/1` reads it, `write/2` writes it whole (a `nil` field removes its
  keys), `clear/1` removes it. See the consensus design,
  `docs/consensus.md` §4.1, §6.2 and §7.4.
  """
  alias GitStore.Consensus.Token
  alias GitStore.GitRepo

  defstruct token: nil, given: nil, accepted: nil, unreachable_since: nil

  @type t :: %__MODULE__{
          token: Token.t() | nil,
          given: {Token.writer(), pos_integer()} | nil,
          accepted: {Token.writer(), pos_integer()} | nil,
          unreachable_since: DateTime.t() | nil
        }

  @section "gitstore.consensus."
  @keys ~w(holder epoch fence given accepted unreachable)

  @doc """
  The record of the repository checked out in `git_repo`: an empty one
  (`%Record{}`) for a repository without one. The token's `repo` is the
  repository's directory name, its prefix.

  `{:error, {:invalid, key, value}}` when a key cannot be read, or when
  the token's keys are not all three there.
  """
  @spec read(GitRepo.t()) :: {:ok, t()} | {:error, GitRepo.error()}
  def read(%GitRepo{} = git_repo) do
    with {:ok, values} <- values(git_repo),
         {:ok, token} <- token(git_repo, values),
         {:ok, given} <- pair("given", values["given"]),
         {:ok, accepted} <- pair("accepted", values["accepted"]),
         {:ok, since} <- since(values["unreachable"]) do
      {:ok, %__MODULE__{token: token, given: given, accepted: accepted, unreachable_since: since}}
    end
  end

  defp values(git_repo) do
    Enum.reduce_while(@keys, {:ok, %{}}, fn key, {:ok, acc} ->
      case GitRepo.get_config(git_repo, @section <> key) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp token(_git_repo, values) when not is_map_key(values, "holder") do
    case Map.take(values, ["epoch", "fence"]) |> Enum.at(0) do
      nil -> {:ok, nil}
      {key, value} -> {:error, {:invalid, key, value}}
    end
  end

  defp token(git_repo, %{"holder" => holder} = values) do
    with {:ok, holder} <- writer("holder", holder),
         {:ok, epoch} <- epoch("epoch", values["epoch"]),
         {:ok, fence} <- sha("fence", values["fence"]) do
      repo = Path.basename(git_repo.path)
      {:ok, %Token{repo: repo, holder: holder, epoch: epoch, fence: fence}}
    end
  end

  defp pair(_key, nil), do: {:ok, nil}

  defp pair(key, value) do
    with [writer, epoch] <- String.split(value, " ", trim: true),
         {:ok, writer} <- writer(key, writer),
         {:ok, epoch} <- epoch(key, epoch) do
      {:ok, {writer, epoch}}
    else
      _invalid -> {:error, {:invalid, key, value}}
    end
  end

  defp since(nil), do: {:ok, nil}

  defp since(value) do
    case DateTime.from_iso8601(value) do
      {:ok, since, _offset} -> {:ok, since}
      {:error, _reason} -> {:error, {:invalid, "unreachable", value}}
    end
  end

  defp writer(key, value) do
    if Token.writer?(value), do: {:ok, value}, else: {:error, {:invalid, key, value}}
  end

  defp epoch(key, value) do
    case value && Integer.parse(value) do
      {epoch, ""} when epoch > 0 -> {:ok, epoch}
      _invalid -> {:error, {:invalid, key, value}}
    end
  end

  defp sha(key, value) do
    if is_binary(value) and String.match?(value, ~r/^[0-9a-f]{40}$/),
      do: {:ok, value},
      else: {:error, {:invalid, key, value}}
  end

  @doc """
  Writes `record` to the `.git/config` of `git_repo`, replacing the record
  there: a `nil` field removes its keys. The token's `repo` is not written.

  Raises `ArgumentError` on a field that `read/1` would not read back.
  """
  @spec write(GitRepo.t(), t()) :: :ok | {:error, GitRepo.error()}
  def write(%GitRepo{} = git_repo, %__MODULE__{} = record) do
    record
    |> entries!()
    |> Enum.reduce_while(:ok, fn
      {key, nil}, :ok -> {:cont, GitRepo.delete_config(git_repo, @section <> key)}
      {key, value}, :ok -> {:cont, GitRepo.put_config(git_repo, @section <> key, value)}
      _entry, error -> {:halt, error}
    end)
  end

  @doc "Removes the record from the `.git/config` of `git_repo`."
  @spec clear(GitRepo.t()) :: :ok | {:error, GitRepo.error()}
  def clear(%GitRepo{} = git_repo), do: write(git_repo, %__MODULE__{})

  defp entries!(%__MODULE__{} = record) do
    token_entries!(record.token) ++
      [
        {"given", pair_entry!("given", record.given)},
        {"accepted", pair_entry!("accepted", record.accepted)},
        {"unreachable", since_entry!(record.unreachable_since)}
      ]
  end

  defp token_entries!(nil), do: [{"holder", nil}, {"epoch", nil}, {"fence", nil}]

  defp token_entries!(%Token{holder: holder, epoch: epoch, fence: fence} = token) do
    unless Token.writer?(holder) and epoch?(epoch) and match?({:ok, _}, sha("fence", fence)),
      do: raise(ArgumentError, "invalid token: #{inspect(token)}")

    [{"holder", holder}, {"epoch", Integer.to_string(epoch)}, {"fence", fence}]
  end

  defp pair_entry!(_key, nil), do: nil

  defp pair_entry!(key, {writer, epoch} = pair) do
    unless Token.writer?(writer) and epoch?(epoch),
      do: raise(ArgumentError, "invalid #{key}: #{inspect(pair)}")

    "#{writer} #{epoch}"
  end

  defp pair_entry!(key, pair), do: raise(ArgumentError, "invalid #{key}: #{inspect(pair)}")

  defp since_entry!(nil), do: nil

  defp since_entry!(%DateTime{} = since),
    do:
      since
      |> DateTime.shift_zone!("Etc/UTC")
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

  defp epoch?(epoch), do: is_integer(epoch) and epoch > 0
end
