defmodule GitStore.Consensus.Integration do
  @moduledoc false
  # Applying a writer branch's commits to main, by the holder (see
  # GitStore.Consensus, "Integration", and docs/consensus.md §7.2). Runs on
  # the checkout of main, under the Ecto repo's transaction lock (the
  # RepoServer's).
  #
  # A commit that applies is cherry-picked. One that collides only by
  # inserting documents main already has at that key, all :free and
  # rekey: true, is applied file by file with those documents given a new
  # key, their collections moved with them: the rename is written in the
  # commit's trailers (GitStore-Rekeyed: <old> <new>), so that the writer's
  # later commits touching that document follow it, in this run or a later
  # one. Anything else stops the integration at that commit.

  alias GitStore.Consensus.Sensibility
  alias GitStore.GitRepo
  alias GitStore.Schema

  @integrated "GitStore-Integrated"
  @origin "GitStore-Origin"
  @rekeyed "GitStore-Rekeyed"

  @type ctx :: %{
          git_repo: GitRepo.t(),
          layout: module() | nil,
          main: String.t(),
          epoch: pos_integer(),
          writer: String.t()
        }

  @doc false
  # Integrates the commits of `tip` (a ref of the writer branch of
  # ctx.writer) that main has neither nor integrated, oldest first.
  @spec run(ctx(), String.t()) ::
          {:ok, [{GitRepo.sha(), GitRepo.sha()}]}
          | {:conflict, GitRepo.sha(), [Path.t()], [{GitRepo.sha(), GitRepo.sha()}]}
          | {:error, term()}
  def run(ctx, tip) do
    with {:ok, commits} <- GitRepo.commits(ctx.git_repo, ctx.main, tip),
         {:ok, done, renames} <- integrated(ctx, tip) do
      commits
      |> Enum.reject(&MapSet.member?(done, identity(ctx.git_repo, &1)))
      |> Enum.reduce_while({:ok, [], renames}, fn sha, {:ok, applied, renames} ->
        case apply_commit(ctx, sha, renames) do
          {:ok, nil, renames} -> {:cont, {:ok, applied, renames}}
          {:ok, new, renames} -> {:cont, {:ok, [{sha, new} | applied], renames}}
          {:conflict, paths} -> {:halt, {:conflict, sha, paths, Enum.reverse(applied)}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, applied, _renames} -> {:ok, Enum.reverse(applied)}
        other -> other
      end
    end
  end

  @doc false
  # The commits of `writer` that main already holds as integrated (by their
  # GitStore-Integrated trailers), among main's commits since `tip`, and the
  # renames those commits made.
  @spec integrated(ctx(), String.t()) :: {:ok, MapSet.t(), map()} | {:error, term()}
  def integrated(ctx, tip) do
    with {:ok, commits} <- GitRepo.commits(ctx.git_repo, tip, ctx.main),
         do: Enum.reduce(commits, {:ok, MapSet.new(), %{}}, &collect(ctx, &1, &2))
  end

  defp collect(ctx, sha, {:ok, done, renames}) do
    {:ok, %{message: message}} = GitRepo.commit_info(ctx.git_repo, sha)
    trailers = GitRepo.trailers(message)
    prefix = ctx.writer <> "/"

    case for({@integrated, ^prefix <> original} <- trailers, do: original) do
      [] ->
        {:ok, done, renames}

      originals ->
        {:ok, MapSet.union(done, MapSet.new(originals)), renamed(ctx, trailers, renames)}
    end
  end

  defp renamed(ctx, trailers, renames) do
    for {@rekeyed, pair} <- trailers,
        [old, new] = String.split(pair, " ", parts: 2),
        into: renames,
        do: {old, rename(ctx, old, new)}
  end

  @doc false
  # The trailers of an integrated commit: it is known by its identity.
  def trailers(ctx, sha) do
    [
      {@integrated, "#{ctx.writer}/#{identity(ctx.git_repo, sha)}"},
      {"GitStore-Epoch", Integer.to_string(ctx.epoch)}
    ]
  end

  @doc false
  # A writer commit's identity: the commit it was first written as, kept
  # through rebuilds of its branch (GitStore-Origin), so that main's
  # GitStore-Integrated trailers name it whatever its current id.
  @spec identity(GitRepo.t(), GitRepo.sha()) :: GitRepo.sha()
  def identity(git_repo, sha) do
    with {:ok, %{message: message}} <- GitRepo.commit_info(git_repo, sha),
         [origin | _] <- for({@origin, origin} <- GitRepo.trailers(message), do: origin) do
      origin
    else
      _none -> sha
    end
  end

  @doc false
  # The trailers a rebuild adds to a commit it replays.
  @spec origin(GitRepo.t(), GitRepo.sha()) :: [GitRepo.trailer()]
  def origin(git_repo, sha) do
    case identity(git_repo, sha) do
      ^sha -> [{@origin, sha}]
      _kept -> []
    end
  end

  defp apply_commit(ctx, sha, renames) do
    with {:ok, info} <- GitRepo.commit_info(ctx.git_repo, sha),
         [parent | _] <- info.parents,
         {:ok, changes} <- GitRepo.changes(ctx.git_repo, parent, sha),
         [] <- forbidden(ctx, changes) do
      if Enum.any?(changes, fn {path, _} -> remap(path, renames) != path end) do
        by_files(ctx, sha, info, parent, changes, renames, [])
      else
        pick(ctx, sha, info, parent, changes, renames)
      end
    else
      [] -> {:conflict, []}
      [_ | _] = forbidden -> {:conflict, forbidden}
      {:error, reason} -> {:error, reason}
    end
  end

  defp pick(ctx, sha, info, parent, changes, renames) do
    case GitRepo.cherry_pick(ctx.git_repo, sha, trailers(ctx, sha)) do
      {:ok, new} ->
        {:ok, new, renames}

      {:error, {:conflict, paths}} ->
        case collisions(ctx, changes, paths) do
          [] ->
            {:conflict, paths}

          roots ->
            case rekey(ctx, roots, renames) do
              {:ok, renames, pairs} -> by_files(ctx, sha, info, parent, changes, renames, pairs)
              :error -> {:conflict, paths}
            end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The documents this commit inserts that main has at the same key, when
  # every conflicting path is one of them or in one's directory, and each may
  # be rekeyed; [] otherwise.
  # A :forbid path, which only a stale holder writes off main, always waits
  # for a person.
  defp forbidden(%{layout: nil}, _changes), do: []

  defp forbidden(ctx, changes),
    do:
      for({path, _status} <- changes, Sensibility.of_path(ctx.layout, path) == :forbid, do: path)

  defp collisions(%{layout: nil}, _changes, _paths), do: []

  defp collisions(ctx, changes, paths) do
    roots =
      for {path, :added} <- changes,
          Sensibility.document(ctx.layout, path) != nil,
          Sensibility.of_path(ctx.layout, path) == :free,
          Sensibility.rekey?(ctx.layout, path),
          match?({:ok, _}, GitRepo.read_file(ctx.git_repo, ctx.main, path)),
          do: path

    covered? = fn path ->
      Enum.any?(roots, &(path == &1 or String.starts_with?(path, Path.rootname(&1) <> "/")))
    end

    if roots != [] and paths != [] and Enum.all?(paths, covered?), do: roots, else: []
  end

  # A new key for each root: the renames, and the pairs to write as trailers.
  defp rekey(ctx, roots, renames) do
    Enum.reduce_while(roots, {:ok, renames, []}, fn old, {:ok, renames, pairs} ->
      taken = for {_old, %{new: new}} <- renames, do: new

      case new_path(ctx, old, taken) do
        {:ok, new} ->
          {:cont, {:ok, Map.put(renames, old, rename(ctx, old, new)), [{old, new} | pairs]}}

        :error ->
          {:halt, :error}
      end
    end)
    |> case do
      {:ok, renames, pairs} -> {:ok, renames, Enum.reverse(pairs)}
      :error -> :error
    end
  end

  defp new_path(ctx, old, taken) do
    %{schema: schema, dir: dir, key: key, ext: ext} = Sensibility.document(ctx.layout, old)
    path = &"#{dir}/#{&1}.#{ext}"

    free? =
      &(path.(&1) not in taken and
          match?({:error, _}, GitRepo.read_file(ctx.git_repo, ctx.main, path.(&1))))

    case key_type(schema) do
      :uuid ->
        {:ok, path.(Ecto.UUID.generate())}

      {:timestamp, step} ->
        case DateTime.from_iso8601(key, Calendar.ISO, :basic) do
          {:ok, at, _offset} ->
            at
            |> DateTime.truncate(:second)
            |> Stream.iterate(&DateTime.add(&1, step, :second))
            |> Stream.drop(1)
            |> Stream.map(&DateTime.to_iso8601(&1, :basic))
            |> Enum.find(free?)
            |> then(&{:ok, path.(&1)})

          _invalid ->
            :error
        end

      nil ->
        :error
    end
  end

  @steps %{second: 1, minute: 60, hour: 3_600, day: 86_400}

  defp key_type(schema) do
    [field] = schema.__schema__(:primary_key)

    case schema.__schema__(:type, field) do
      :binary_id ->
        :uuid

      {:parameterized, {GitStore.Timestamp, %{truncate: truncate}}} ->
        {:timestamp, @steps[truncate]}

      _other ->
        nil
    end
  end

  # How a renamed document's path, directory and key change.
  defp rename(%{layout: nil}, _old, _new), do: nil

  defp rename(ctx, old, new) do
    case Sensibility.document(ctx.layout, new) do
      %{schema: schema, key: key} ->
        [field] = schema.__schema__(:primary_key)

        value =
          case key_type(schema) do
            {:timestamp, _step} ->
              {:ok, at, _} = DateTime.from_iso8601(key, Calendar.ISO, :basic)
              at

            _uuid ->
              key
          end

        %{
          new: new,
          old_dir: Path.rootname(old) <> "/",
          new_dir: Path.rootname(new) <> "/",
          schema: schema,
          field: Atom.to_string(field),
          value: value
        }

      nil ->
        nil
    end
  end

  defp remap(path, renames) do
    Enum.find_value(renames, path, fn {old, rename} ->
      cond do
        rename == nil ->
          nil

        path == old ->
          rename.new

        String.starts_with?(path, rename.old_dir) ->
          rename.new_dir <> String.replace_prefix(path, rename.old_dir, "")

        true ->
          nil
      end
    end)
  end

  # A renamed document's own file carries its key: written anew.
  defp transform(nil, _path, _renames), do: nil

  defp transform(content, path, renames) do
    case renames do
      %{^path => %{schema: schema, field: field, value: value}} ->
        codec = Schema.codec(schema)

        with {:ok, document, body} <- codec.decode(content),
             {:ok, encoded} <- codec.encode(Map.put(document, field, value), body) do
          encoded
        else
          _error -> content
        end

      _other ->
        content
    end
  end

  # The commit applied file by file, each path remapped: a file main changed
  # since the commit's parent is a conflict.
  defp by_files(ctx, sha, info, parent, changes, renames, pairs) do
    files = Enum.map(changes, &file(ctx, sha, parent, renames, &1))

    case for({:conflict, path} <- files, do: path) do
      [] ->
        writes = for {:write, target, content} <- files, do: {target, content}
        rekeyed = for {old, new} <- pairs, do: {@rekeyed, "#{old} #{new}"}
        message = GitRepo.with_trailers(info.message, trailers(ctx, sha) ++ rekeyed)

        case GitRepo.commit_files(ctx.git_repo, writes, message, info.author) do
          {:ok, new} -> {:ok, new, renames}
          {:error, reason} -> {:error, reason}
        end

      conflicts ->
        {:conflict, conflicts}
    end
  end

  # One file of the commit, against main: written, already there, or a
  # conflict when main changed it since the commit's parent.
  defp file(ctx, sha, parent, renames, {path, status}) do
    target = remap(path, renames)
    expected = if status != :added, do: read(ctx, parent, path) |> transform(path, renames)

    content =
      if status == :deleted, do: :delete, else: read(ctx, sha, path) |> transform(path, renames)

    case read(ctx, ctx.main, target) do
      ^expected -> {:write, target, content}
      nil when content == :delete -> :same
      ^content -> :same
      _changed -> {:conflict, path}
    end
  end

  defp read(ctx, rev, path) do
    case GitRepo.read_file(ctx.git_repo, rev, path) do
      {:ok, content} -> content
      {:error, _none} -> nil
    end
  end
end
