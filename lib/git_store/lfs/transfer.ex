defmodule GitStore.LFS.Transfer do
  @moduledoc """
  How LFS objects travel: the batch API and its "basic" transfer, as a
  behaviour, so that an app can bring its HTTP client and tests a stub.

  A transfer is a module, or `{module, config}`; `config` (default `[]`)
  goes first to every callback. It is the `:lfs_transfer` option of the
  functions that move objects (`GitStore.GitRepo.push/3`,
  `GitStore.Media.fetch/3`), defaulting to
  `config :git_store, :lfs_transfer`, else `GitStore.LFS.Transfer.Req`
  (needs the optional `:req` dependency).

  `headers` are the operation's `:headers`, as git's (`"Name: value"`): the
  git token authenticates both.
  """

  @typedoc ~S(A batch answer's action: `%{"href" => url, "header" => %{name => value}}`.)
  @type action :: map()

  @type t :: module() | {module(), term()}

  @doc """
  `POST <url>` (the batch endpoint) for `operation` on `objects`: the
  answer's objects, as decoded (`"oid"`, `"size"`, `"actions"` or
  `"error"`).
  """
  @callback batch(
              config :: term(),
              url :: String.t(),
              operation :: :upload | :download,
              objects :: [GitStore.LFS.Pointer.t()],
              headers :: [String.t()]
            ) :: {:ok, [map()]} | {:error, term()}

  @doc "Sends the file `source` as `action` says (`PUT` its `href`)."
  @callback upload(config :: term(), action(), source :: Path.t()) :: :ok | {:error, term()}

  @doc "Gets the object as `action` says (`GET` its `href`), into the file `dest`."
  @callback download(config :: term(), action(), dest :: Path.t()) :: :ok | {:error, term()}

  @doc false
  @spec resolve(t() | nil) :: {module(), term()}
  def resolve(nil), do: resolve(Application.get_env(:git_store, :lfs_transfer, __MODULE__.Req))
  def resolve({module, config}) when is_atom(module), do: {module, config}
  def resolve(module) when is_atom(module), do: {module, []}
end
