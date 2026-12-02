defmodule GitStore.Consensus.TakeoverTest do
  # Writers are registered by id in the BEAM (Transport.Local), and their Ecto
  # repos by module: one test at a time.
  use ExUnit.Case, async: false

  import Ecto.Changeset, only: [change: 2]

  alias GitStore.Consensus
  alias GitStore.Consensus.Record
  alias GitStore.Consensus.Token
  alias GitStore.Consensus.Transport.Local
  alias GitStore.GitRepo

  for name <- [RepoA, RepoB, RepoC] do
    defmodule Module.concat(__MODULE__, name) do
      use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
    end
  end

  defmodule Meta do
    use GitStore.Schema

    @primary_key :singleton
    document "meta" do
      field(:name, :string)
    end
  end

  defmodule Entry do
    use GitStore.Schema

    @primary_key {:id, :binary_id, autogenerate: true}
    document "logbook" do
      body(:message)
    end
  end

  defmodule Ship do
    use GitStore.Schema

    repo "ship" do
      document(:meta, Meta)
      collection(:logbook, Entry)
    end
  end

  alias __MODULE__.{RepoA, RepoB, RepoC}

  @moduletag :tmp_dir
  @prefix "ship-1"
  @day 86_400_000
  @t0 ~U[2026-12-01 08:00:00Z]

  setup %{tmp_dir: dir} = tags do
    transport = if tags[:remote], do: GitStore.Test.RemoteTransport, else: Local

    if tags[:remote],
      do: start_supervised!(%{id: :lossy, start: {GitStore.Test.LossyTransport, :start_link, []}})

    clock = start_supervised!({Agent, fn -> @t0 end})

    # Partitions are the BEAM's: undone for the next tests.
    on_exit(fn ->
      for {x, y} <- [{"writer-a", "writer-b"}, {"writer-a", "writer-c"}, {"writer-b", "writer-c"}],
          do: Local.reconnect(x, y)
    end)

    ctx = %{dir: dir, clock: clock, transport: transport}
    a = start!(ctx, :a, RepoA)
    RepoA.insert!(%Meta{name: "Out"}, prefix: @prefix)

    for key <- [:b, :c] do
      File.mkdir_p!(root = Path.join(dir, Atom.to_string(key)))
      git!(root, ["clone", "-q", a.path, Path.join(root, @prefix)])
    end

    Map.merge(ctx, %{a: a, b: start!(ctx, :b, RepoB), c: start!(ctx, :c, RepoC)})
  end

  defp start!(ctx, key, repo) do
    writer = "writer-#{key}"
    service = Module.concat(__MODULE__, "Consensus#{key}")
    root = Path.join(ctx.dir, Atom.to_string(key))
    author = {writer, "#{writer}@example.invalid"}
    start_supervised!({repo, path: root, flat: true, author: author, consensus: service})
    clock = ctx.clock

    start_supervised!(
      {Consensus,
       name: service,
       repo: repo,
       writer: writer,
       layouts: [Ship],
       transports: [{ctx.transport, []}],
       claim_wait: 200,
       claim_ttl: 200,
       clock: fn -> Agent.get(clock, & &1) end},
      id: service
    )

    %{service: service, writer: writer, repo: repo, path: Path.join(root, @prefix)}
  end

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.email=t@t", "-c", "user.name=t" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    out
  end

  defp later(ctx, ms), do: Agent.update(ctx.clock, &DateTime.add(&1, ms, :millisecond))

  defp record(w) do
    {:ok, record} = Record.read(%GitRepo{path: w.path})
    record
  end

  defp sha(w, rev), do: w.path |> git!(["rev-parse", rev]) |> String.trim()

  defp files(w, rev),
    do:
      w.path
      |> git!(["ls-tree", "-r", "--name-only", rev, "logbook"])
      |> String.split("\n", trim: true)

  defp apart(w, others), do: for(o <- others, do: :ok = Local.disconnect(w.writer, o.writer))
  defp together(w, others), do: for(o <- others, do: :ok = Local.reconnect(w.writer, o.writer))

  # w finds a's token unreachable, then waits out the delay.
  defp lost!(ctx, w) do
    assert {:error, :unreachable} = Consensus.intent(w.service, @prefix, :forbid)
    later(ctx, @day)
    Process.sleep(220)
    assert {:error, :unreachable} = Consensus.intent(w.service, @prefix, :forbid)
  end

  defp eventually(fun, tries \\ 100) do
    fun.()
  rescue
    error in [ExUnit.AssertionError, MatchError] ->
      if tries == 0, do: reraise(error, __STACKTRACE__)
      Process.sleep(20)
      eventually(fun, tries - 1)
  end

  test "the holder unreachable for takeover_after can be taken over", ctx do
    %{a: a, b: b} = ctx
    apart(a, [b, ctx.c])
    :ok = Consensus.subscribe(b.service, @prefix)
    main = sha(b, "main")

    assert {:error, :unreachable} = Consensus.intent(b.service, @prefix, :forbid)
    assert %Record{unreachable_since: @t0} = record(b)
    refute_received {Consensus, @prefix, {:takeover_possible, _, _}}

    # Too early: nothing written.
    later(ctx, @day - 1)
    assert {:error, :too_early} = Consensus.take_over(b.service, @prefix)
    assert sha(b, "main") == main
    assert %Record{token: nil} = record(b)

    # The first unreachable time survives a restart.
    [{pid, _}] = Registry.lookup(Module.concat(b.service, Servers), @prefix)
    Process.exit(pid, :kill)
    later(ctx, 1)
    Process.sleep(220)
    assert {:error, :unreachable} = Consensus.intent(b.service, @prefix, :forbid)
    assert %Record{unreachable_since: @t0} = record(b)
    assert_receive {Consensus, @prefix, {:takeover_possible, "writer-a", @t0}}

    assert {:ok, %Token{holder: "writer-b", epoch: 2, fence: fence}} =
             Consensus.take_over(b.service, @prefix)

    assert sha(b, "main") == fence

    assert git!(b.path, ["log", "-1", "--format=%B", "main"]) ==
             "consensus: token taken over by writer-b\n\n" <>
               "GitStore-Token: writer-b\nGitStore-Epoch: 2\nGitStore-Takeover: writer-a\n\n"

    assert %Record{token: %Token{epoch: 2}, unreachable_since: nil} = record(b)
    assert {:ok, :main} = Consensus.intent(b.service, @prefix, :forbid)
    assert {:error, :holder} = Consensus.take_over(b.service, @prefix)
  end

  test "the holder answering clears the unreachable time", ctx do
    %{a: a, b: b} = ctx
    apart(a, [b])
    assert {:error, :unreachable} = Consensus.intent(b.service, @prefix, :forbid)
    assert %Record{unreachable_since: @t0} = record(b)

    together(a, [b])
    Process.sleep(220)
    assert {:error, :refused} = Consensus.intent(b.service, @prefix, :forbid)
    assert %Record{unreachable_since: nil} = record(b)
    later(ctx, 2 * @day)
    assert {:error, :too_early} = Consensus.take_over(b.service, @prefix)
  end

  test "the old holder comes back: its commits move to its writer branch, none lost", ctx do
    %{a: a, b: b} = ctx
    apart(a, [b, ctx.c])
    lost!(ctx, b)
    {:ok, _token} = Consensus.take_over(b.service, @prefix)

    # Meanwhile, a, unaware, writes main: two entries and meta.md.
    for i <- 1..2, do: RepoA.insert!(%Entry{message: "a#{i}\n"}, prefix: @prefix)
    {:ok, meta} = GitStore.get(RepoA, Ship, :meta, prefix: @prefix)
    RepoA.update!(change(meta, name: "By a"))
    a_main = sha(a, "main")
    RepoB.insert!(%Entry{message: "b\n"}, prefix: @prefix)

    :ok = Consensus.subscribe(a.service, @prefix)
    together(a, [b, ctx.c])
    :ok = Consensus.announce(b.service, @prefix)

    assert_receive {Consensus, @prefix, {:token_lost, 1}}, 2_000
    assert %Record{token: nil} = record(a)
    assert sha(a, "main") == sha(b, "main")
    assert git!(a.path, ["rev-parse", "--abbrev-ref", "HEAD"]) == "writer/writer-a\n"

    # a's three commits are on its writer branch, on b's main.
    branch_commits = git!(a.path, ["log", "--format=%s", "main..writer/writer-a"])
    assert branch_commits =~ "update meta.md"
    assert length(String.split(branch_commits, "\n", trim: true)) == 3
    assert length(files(a, "writer/writer-a")) == 3
    assert git!(a.path, ["merge-base", "--is-ancestor", "main", "writer/writer-a"]) == ""
    refute sha(a, "main") == a_main

    # b integrates them: the entries go in, meta.md waits for a person.
    assert {:error, {:conflict, commit, ["meta.md"]}} =
             Consensus.integrate(b.service, @prefix, a.writer)

    assert length(files(b, "main")) == 3
    # Dropped by the person: a's branch drops it too once it follows.
    assert {:ok, []} = Consensus.resolve(b.service, @prefix, a.writer, commit, :dropped)
    eventually(fn -> assert sha(a, "main") == sha(b, "main") end)
    eventually(fn -> assert sha(a, "writer/writer-a") == sha(a, "main") end)
  end

  test "two takeovers at one epoch: without a server, the smaller writer id wins", ctx do
    %{a: a, b: b, c: c} = ctx
    apart(a, [b, c])
    apart(b, [c])
    lost!(ctx, b)
    lost!(ctx, c)
    {:ok, %Token{epoch: 2}} = Consensus.take_over(b.service, @prefix)
    {:ok, %Token{epoch: 2}} = Consensus.take_over(c.service, @prefix)
    RepoC.insert!(%Entry{message: "c\n"}, prefix: @prefix)

    :ok = Consensus.subscribe(c.service, @prefix)
    together(b, [c])
    :ok = Consensus.announce(c.service, @prefix)
    :ok = Consensus.announce(b.service, @prefix)

    assert_receive {Consensus, @prefix, {:token_lost, 2}}, 2_000
    assert %Record{token: %Token{holder: "writer-b", epoch: 2}} = record(b)
    assert %Record{token: nil} = record(c)
    assert sha(c, "main") == sha(b, "main")
    assert git!(c.path, ["log", "--format=%s", "main..writer/writer-c"]) =~ "insert logbook/"
  end

  @tag :remote
  test "two takeovers at one epoch: the one the git server got first wins", ctx do
    %{a: a, b: b, c: c} = ctx
    origin = Path.join(ctx.dir, "origin.git")
    git!(ctx.dir, ["clone", "-q", "--bare", a.path, origin])
    for w <- [b, c], do: git!(w.path, ["remote", "set-url", "origin", origin])

    apart(a, [b, c])
    apart(b, [c])
    lost!(ctx, b)
    lost!(ctx, c)

    # c first: its takeover reaches the server; b's push is then refused.
    {:ok, %Token{epoch: 2}} = Consensus.take_over(c.service, @prefix)

    assert git!(origin, ["log", "-1", "--format=%s", "main"]) ==
             "consensus: token taken over by writer-c\n"

    :ok = Consensus.subscribe(b.service, @prefix)

    {:ok, %Token{epoch: 2}} = Consensus.take_over(b.service, @prefix)
    assert_receive {Consensus, @prefix, {:token_lost, 2}}, 2_000

    assert %Record{token: nil} = record(b)
    assert %Record{token: %Token{holder: "writer-c", epoch: 2}} = record(c)
    assert sha(b, "main") == git!(origin, ["rev-parse", "main"]) |> String.trim()

    # b's own takeover commit is empty: nothing of its own to keep.
    assert sha(b, "writer/writer-b") == sha(b, "main")
  end
end
