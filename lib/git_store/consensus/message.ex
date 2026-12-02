defmodule GitStore.Consensus.Message do
  @moduledoc """
  What writers send each other about a repository (`repo`, its prefix),
  through a `GitStore.Consensus.Transport`: the claim and the handover
  (`docs/consensus.md` §6.1, §6.2), and write announcements (§8).

  | Message | Sent by | Meaning |
  |---|---|---|
  | `Claim` | a claimant | give me the token; `have` is its `main` commit |
  | `NotHolder` | a writer without the token | the holder my `main` names, if any |
  | `Refused` | the holder | no |
  | `Offer` | the holder | the token at `epoch`, from the commit `fence`, with a `pack` when the commits do not go through a git server |
  | `Accept` | the claimant | I have the fence: give me `epoch` |
  | `Grant` | the holder | you hold `epoch` |
  | `GrantQuery` | the claimant | did you grant `epoch`? (a lost `Grant`) |
  | `Granted` | the claimant | I hold `epoch`: forget it |
  | `Cancelled` | the holder | the offer of `epoch` was cancelled |
  | `Written` | any writer, or a git server | `ref` moved to `sha`, written by `writer`; for a `:pack` transport, with the `pack` of its commits since `base` |

  A message never names its sender: the transport hands it with the
  sender's id as it authenticated it (`GitStore.Consensus.deliver/3`).

  ## Encoding

  `encode/1` gives a map a transport can carry as JSON (string keys, a
  `"type"`, a version `"v"`), and an `Offer`'s or a `Written`'s pack, a
  binary, to carry beside it (as a file, a binary frame...); `decode/2` reads them back,
  checking every field.

      {map, pack} = Message.encode(message)
      {:ok, ^message} = map |> JSON.encode!() |> JSON.decode!() |> Message.decode(pack)
  """
  alias GitStore.Adapter
  alias GitStore.Consensus.Token

  defmodule Claim do
    @moduledoc "A claim of the token of `repo`: see `GitStore.Consensus.Message`."
    @enforce_keys [:repo]
    defstruct [:repo, :have]
    @type t :: %__MODULE__{repo: String.t(), have: GitStore.GitRepo.sha() | nil}
  end

  defmodule NotHolder do
    @moduledoc "The answer of a writer without the token: see `GitStore.Consensus.Message`."
    @enforce_keys [:repo]
    defstruct [:repo, :holder, :epoch]

    @type t :: %__MODULE__{
            repo: String.t(),
            holder: Token.writer() | nil,
            epoch: pos_integer() | nil
          }
  end

  defmodule Refused do
    @moduledoc "A claim refused by the holder: see `GitStore.Consensus.Message`."
    @enforce_keys [:repo]
    defstruct [:repo]
    @type t :: %__MODULE__{repo: String.t()}
  end

  defmodule Offer do
    @moduledoc """
    The token offered at `epoch` from the commit `fence`, with the `pack` of
    the commits up to it, or `nil` when they go through a git server: see
    `GitStore.Consensus.Message`.
    """
    @enforce_keys [:repo, :epoch, :fence]
    defstruct [:repo, :epoch, :fence, :pack]

    @type t :: %__MODULE__{
            repo: String.t(),
            epoch: pos_integer(),
            fence: GitStore.GitRepo.sha(),
            pack: binary() | nil
          }
  end

  for {name, doc} <- [
        {:Accept, "An offer accepted"},
        {:Grant, "The token granted"},
        {:GrantQuery, "Asks again for a grant that did not arrive"},
        {:Granted, "A grant confirmed"},
        {:Cancelled, "An offer cancelled"}
      ] do
    defmodule Module.concat(__MODULE__, name) do
      @moduledoc "#{doc}, at `epoch`: see `GitStore.Consensus.Message`."
      @enforce_keys [:repo, :epoch]
      defstruct [:repo, :epoch]
      @type t :: %__MODULE__{repo: String.t(), epoch: pos_integer()}
    end
  end

  alias __MODULE__.{Accept, Cancelled, Grant, Granted, GrantQuery}

  defmodule Written do
    @moduledoc """
    `ref` of `repo` moved to `sha`, by `writer`: see
    `GitStore.Consensus.Message`. With a `pack`, the objects from `base` (a
    commit the receiver is expected to have) up to `sha`.
    """
    @enforce_keys [:repo, :ref, :sha, :writer]
    defstruct [:repo, :ref, :sha, :writer, :base, :pack]

    @type t :: %__MODULE__{
            repo: String.t(),
            ref: String.t(),
            sha: GitStore.GitRepo.sha(),
            writer: Token.writer(),
            base: GitStore.GitRepo.sha() | nil,
            pack: binary() | nil
          }
  end

  @type t ::
          Claim.t()
          | NotHolder.t()
          | Refused.t()
          | Offer.t()
          | Accept.t()
          | Grant.t()
          | GrantQuery.t()
          | Granted.t()
          | Cancelled.t()
          | Written.t()

  @version 1

  # type, struct, fields and how each is checked.
  @specs [
    {"claim", Claim, repo: :repo, have: {:nullable, :sha}},
    {"not_holder", NotHolder,
     repo: :repo, holder: {:nullable, :writer}, epoch: {:nullable, :epoch}},
    {"refused", Refused, repo: :repo},
    {"offer", Offer, repo: :repo, epoch: :epoch, fence: :sha},
    {"accept", Accept, repo: :repo, epoch: :epoch},
    {"grant", Grant, repo: :repo, epoch: :epoch},
    {"grant?", GrantQuery, repo: :repo, epoch: :epoch},
    {"granted", Granted, repo: :repo, epoch: :epoch},
    {"cancelled", Cancelled, repo: :repo, epoch: :epoch},
    {"written", Written,
     repo: :repo, ref: :ref, sha: :sha, writer: :writer, base: {:nullable, :sha}}
  ]

  @doc "The repository a message is about."
  @spec repo(t()) :: String.t()
  def repo(%{repo: repo}), do: repo

  @doc """
  `message` as a map a transport can carry as JSON, and the pack to carry
  beside it: an `Offer`'s, `nil` for anything else.
  """
  @spec encode(t()) :: {%{String.t() => term()}, binary() | nil}
  for {type, module, fields} <- @specs do
    def encode(%unquote(module){} = message) do
      map =
        for {field, _check} <- unquote(fields),
            into: %{"type" => unquote(type), "v" => @version},
            do: {Atom.to_string(field), Map.fetch!(message, field)}

      {map, pack_of(message)}
    end
  end

  defp pack_of(%Offer{pack: pack}), do: pack
  defp pack_of(%Written{pack: pack}), do: pack
  defp pack_of(_message), do: nil

  @doc """
  The message `map` encodes (`encode/1`), with `pack` for an `Offer`.
  `{:error, {:invalid, field}}` when a field is missing or malformed,
  `{:error, :unknown}` for a type or version this one does not know.
  """
  @spec decode(map(), binary() | nil) :: {:ok, t()} | {:error, :unknown | {:invalid, String.t()}}
  def decode(map, pack \\ nil)

  for {type, module, fields} <- @specs do
    def decode(%{"type" => unquote(type), "v" => @version} = map, pack) do
      with {:ok, values} <- fields(map, unquote(fields)),
           {:ok, values} <- pack(unquote(module), values, pack) do
        {:ok, struct!(unquote(module), values)}
      end
    end
  end

  def decode(map, _pack) when is_map(map), do: {:error, :unknown}

  defp fields(map, fields) do
    Enum.reduce_while(fields, {:ok, []}, fn {field, check}, {:ok, acc} ->
      value = Map.get(map, Atom.to_string(field))

      if valid?(check, value),
        do: {:cont, {:ok, [{field, value} | acc]}},
        else: {:halt, {:error, {:invalid, Atom.to_string(field)}}}
    end)
  end

  defp pack(module, values, pack)
       when module in [Offer, Written] and (is_binary(pack) or is_nil(pack)),
       do: {:ok, [{:pack, pack} | values]}

  defp pack(module, _values, _pack) when module in [Offer, Written],
    do: {:error, {:invalid, "pack"}}

  defp pack(_module, values, nil), do: {:ok, values}
  defp pack(_module, _values, _pack), do: {:error, {:invalid, "pack"}}

  defp valid?({:nullable, _check}, nil), do: true
  defp valid?({:nullable, check}, value), do: valid?(check, value)
  defp valid?(:repo, value), do: Adapter.prefix?(value)
  defp valid?(:writer, value), do: Token.writer?(value)
  defp valid?(:epoch, value), do: is_integer(value) and value > 0
  defp valid?(:sha, value), do: is_binary(value) and String.match?(value, ~r/^[0-9a-f]{40}$/)

  defp valid?(:ref, value),
    do:
      is_binary(value) and String.valid?(value) and String.match?(value, ~r"^refs/[^\s\p{Cc}]+$"u)
end
