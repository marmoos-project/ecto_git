defmodule GitStore.Consensus.History do
  @moduledoc """
  The token's moves, written in `main`'s history: whoever has a recent
  `main` knows who held the token as of any commit, and in which epoch.

  Every move is a commit on `main`, made by the writer giving the token (or
  taking it) as its last write in the epoch it ends. Its trailers say where
  the token went:

  ```text
  consensus: token to device-b

  GitStore-Token: device-b
  GitStore-Epoch: 8
  ```

    * a **handover** (`handover/4`): an empty commit, `consensus: token to
      <writer>`
    * **token kept** (`keep/4`), the holder cancelling an offer that got
      no answer: `consensus: token kept`, to itself, at the next epoch
    * a **takeover** (`take_over/5`), a writer taking the token of a holder
      out of reach: `consensus: token taken over by <writer>`, with the
      trailer `GitStore-Takeover: <old holder>`
    * **adoption** (`adopt/3`): the first handover of a repository written
      before it had a consensus, to the writer adopting it, epoch 1
    * **creation**: the first commit of a repository created by
      `GitStore.Adapter` with a consensus configured carries
      `creation_trailers/1`, so its creator holds epoch 1 from it, offline

  `holder/2` reads them back, and `entry/1` reads one commit message.

  The commits are made on the current branch, which the caller has checked
  out (`main`), and are not serialised with `GitStore.Adapter`
  transactions: whatever is staged would be committed with them. Commits
  are signed as `GitStore.GitRepo.commit_empty/3` signs them, with its
  `:author` option.

  See the consensus design, `docs/consensus.md` §4.2, §7.4 and §11.
  """
  alias GitStore.Consensus.Record
  alias GitStore.Consensus.Token
  alias GitStore.GitRepo

  @token "GitStore-Token"
  @epoch "GitStore-Epoch"
  @takeover "GitStore-Takeover"

  @typedoc """
  What a commit says of the token: who holds it from that commit on, at
  which epoch, and the holder it was taken over from, for a takeover.
  """
  @type entry :: %{holder: Token.writer(), epoch: pos_integer(), takeover: Token.writer() | nil}

  @type opt :: {:author, {String.t(), String.t()}}

  @doc """
  The holder and epoch as of the commit `rev` (a commit id or a ref,
  `"HEAD"` by default), from the last handover, "token kept", takeover,
  adoption or creation commit up to it, that one included: a `Token` whose
  `fence` is that commit. `{:ok, nil}` for a history without one, as any
  repository written before it had a consensus.
  """
  @spec holder(GitRepo.t(), String.t()) :: {:ok, Token.t() | nil} | {:error, GitRepo.error()}
  def holder(%GitRepo{} = git_repo, rev \\ "HEAD") do
    with {:ok, log} <- GitRepo.log(git_repo, rev) do
      log
      |> Enum.find_value(fn {sha, message} ->
        case entry(message) do
          nil -> nil
          entry -> token(git_repo, sha, entry)
        end
      end)
      |> then(&{:ok, &1})
    end
  end

  defp token(git_repo, sha, %{holder: holder, epoch: epoch}) do
    %Token{repo: Path.basename(git_repo.path), holder: holder, epoch: epoch, fence: sha}
  end

  @doc """
  What the commit message `message` says of the token, `nil` if nothing:
  its `GitStore-Token`, `GitStore-Epoch` and `GitStore-Takeover` trailers.
  A message whose token trailers are missing or malformed says nothing.
  """
  @spec entry(String.t()) :: entry() | nil
  def entry(message) when is_binary(message) do
    trailers = GitRepo.trailers(message)

    with {:ok, holder} <- one(trailers, @token),
         true <- Token.writer?(holder),
         {:ok, epoch} <- one(trailers, @epoch),
         {epoch, ""} when epoch > 0 <- Integer.parse(epoch),
         {:ok, takeover} <- optional(trailers, @takeover) do
      %{holder: holder, epoch: epoch, takeover: takeover}
    else
      _nothing -> nil
    end
  end

  defp one(trailers, key) do
    case for({^key, value} <- trailers, do: value) do
      [value] -> {:ok, value}
      _none_or_many -> :error
    end
  end

  defp optional(trailers, key) do
    case for({^key, value} <- trailers, do: value) do
      [] -> {:ok, nil}
      [value] -> if Token.writer?(value), do: {:ok, value}, else: :error
      _many -> :error
    end
  end

  @doc "The message of a handover of the token to `writer` at `epoch`."
  @spec handover_message(Token.writer(), pos_integer()) :: String.t()
  def handover_message(writer, epoch),
    do: message("consensus: token to #{Token.writer!(writer)}", writer, epoch)

  @doc "The message of `holder` keeping its token at `epoch`, an offer cancelled."
  @spec kept_message(Token.writer(), pos_integer()) :: String.t()
  def kept_message(holder, epoch),
    do: message("consensus: token kept", Token.writer!(holder), epoch)

  @doc "The message of `writer` taking over the token of `old_holder` at `epoch`."
  @spec takeover_message(Token.writer(), pos_integer(), Token.writer()) :: String.t()
  def takeover_message(writer, epoch, old_holder) do
    "consensus: token taken over by #{Token.writer!(writer)}"
    |> message(writer, epoch)
    |> GitRepo.with_trailers([{@takeover, Token.writer!(old_holder)}])
  end

  @doc """
  The trailers of the first commit of a repository created by `creator`:
  it holds the token at epoch 1 from that commit.
  """
  @spec creation_trailers(Token.writer()) :: [GitRepo.trailer()]
  def creation_trailers(creator), do: trailers(Token.writer!(creator), 1)

  defp message(subject, writer, epoch),
    do: GitRepo.with_trailers(subject, trailers(writer, epoch))

  defp trailers(writer, epoch) when is_integer(epoch) and epoch > 0,
    do: [{@token, writer}, {@epoch, Integer.to_string(epoch)}]

  defp trailers(_writer, epoch), do: raise(ArgumentError, "invalid epoch: #{inspect(epoch)}")

  @doc """
  Commits the handover of the token to `writer` at `epoch` on the current
  branch: the fence the receiver starts from. Returns the commit.
  """
  @spec handover(GitRepo.t(), Token.writer(), pos_integer(), [opt()]) ::
          {:ok, GitRepo.sha()} | {:error, GitRepo.error()}
  def handover(%GitRepo{} = git_repo, writer, epoch, opts \\ []),
    do: GitRepo.commit_empty(git_repo, handover_message(writer, epoch), opts)

  @doc """
  Commits `holder` keeping its token at `epoch`, after an offer that got no
  answer, on the current branch. Returns the commit.
  """
  @spec keep(GitRepo.t(), Token.writer(), pos_integer(), [opt()]) ::
          {:ok, GitRepo.sha()} | {:error, GitRepo.error()}
  def keep(%GitRepo{} = git_repo, holder, epoch, opts \\ []),
    do: GitRepo.commit_empty(git_repo, kept_message(holder, epoch), opts)

  @doc """
  Commits `writer` taking over the token of `old_holder` at `epoch`, on the
  current branch. Returns the commit. Whether a takeover is due is not
  checked here.
  """
  @spec take_over(GitRepo.t(), Token.writer(), pos_integer(), Token.writer(), [opt()]) ::
          {:ok, GitRepo.sha()} | {:error, GitRepo.error()}
  def take_over(%GitRepo{} = git_repo, writer, epoch, old_holder, opts \\ []),
    do: GitRepo.commit_empty(git_repo, takeover_message(writer, epoch, old_holder), opts)

  @doc """
  Adopts a repository written before it had a consensus: commits the first
  handover, to `writer` at epoch 1, on the current branch, and records the
  token in its `.git/config` (`GitStore.Consensus.Record`), keeping the
  record's other fields. Returns the token.

  `{:error, :adopted}` when the current branch already has a handover (or
  creation) commit: someone holds its token already.
  """
  @spec adopt(GitRepo.t(), Token.writer(), [opt()]) ::
          {:ok, Token.t()} | {:error, :adopted | GitRepo.error()}
  def adopt(%GitRepo{} = git_repo, writer, opts \\ []) do
    Token.writer!(writer)

    with {:ok, nil} <- holder(git_repo),
         {:ok, record} <- Record.read(git_repo),
         {:ok, fence} <- handover(git_repo, writer, 1, opts) do
      token = token(git_repo, fence, %{holder: writer, epoch: 1})

      with :ok <- Record.write(git_repo, %{record | token: token}), do: {:ok, token}
    else
      {:ok, %Token{}} -> {:error, :adopted}
      error -> error
    end
  end
end
