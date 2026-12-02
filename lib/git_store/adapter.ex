defmodule GitStore.Adapter do
  @moduledoc """
  Ecto adapter for a git-backed repository.

  Only a schema defined with `GitStore.Schema.Document.document/2` is stored
  here; any other schema, or a bare source, raises.
  Its `GitStore.Codec` makes the path of a document from its primary key, and
  encodes and decodes it.

  Each write outside of a transaction is a commit. `:message`, an option of
  the write or of `Repo.transaction/2`, gives its message.

  ## Author

  A commit is signed with the git config's `user.name` and `user.email`,
  which a device may not have (Android has no `HOME`, so no global config).
  `:author`, `{name, email}`, both non-empty (git needs both), gives them: an option of
  the repo config, the default, or of a write or `Repo.transaction/2`. Before
  a commit, it is written to the repository's local config. A write in a
  transaction commits with the transaction's author. Without one, the git
  config's is used.

  ## Consensus

  With `consensus: [writer: id]` in the repo config, the writer `id`
  (`GitStore.Consensus.Token`) holds the token of each repository it
  creates, at epoch 1, from its first commit: that commit carries
  `GitStore.Consensus.History.creation_trailers/1`, and the token is
  recorded in the repository's `.git/config`
  (`GitStore.Consensus.Record`). A repository that already has a commit,
  cloned or written before, is left as it is. Without `:consensus`,
  nothing changes.

  A document is at the path its codec gives from its source, the struct's
  `__meta__.source`, and its primary key (see `GitStore.Schema`).

  An update changing the primary key moves the document, and the directory
  of each of its collections (`GitStore.Schema.collection_dir/2`), in the
  same commit. A target directory holding files is a conflict on
  `"<source>_<collection>_index"`, and nothing is written. A delete leaves
  those directories.

  Unique constraint errors are named after the schema's own source, not the
  collection directory a document is in: `"<source>_id_index"`.

  ## Repositories

  The repo config's `:path` is the root. The Ecto prefix of a write
  (`Repo.insert(struct, prefix: id)`, or the struct's `__meta__.prefix`)
  selects the git repository `<root>/<prefix>`, created on its first insert;
  without a prefix, the root itself is the repository. A prefix is a single
  path segment that does not start with a dot.

  With `flat: true` in the repo config, the root is a plain directory holding
  the repositories side by side, and a write without a prefix raises.

  A repository may be a linked worktree (`git worktree add`), whose `.git`
  is a file naming its git directory: it is read and written like any
  checkout, its commits going to the branch it has checked out.

  A transaction holds the root's lock, whatever repositories it writes to, and
  commits each of them at its end, **in the order it first wrote to each**
  (a nested transaction's writes count in the outer one's order). Those
  commits are not atomic together: if one fails, the repositories before it
  keep their commit, and it and those after it are restored. So write a copy
  before removing the original: a failure then leaves both, never neither.
  `GitStore.move/4` between repositories does.
  """
  @behaviour Ecto.Adapter
  @behaviour Ecto.Adapter.Schema
  @behaviour Ecto.Adapter.Storage
  @behaviour Ecto.Adapter.Transaction

  alias GitStore.Consensus.History
  alias GitStore.Consensus.Record
  alias GitStore.Consensus.Token
  alias GitStore.GitRepo
  alias GitStore.LFS
  alias GitStore.Schema
  alias GitStore.Schema.Document

  # `path` is the repository written to: `root` until `repository/2` selects
  # one.
  @type author :: {String.t(), String.t()}
  @type adapter_meta :: %{
          path: Path.t(),
          root: Path.t(),
          flat: boolean(),
          author: author() | nil,
          consensus: %{writer: Token.writer()} | nil
        }
  @type storage_opt :: {:path, Path.t()} | {:flat, boolean()}

  # Ecto.Repo calls prepare_transaction/2 from its transaction functions but
  # only defines it for Ecto.Adapter.Queryable adapters.
  @impl Ecto.Adapter
  defmacro __before_compile__(env) do
    unless Module.defines?(env.module, {:prepare_transaction, 2}) do
      quote do
        @doc false
        def prepare_transaction(fun_or_multi, opts), do: {fun_or_multi, opts}
      end
    end
  end

  @impl Ecto.Adapter
  def checked_out?(_meta) do
    false
  end

  @impl Ecto.Adapter
  def checkout(_meta, _config, fun) do
    fun.()
  end

  @iso8601 [
    :utc_datetime,
    :utc_datetime_usec,
    :naive_datetime,
    :naive_datetime_usec,
    :date,
    :time,
    :time_usec
  ]

  # Values are written as YAML front matter: dates and times are written as
  # ISO 8601 but read back as strings, Ymlr cannot encode a Decimal, and a
  # binary that is not UTF-8 does not survive YAML, so it is refused rather
  # than truncated (no loader can decode it: Ecto skips the loaders of a
  # value that already has the field's base type).
  @impl Ecto.Adapter
  def dumpers(:decimal, type), do: [type, &dump_decimal/1]
  def dumpers(:binary, type), do: [type, &dump_binary/1]
  def dumpers(_primitive, type), do: [type]

  @impl Ecto.Adapter
  def loaders(primitive, type) when primitive in @iso8601,
    do: [&load_iso8601(primitive, &1), type]

  def loaders(:decimal, type), do: [&load_decimal/1, type]
  def loaders(_primitive, type), do: [type]

  @impl Ecto.Adapter
  def ensure_all_started(_config, type) do
    Application.ensure_all_started(:egit, type)
  end

  @doc """
  Opens the git repository at `:path`, creating it if needed; with
  `flat: true`, only creates the directory.

  The repo config must give an absolute `:path`. The app fills it in, e.g.
  from its `Repo.init/2`: `{:ok, Keyword.put(config, :path, Egit.path("logbook"))}`.
  """
  @impl Ecto.Adapter
  def init(config) do
    path = path!(config)
    flat = flat!(config)

    spec = %{
      id: {__MODULE__, path},
      start: {GitStore.Adapter.Keeper, :start_link, [path, flat]}
    }

    meta = %{
      path: path,
      root: path,
      flat: flat,
      author: author!(config),
      consensus: consensus!(config)
    }

    {:ok, spec, meta}
  end

  @doc """
  The adapter meta of the repository selected by `prefix`: its `:path` is
  `<root>/<prefix>`, or the root without a prefix.

  Raises `ArgumentError` on a prefix that is not a single path segment, or that
  starts with a dot, and on a `nil` prefix when the root is flat.
  """
  @spec repository(adapter_meta(), String.t() | nil) :: adapter_meta()
  def repository(%{root: root, flat: true}, nil) do
    raise ArgumentError, "#{root} holds repositories: a prefix is required"
  end

  def repository(%{root: root} = meta, nil), do: %{meta | path: root}

  def repository(%{root: root} = meta, prefix) do
    if prefix?(prefix),
      do: %{meta | path: Path.join(root, prefix)},
      else: raise(ArgumentError, "invalid prefix: #{inspect(prefix)}")
  end

  @doc """
  Whether `prefix` names a repository: a single path segment that does not
  start with a dot.
  """
  @spec prefix?(term()) :: boolean()
  def prefix?(prefix) when is_binary(prefix) do
    Path.split(prefix) == [prefix] and not String.contains?(prefix, ["/", <<0>>]) and
      not String.starts_with?(prefix, ".")
  end

  def prefix?(_prefix), do: false

  @impl Ecto.Adapter.Storage
  def storage_up(opts) do
    path = path!(opts)

    cond do
      flat!(opts) -> if File.dir?(path), do: {:error, :already_up}, else: File.mkdir_p(path)
      git_dir?(path) -> {:error, :already_up}
      true -> with {:ok, _pid} <- Egit.init(path), do: :ok
    end
  end

  @impl Ecto.Adapter.Storage
  def storage_down(_opts) do
    :ok
  end

  @impl Ecto.Adapter.Storage
  def storage_status(opts) do
    path = path!(opts)
    up? = if flat!(opts), do: File.dir?(path), else: git_dir?(path)
    if up?, do: :up, else: :down
  end

  @impl Ecto.Adapter.Schema
  def autogenerate(:id) do
    raise ArgumentError, "git has no :id sequence: use a :string or :binary_id primary key"
  end

  def autogenerate(type) when type in [:binary_id, :embed_id], do: Ecto.UUID.generate()

  @doc """
  Inserts each row as `insert/6` would, in one commit. Ecto does not
  autogenerate fields here: a row must hold its primary key. A conflict raises
  and writes nothing.
  """
  @impl Ecto.Adapter.Schema
  def insert_all(meta, schema_meta, _header, rows, on_conflict, returning, [], opts)
      when is_list(rows) do
    meta = repository(meta, schema_meta.prefix)

    {:ok, inserted} =
      transaction(meta, [], fn ->
        Enum.flat_map(rows, fn fields ->
          case put_new(meta, schema_meta, fields, on_conflict, opts) do
            {:ok, fields} -> [fields]
            :nothing -> []
            {:invalid, constraints} -> raise ArgumentError, "conflict: #{inspect(constraints)}"
          end
        end)
      end)

    {length(inserted),
     if(returning != [], do: Enum.map(inserted, &Keyword.values(returned(&1, returning))))}
  end

  def insert_all(
        _meta,
        _schema_meta,
        _header,
        _rows,
        _on_conflict,
        _returning,
        _placeholders,
        _opts
      ) do
    raise ArgumentError, "#{inspect(__MODULE__)} only inserts rows, without placeholders"
  end

  @impl Ecto.Adapter.Schema
  def insert(meta, schema_meta, fields, on_conflict, returning, opts) do
    meta = repository(meta, schema_meta.prefix)

    in_commit(meta, opts, fn ->
      case put_new(meta, schema_meta, fields, on_conflict, opts) do
        {:ok, fields} -> {:ok, returned(fields, returning)}
        :nothing -> {:ok, []}
        {:invalid, _} = invalid -> invalid
      end
    end)
  end

  @impl Ecto.Adapter.Schema
  def update(meta, schema_meta, fields, filters, returning, opts) do
    meta = repository(meta, schema_meta.prefix)

    in_commit(meta, opts, fn ->
      codec = codec!(schema_meta)
      rel = relative_path(meta, schema_meta, filters)

      with {:ok, document, body} <- read_document(meta, codec, rel),
           :ok <- check_filters(schema_meta, codec, document, filters),
           {:ok, new_rel} <- new_path(meta, schema_meta, fields, filters, rel),
           {:ok, moves} <- collection_moves(meta, schema_meta, fields, filters) do
        message = opts[:message] || "update #{new_rel}"
        Enum.each(moves, fn {from, to} -> move_dir!(meta, from, to, message) end)
        touch(meta, rel, message)
        touch(meta, new_rel, message)
        {new_body, changes} = pop_body(schema_meta, stored(fields), body)
        write!(meta, new_rel, encode!(codec, new_rel, Map.merge(document, changes), new_body))
        if new_rel != rel, do: remove!(meta, rel)

        {:ok, returned(Keyword.merge(filters, fields), returning)}
      end
    end)
  end

  @impl Ecto.Adapter.Schema
  def delete(meta, schema_meta, filters, returning, opts) do
    meta = repository(meta, schema_meta.prefix)

    in_commit(meta, opts, fn ->
      codec = codec!(schema_meta)
      rel = relative_path(meta, schema_meta, filters)

      with {:ok, document, _body} <- read_document(meta, codec, rel),
           :ok <- check_filters(schema_meta, codec, document, filters) do
        touch(meta, rel, opts[:message] || "delete #{rel}")
        remove!(meta, rel)

        {:ok, returned(filters, returning)}
      end
    end)
  end

  @doc """
  Copies the local file `source` to `rel`, in the repository of `meta` (see
  `repository/2`), in a transaction, replacing what is there. The content is
  not read in memory.

  A rollback restores `rel`, as for a document. Used by
  `GitStore.Media.put/6`.
  """
  @spec put_file!(adapter_meta(), Path.t(), Path.t(), String.t()) :: :ok
  def put_file!(meta, rel, source, message) do
    in_commit(meta, fn ->
      ensure_repository!(meta)
      touch(meta, rel, message)
      copy!(meta, rel, source)
    end)
  end

  @doc """
  Removes the file `rel` from the repository of `meta`, in a transaction, and
  the directories it leaves empty. Used by `GitStore.Media.delete/5`.
  """
  @spec remove_file!(adapter_meta(), Path.t(), String.t()) :: :ok
  def remove_file!(meta, rel, message) do
    in_commit(meta, fn ->
      touch(meta, rel, message)
      remove!(meta, rel)
      :ok
    end)
  end

  @doc """
  Moves the document `from` (a path relative to the repository of
  `from_meta`, with its extension) and its directory, the document's
  collections, to `to` in the repository of `to_meta` (see `repository/2`),
  in a transaction. Used by `GitStore.move/4`, which documents it.

  Returns `:ok`, `{:error, :enoent}` when there is no document at `from`,
  `{:error, :exists}` when the target holds a document or files and
  `replace: false`, or `{:error, {:not_cached, paths}}` (between two
  repositories) when LFS objects are not in the source's cache. Nothing is
  written on an error.

  Options: `:replace` (default `false`), `:message`.
  """
  @spec move(adapter_meta(), Path.t(), adapter_meta(), Path.t(), keyword()) ::
          :ok | {:error, :enoent | :exists | {:not_cached, [Path.t()]}}
  def move(from_meta, from, to_meta, to, opts \\ []) do
    opts = Keyword.validate!(opts, [:message, :author, replace: false])
    same? = from_meta.path == to_meta.path
    message = opts[:message] || move_message(from_meta, from, to_meta, to, same?)

    in_commit(from_meta, opts, fn ->
      moves = moves(from_meta, from, to)

      with :ok <- movable(from_meta, from, to, same?),
           :ok <- vacant(to_meta, to, opts[:replace]),
           {:ok, objects} <- objects(from_meta, moves, same?) do
        clear!(to_meta, to, message)
        unless same?, do: ensure_repository!(to_meta)
        Enum.each(moves, &move_file!(from_meta, to_meta, &1, objects, message))
        remove_empty_dirs(absolute(from_meta, Path.rootname(from)))
        prune_directories(from_meta, Path.rootname(from))
        :ok
      end
    end)
  end

  defp move_message(_from_meta, from, _to_meta, to, true), do: "move #{from} to #{to}"

  defp move_message(_from_meta, from, to_meta, to, false),
    do: "move #{from} to #{Path.basename(to_meta.path)}/#{to}"

  # The document's file, then the files under its directory: {old, new}.
  defp moves(meta, from, to) do
    {from_dir, to_dir} = {Path.rootname(from), Path.rootname(to)}

    [
      {from, to}
      | for(
          old <- files(meta, from_dir),
          do: {old, to_dir <> String.replace_prefix(old, from_dir, "")}
        )
    ]
  end

  defp movable(meta, from, to, same?) do
    cond do
      not File.regular?(absolute(meta, from)) -> {:error, :enoent}
      same? and from == to -> {:error, :exists}
      true -> :ok
    end
  end

  defp vacant(_meta, _to, true), do: :ok

  defp vacant(meta, to, false) do
    if File.exists?(absolute(meta, to)) or files(meta, Path.rootname(to)) != [],
      do: {:error, :exists},
      else: :ok
  end

  # Between two repositories, the LFS objects the moved pointers refer to,
  # by path: all in the source's cache, or the paths whose are not.
  defp objects(_meta, _moves, true), do: {:ok, %{}}

  defp objects(meta, moves, false) do
    pointers =
      for {old, _new} <- moves,
          {:ok, %{oid: oid}} <- [pointer(meta, old)],
          into: %{},
          do: {old, oid}

    case for({old, oid} <- pointers, not File.regular?(LFS.cache_path(meta.path, oid)), do: old) do
      [] -> {:ok, pointers}
      missing -> {:error, {:not_cached, Enum.sort(missing)}}
    end
  end

  defp pointer(meta, rel) do
    path = absolute(meta, rel)

    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         true <- LFS.Pointer.candidate?(size),
         {:ok, data} <- File.read(path) do
      LFS.Pointer.parse(data)
    else
      _ -> :error
    end
  end

  # What the target holds, removed first: only with `replace: true`.
  defp clear!(meta, to, message) do
    for rel <- [to | files(meta, Path.rootname(to))], File.exists?(absolute(meta, rel)) do
      touch(meta, rel, message)
      remove!(meta, rel)
    end
  end

  defp move_file!(meta, meta, {old, new}, _objects, message),
    do: rename!(meta, old, new, message)

  defp move_file!(from_meta, to_meta, {old, new}, objects, message),
    do: transfer!(from_meta, old, to_meta, new, objects[old], message)

  # Within a repository: a rename, for git a delete and an add of the same
  # content, which it shows as a rename.
  defp rename!(meta, old, new, message) do
    touch(meta, old, message)
    touch(meta, new, message)
    File.mkdir_p!(Path.dirname(absolute(meta, new)))
    File.rename!(absolute(meta, old), absolute(meta, new))
    git!(meta, :add, [new])
    unstage(meta, old)
    prune_directories(meta, old)
  end

  # Between repositories: a pointer's object goes to the target's cache,
  # pending upload, then the file is copied and removed from the source.
  defp transfer!(from_meta, old, to_meta, new, oid, message) do
    if oid, do: {:ok, _object} = LFS.store(to_meta.path, LFS.cache_path(from_meta.path, oid))

    touch(to_meta, new, message)
    copy!(to_meta, new, absolute(from_meta, old))
    touch(from_meta, old, message)
    remove!(from_meta, old)
  end

  @impl Ecto.Adapter.Transaction
  def in_transaction?(meta) do
    Process.get(key(meta)) != nil
  end

  @doc """
  Runs `fun` and commits what it wrote, in each repository it wrote to,
  holding the root's lock: another process' transaction waits for this one, so
  that it does not commit what this one has staged.

  Nested transactions run inside the outermost one: only that one commits. A
  rollback, nested or not, or a raise, restores the files written by the
  transaction to `HEAD`, deleting those that are not in it. After a nested
  rollback, the outermost transaction returns `{:error, :rollback}`.
  """
  @impl Ecto.Adapter.Transaction
  def transaction(meta, opts, fun) do
    case Process.get(key(meta)) do
      nil -> with_lock(meta, fn -> outer(meta, opts, fun) end)
      state -> nested(meta, state, fun)
    end
  end

  @impl Ecto.Adapter.Transaction
  def rollback(meta, value) do
    case Process.get(key(meta)) do
      nil -> raise "cannot call rollback outside of transaction"
      %{ref: ref} -> throw({__MODULE__, :rollback, ref, value})
    end
  end

  ###
  ### Priv
  ###
  # The transaction is the root's, whatever repository it writes to.
  defp key(meta), do: {__MODULE__, meta.root}

  defp with_lock(meta, fun), do: :global.trans({key(meta), self()}, fun, [node()], :infinity)

  defp outer(meta, opts, fun) do
    ref = make_ref()
    # repos: by path, the files written and the messages, in reverse order;
    # order: the paths, in the order they were first written to, reversed.
    Process.put(key(meta), %{ref: ref, repos: %{}, order: [], rollback?: false})

    try do
      value = fun.()

      case Process.get(key(meta)) do
        %{rollback?: true} ->
          restore_all!(meta)
          {:error, :rollback}

        _state ->
          commit_all!(meta, opts)
          {:ok, value}
      end
    catch
      :throw, {__MODULE__, :rollback, ^ref, value} ->
        restore_all!(meta)
        {:error, value}

      kind, reason ->
        restore_all!(meta)
        :erlang.raise(kind, reason, __STACKTRACE__)
    after
      Process.delete(key(meta))
    end
  end

  defp nested(meta, %{ref: ref}, fun) do
    {:ok, fun.()}
  catch
    :throw, {__MODULE__, :rollback, ^ref, value} ->
      Process.put(key(meta), %{Process.get(key(meta)) | rollback?: true})
      {:error, value}
  end

  # Ecto only wraps a write in a transaction if it has embeds or assocs to
  # write: this is the commit of the others.
  defp in_commit(meta, opts \\ [], fun) do
    {:ok, result} = transaction(meta, Keyword.take(opts, [:author]), fun)
    result
  end

  defp touch(meta, rel, message) do
    state = Process.get(key(meta))
    first? = not Map.has_key?(state.repos, meta.path)
    repo = Map.get(state.repos, meta.path, %{touched: MapSet.new(), messages: []})

    repo = %{
      repo
      | touched: MapSet.put(repo.touched, rel),
        messages: [message | repo.messages]
    }

    order = if first?, do: [meta.path | state.order], else: state.order
    Process.put(key(meta), %{state | repos: Map.put(state.repos, meta.path, repo), order: order})
  end

  # Each repository's commit or restore takes it out of the transaction: a
  # failure in a later one restores only those left. Both go in the order
  # the repositories were first written to.
  defp commit_all!(meta, opts) do
    for {path, repo} <- in_order(meta) do
      commit!(%{meta | path: path}, repo, opts)
      forget(meta, path)
    end
  end

  defp restore_all!(meta) do
    for {path, %{touched: touched}} <- in_order(meta) do
      restore!(%{meta | path: path}, touched)
      forget(meta, path)
    end
  end

  defp in_order(meta) do
    %{repos: repos, order: order} = Process.get(key(meta))
    for path <- Enum.reverse(order), repo = repos[path], repo != nil, do: {path, repo}
  end

  defp forget(meta, path) do
    state = Process.get(key(meta))
    Process.put(key(meta), %{state | repos: Map.delete(state.repos, path)})
  end

  defp put_new(meta, schema_meta, fields, on_conflict, opts) do
    codec = codec!(schema_meta)
    rel = relative_path(meta, schema_meta, fields)
    action = conflict_action(on_conflict)

    case File.exists?(absolute(meta, rel)) and action do
      :raise ->
        {:invalid, unique(schema_meta)}

      :nothing ->
        :nothing

      _ ->
        ensure_repository!(meta)
        touch(meta, rel, opts[:message] || "insert #{rel}")
        {body, document} = pop_body(schema_meta, stored(fields), nil)

        document =
          Map.put(
            document,
            "api_version",
            Document.api_version(schema_meta.schema)
          )

        write!(meta, rel, encode!(codec, rel, document, body))

        {:ok, fields}
    end
  end

  defp conflict_action({:raise, _, _}), do: :raise
  defp conflict_action({:nothing, _, _}), do: :nothing
  defp conflict_action({fields, _, _}) when is_list(fields), do: :replace

  defp conflict_action(on_conflict) do
    raise ArgumentError,
          "#{inspect(__MODULE__)} does not support on_conflict: #{inspect(on_conflict)}"
  end

  # The name `unique_constraint(:id)` looks for, the same in any collection.
  defp unique(%{schema: schema}), do: [unique: "#{schema.__schema__(:source)}_id_index"]

  # Only GitStore documents are stored: not an Ecto schema, nor a bare source.
  defp codec!(%{schema: schema}), do: schema |> Schema.document!() |> Schema.codec()

  # An id may hold directories. Safe: see GitStore.Schema, Path safety.
  defp relative_path(meta, schema_meta, fields) do
    meta
    |> codec!(schema_meta).path(schema_meta, fields)
    |> Path.relative_to(meta.path)
  end

  defp new_path(meta, schema_meta, fields, filters, rel) do
    new_rel = relative_path(meta, schema_meta, Keyword.merge(filters, fields))

    if new_rel != rel and File.exists?(absolute(meta, new_rel)),
      do: {:invalid, unique(schema_meta)},
      else: {:ok, new_rel}
  end

  # The directories of the collections follow the primary key: those to move,
  # old and new, all checked before anything is written. A missing old
  # directory has nothing to move; a target holding files is a conflict.
  defp collection_moves(meta, %{schema: schema, source: source}, fields, filters) do
    old = document(schema, source, filters)
    new = document(schema, source, Keyword.merge(filters, fields))

    moves =
      for {name, _related} <- Schema.collections(schema),
          old != new,
          from = Schema.collection_dir(old, name),
          to = Schema.collection_dir(new, name),
          from != to and File.dir?(absolute(meta, from)),
          do: {name, from, to}

    case Enum.find(moves, fn {_name, _from, to} -> files(meta, to) != [] end) do
      nil -> {:ok, Enum.map(moves, fn {_name, from, to} -> {from, to} end)}
      {name, _from, _to} -> {:invalid, [unique: "#{schema.__schema__(:source)}_#{name}_index"]}
    end
  end

  # A struct with the primary key in `fields`, at `source`.
  defp document(schema, source, fields) do
    pk = for field <- schema.__schema__(:primary_key), do: {field, Keyword.get(fields, field)}
    schema |> struct(pk) |> Ecto.put_meta(source: source)
  end

  # The files under `dir`, relative to the repository, directories left out.
  defp files(meta, dir) do
    case File.ls(absolute(meta, dir)) do
      {:ok, names} ->
        Enum.flat_map(names, fn name ->
          rel = Path.join(dir, name)

          case File.lstat(absolute(meta, rel)) do
            {:ok, %File.Stat{type: :directory}} -> files(meta, rel)
            {:ok, _file} -> [rel]
            {:error, _} -> []
          end
        end)

      {:error, _} ->
        []
    end
  end

  # Each file is a delete and an add for git; both are restored by a rollback.
  defp move_dir!(meta, from, to, message) do
    for old <- files(meta, from) do
      new = Path.join(to, Path.relative_to(old, from))
      touch(meta, old, message)
      touch(meta, new, message)

      File.mkdir_p!(Path.dirname(absolute(meta, new)))
      File.rename!(absolute(meta, old), absolute(meta, new))
      git!(meta, :add, [new])
      unstage(meta, old)
      prune_directories(meta, old)
    end

    remove_empty_dirs(absolute(meta, from))
    prune_directories(meta, from)
    :ok
  end

  # Only empty directories: a file left there stays, with its directories.
  defp remove_empty_dirs(path) do
    with {:ok, names} <- File.ls(path) do
      for name <- names,
          File.dir?(Path.join(path, name)) and not symlink?(Path.join(path, name)),
          do: remove_empty_dirs(Path.join(path, name))

      File.rmdir(path)
    end
  end

  defp symlink?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  defp absolute(meta, rel), do: Path.join(meta.path, rel)

  # A singleton's primary key is its location, not part of it.
  defp stored(fields) do
    fields
    |> Keyword.delete(Document.__singleton_key__())
    |> Map.new(fn {field, value} -> {to_string(field), value} end)
  end

  defp pop_body(schema_meta, document, default) do
    Map.pop(document, to_string(Schema.body_field(schema_meta.schema)), default)
  end

  defp returned(fields, returning), do: Enum.map(returning, &{&1, fields[&1]})

  defp read_document(meta, codec, rel) do
    case File.read(absolute(meta, rel)) do
      {:ok, string} ->
        with {:error, reason} <- codec.decode(string) do
          raise ArgumentError, "cannot decode #{rel}: #{inspect(reason)}"
        end

      {:error, :enoent} ->
        {:error, :stale}

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read file", path: absolute(meta, rel)
    end
  end

  defp encode!(codec, rel, document, body) do
    case codec.encode(document, body) do
      {:ok, content} -> content
      {:error, reason} -> raise ArgumentError, "cannot encode #{rel}: #{inspect(reason)}"
    end
  end

  # Filter values are dumped, stored ones were read back through the codec.
  # The primary key already found the file.
  defp check_filters(%{schema: schema}, codec, document, filters) do
    expected = stored(Keyword.drop(filters, [:id | schema.__schema__(:primary_key)]))

    with {:ok, content} <- codec.encode(expected, nil),
         {:ok, expected, _} <- codec.decode(content),
         true <- Map.take(document, Map.keys(expected)) == expected do
      :ok
    else
      _ -> {:error, :stale}
    end
  end

  # The file only appears complete, under its name.
  defp write!(meta, rel, content) do
    place!(meta, rel, &File.write!(&1, content))
  end

  defp copy!(meta, rel, source) do
    place!(meta, rel, &File.cp!(source, &1))
  end

  defp place!(meta, rel, fill) do
    path = absolute(meta, rel)
    temporary = Path.join(git_dir(meta.path), "git_store-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.dirname(path))
    fill.(temporary)
    File.rename!(temporary, path)
    git!(meta, :add, [rel])
  end

  defp remove!(meta, rel) do
    File.rm!(absolute(meta, rel))
    unstage(meta, rel)
    prune_directories(meta, rel)
  end

  # A file may not be in the index, if it was not written by the adapter.
  defp unstage(meta, rel) do
    with {:ok, repo} <- Egit.open(meta.path), do: Egit.run(repo, :remove, [rel])
  end

  # git does not track directories.
  defp prune_directories(meta, rel) do
    directory = Path.dirname(rel)

    if directory != "." and File.rmdir(absolute(meta, directory)) == :ok,
      do: prune_directories(meta, directory)
  end

  defp restore!(meta, touched) do
    {:ok, repo} = Egit.open(meta.path)

    for rel <- touched do
      case Egit.run(repo, :cat_file, ["HEAD:#{rel}"]) do
        {:ok, %{data: data}} ->
          write!(meta, rel, data)

        _ ->
          File.rm(absolute(meta, rel))
          unstage(meta, rel)
          prune_directories(meta, rel)
      end
    end
  end

  defp path!(opts) do
    path = Keyword.fetch!(opts, :path)

    if Path.type(path) != :absolute,
      do:
        raise(
          ArgumentError,
          "#{inspect(__MODULE__)} needs an absolute :path, got: #{inspect(path)}"
        )

    path
  end

  defp flat!(opts) do
    case Keyword.get(opts, :flat, false) do
      flat when is_boolean(flat) -> flat
      other -> raise ArgumentError, ":flat must be a boolean, got: #{inspect(other)}"
    end
  end

  defp consensus!(config) do
    case Keyword.get(config, :consensus) do
      nil ->
        nil

      opts when is_list(opts) ->
        writer = Keyword.validate!(opts, [:writer])[:writer]

        unless Token.writer?(writer),
          do: raise(ArgumentError, ":consensus needs a :writer id, got: #{inspect(writer)}")

        %{writer: writer}

      other ->
        raise ArgumentError, ":consensus must be a keyword list, got: #{inspect(other)}"
    end
  end

  defp author!(opts) do
    case Keyword.get(opts, :author) do
      nil ->
        nil

      {name, email} = author
      when is_binary(name) and name != "" and is_binary(email) and email != "" ->
        author

      other ->
        raise ArgumentError,
              ":author must be {name, email}, both non-empty strings, got: #{inspect(other)}"
    end
  end

  defp git_dir?(path), do: git_dir(path) != nil

  # The git directory of the checkout at `path`: its `.git`, or, for a
  # linked worktree (`git worktree add`), the directory its `.git` file
  # names (`gitdir: <path>`). `nil` when `path` is not a checkout.
  defp git_dir(path) do
    dot_git = Path.join(path, ".git")

    cond do
      File.dir?(dot_git) -> dot_git
      File.regular?(dot_git) -> linked_git_dir(dot_git, path)
      true -> nil
    end
  end

  defp linked_git_dir(dot_git, path) do
    case File.read(dot_git) do
      {:ok, "gitdir: " <> dir} -> Path.expand(String.trim(dir), path)
      _other -> nil
    end
  end

  # A repository selected by a prefix is created by its first insert.
  defp ensure_repository!(%{path: path}) do
    unless git_dir?(path) do
      case Egit.init(path) do
        {:ok, _repo} -> :ok
        {:error, reason} -> raise "cannot create git repository #{path}: #{inspect(reason)}"
      end
    end
  end

  defp dump_decimal(%Decimal{} = decimal), do: {:ok, Decimal.to_string(decimal, :normal)}
  defp dump_decimal(value), do: {:ok, value}

  defp dump_binary(value) when is_binary(value) do
    if String.valid?(value), do: {:ok, value}, else: :error
  end

  defp dump_binary(value), do: {:ok, value}

  defp load_iso8601(primitive, value) when is_binary(value) do
    case parse_iso8601(primitive, value) do
      {:ok, value} -> {:ok, value}
      {:ok, value, _offset} -> {:ok, value}
      {:error, _} -> :error
    end
  end

  defp load_iso8601(_primitive, value), do: {:ok, value}

  defp parse_iso8601(utc, value) when utc in [:utc_datetime, :utc_datetime_usec],
    do: DateTime.from_iso8601(value)

  defp parse_iso8601(naive, value) when naive in [:naive_datetime, :naive_datetime_usec],
    do: NaiveDateTime.from_iso8601(value)

  defp parse_iso8601(:date, value), do: Date.from_iso8601(value)
  defp parse_iso8601(_time, value), do: Time.from_iso8601(value)

  defp load_decimal(value) when is_binary(value) do
    case Decimal.parse(value) do
      {decimal, ""} -> {:ok, decimal}
      _ -> :error
    end
  end

  defp load_decimal(value), do: {:ok, value}

  defp commit!(meta, %{touched: touched, messages: messages}, opts) do
    if MapSet.size(touched) > 0 do
      message = opts[:message] || messages |> Enum.reverse() |> Enum.uniq() |> Enum.join("\n")
      sign!(meta, author!(opts) || meta.author)

      case creator(meta) do
        nil -> git!(meta, :commit, [message])
        writer -> create!(meta, writer, message)
      end
    end
  end

  # The writer creating the repository, with a consensus: the first commit is
  # its own.
  defp creator(%{consensus: %{writer: writer}} = meta) do
    {:ok, repo} = Egit.open(meta.path)

    case Egit.run(repo, :rev_parse, ["HEAD"]) do
      {:ok, {:ok, _sha}} -> nil
      _unborn -> writer
    end
  end

  defp creator(_meta), do: nil

  # The first commit carries the creation trailers, and the creator records
  # the token: it holds epoch 1 from that commit.
  defp create!(meta, writer, message) do
    message = GitRepo.with_trailers(message, History.creation_trailers(writer))

    with {:ok, sha} when is_binary(sha) <- git!(meta, :commit, [message]) do
      git_repo = %GitRepo{path: meta.path}
      token = %Token{repo: Path.basename(meta.path), holder: writer, epoch: 1, fence: sha}

      with {:ok, record} <- Record.read(git_repo),
           :ok <- Record.write(git_repo, %{record | token: token}) do
        {:ok, sha}
      else
        {:error, reason} ->
          raise "cannot record the token of #{meta.path}: #{inspect(reason)}"
      end
    end
  end

  # egit commits with the config's signature only: the author goes there.
  defp sign!(_meta, nil), do: :ok

  defp sign!(meta, {name, email}) do
    git!(meta, :config_set, ["user.name", name])
    git!(meta, :config_set, ["user.email", email])
  end

  defp git!(meta, fun, args) do
    with {:ok, repo} <- Egit.open(meta.path),
         {:ok, result} when not is_tuple(result) or elem(result, 0) != :error <-
           Egit.run(repo, fun, args) do
      result
    else
      {:ok, {:error, reason}} -> raise "git #{fun} failed in #{meta.path}: #{inspect(reason)}"
      {:error, reason} -> raise "git #{fun} failed in #{meta.path}: #{inspect(reason)}"
    end
  end
end
