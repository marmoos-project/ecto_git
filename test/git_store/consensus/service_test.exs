defmodule GitStore.Consensus.ServiceTest do
  # Writers are registered by id in the BEAM (Transport.Local), and their Ecto
  # repos by module: one test at a time.
  use ExUnit.Case, async: false

  alias GitStore.Consensus
  alias GitStore.Consensus.History
  alias GitStore.Consensus.Message
  alias GitStore.Consensus.Record
  alias GitStore.Consensus.Token
  alias GitStore.Consensus.Transport.Local
  alias GitStore.GitRepo
  alias GitStore.Test.LossyTransport
  alias GitStore.Test.RemoteTransport

  for name <- [RepoA, RepoB, RepoC] do
    defmodule Module.concat(__MODULE__, name) do
      use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
    end
  end

  @moduletag :tmp_dir
  @prefix "ship-1"

  @writers %{
    a: {__MODULE__.RepoA, ConsensusA, "device-a"},
    b: {__MODULE__.RepoB, ConsensusB, "device-b"},
    c: {__MODULE__.RepoC, ConsensusC, "device-c"}
  }

  @timing [claim_wait: 300, claim_ttl: 300, answer_timeout: 1_000, offer_timeout: 600]

  setup %{tmp_dir: dir} do
    origin = Path.join(dir, "origin.git")
    seed = Path.join(dir, "seed")
    git!(dir, ["init", "-q", "--bare", "-b", "main", origin])
    git!(dir, ["clone", "-q", origin, seed])
    File.write!(Path.join(seed, "meta.md"), "---\napi_version: 1\n---\n")
    git!(seed, ["add", "meta.md"])
    git!(seed, ["commit", "-q", "-m", "meta"])
    git!(seed, ["push", "-q", "origin", "HEAD:main"])

    start_supervised!(%{id: LossyTransport, start: {LossyTransport, :start_link, []}})
    {:ok, policies} = Agent.start_link(fn -> %{} end)
    test = self()

    %{dir: dir, origin: origin, policies: policies, pid: test}
  end

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.email=t@t", "-c", "user.name=t" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    out
  end

  # A writer: its Ecto repo, its clone of origin, its service.
  defp start!(ctx, key, opts \\ []) do
    {repo, service, writer} = @writers[key]
    root = Path.join(ctx.dir, Atom.to_string(key))
    path = Path.join(root, @prefix)
    File.mkdir_p!(root)
    git!(root, ["clone", "-q", Keyword.get(opts, :clone_from, ctx.origin), path])

    start_supervised!(
      {repo, path: root, flat: true, author: {writer, "#{writer}@example.invalid"}}
    )

    policies = ctx.policies
    test = ctx.pid

    policy = fn prefix, claimant ->
      send(test, {:policy, writer, prefix, claimant})

      case Agent.get(policies, &Map.get(&1, writer, :refuse)) do
        :ask ->
          ref = make_ref()
          send(test, {:asked, writer, ref})
          {:ask, ref}

        answer ->
          answer
      end
    end

    config =
      [
        name: service,
        repo: repo,
        writer: writer,
        transports: [{Keyword.get(opts, :transport, LossyTransport), []}],
        release_policy: policy,
        idle_timeout: 60_000
      ] ++ @timing ++ Keyword.drop(opts, [:transport, :clone_from])

    start_supervised!({Consensus, config}, id: service)
    %{service: service, writer: writer, path: path, git_repo: %GitRepo{path: path}}
  end

  defp worktree_of(ctx, dir), do: {:worktree, &Path.join([ctx.dir, dir, &1])}

  defp policy(ctx, writer, answer),
    do: Agent.update(ctx.policies, &Map.put(&1, writer.writer, answer))

  defp record(writer) do
    {:ok, record} = Record.read(writer.git_repo)
    record
  end

  defp token(writer), do: record(writer).token

  defp branch(writer) do
    {:ok, branch} = GitRepo.current_branch(writer.path)
    branch
  end

  defp sha!(writer, rev), do: writer.path |> git!(["rev-parse", rev]) |> String.trim()

  defp server(writer) do
    [{pid, _}] = Registry.lookup(Module.concat(writer.service, Servers), @prefix)
    pid
  end

  defp claims_sent, do: Enum.count(LossyTransport.sent(), &match?({_, _, %Message.Claim{}}, &1))

  defp eventually(fun, tries \\ 100) do
    fun.()
  rescue
    error in [ExUnit.AssertionError, MatchError] ->
      if tries == 0, do: reraise(error, __STACKTRACE__)
      Process.sleep(20)
      eventually(fun, tries - 1)
  end

  # Samples the writers' records all along a test: never two tokens.
  defp watch!(writers) do
    parent = self()

    pid =
      spawn_link(fn ->
        loop = fn loop, seen ->
          receive do
            :stop -> send(parent, {:watched, seen})
          after
            0 ->
              tokens =
                for w <- writers,
                    {:ok, %Record{token: %Token{} = t}} <- [Record.read(w.git_repo)],
                    do: {t.holder, t.epoch}

              seen = if length(tokens) > 1, do: [tokens | seen], else: seen
              Process.sleep(1)
              loop.(loop, seen)
          end
        end

        loop.(loop, [])
      end)

    on_exit(fn -> if Process.alive?(pid), do: send(pid, :stop) end)
    pid
  end

  defp never_two_holders!(watcher) do
    send(watcher, :stop)
    assert_receive {:watched, seen}, 1_000
    assert seen == [], "two holders at once: #{inspect(seen)}"
  end

  # a holds epoch 1; b does not, and its main names a, as a recent main
  # does.
  defp two!(ctx, opts \\ []) do
    a = start!(ctx, :a, opts)
    b = start!(ctx, :b, opts)
    assert {:ok, %Token{holder: "device-a", epoch: 1}} = Consensus.adopt(a.service, @prefix)
    git!(a.path, ["push", "-q", "origin", "main"])
    git!(b.path, ["pull", "-q", "--ff-only", "origin", "main"])
    {a, b}
  end

  describe "intent/3" do
    test "the holder writes main, a :free write never claims", ctx do
      {a, b} = two!(ctx)
      before = length(LossyTransport.sent())

      assert {:ok, :main} = Consensus.intent(a.service, @prefix, :forbid)
      assert {:ok, :main} = Consensus.intent(a.service, @prefix, :free)
      assert {:ok, {:branch, "writer/device-b"}} = Consensus.intent(b.service, @prefix, :free)
      assert length(LossyTransport.sent()) == before
      assert branch(a) == "main"
      assert {:error, :adopted} = Consensus.adopt(b.service, @prefix)
    end

    test "a refusal is answered again without a claim for claim_ttl", ctx do
      {a, b} = two!(ctx)
      w = watch!([a, b])

      assert {:ok, {:branch, "writer/device-b"}, :refused} =
               Consensus.intent(b.service, @prefix, :branch)

      assert_receive {:policy, "device-a", @prefix, "device-b"}
      sent = claims_sent()

      assert {:error, :refused} = Consensus.intent(b.service, @prefix, :forbid)
      assert claims_sent() == sent
      refute_received {:policy, _, _, _}

      Process.sleep(350)
      assert {:error, :refused} = Consensus.intent(b.service, @prefix, :forbid)
      assert claims_sent() == sent + 1
      assert_receive {:policy, "device-a", @prefix, "device-b"}
      never_two_holders!(w)
    end

    test "concurrent intents wait for one claim", ctx do
      {a, b} = two!(ctx)
      policy(ctx, a, :accept)

      results =
        1..5
        |> Enum.map(fn _ ->
          Task.async(fn -> Consensus.intent(b.service, @prefix, :forbid) end)
        end)
        |> Enum.map(&Task.await/1)

      assert Enum.all?(results, &(&1 == {:ok, :main}))
      assert claims_sent() == 1
    end

    test "paths are resolved with the layouts", ctx do
      {_a, b} = two!(ctx, layouts: [GitStore.Test.Voyage])

      assert_raise ArgumentError, ~r/no layout/, fn ->
        Consensus.intent(b.service, "other-1", ["meta.md"])
      end

      {:error, {:not_found, "voyage-9"}} = Consensus.intent(b.service, "voyage-9", ["meta.md"])
    end

    test "cannot claim inside a transaction", ctx do
      {_a, b} = two!(ctx)
      {repo, _service, _writer} = @writers.b

      assert {:error, %ArgumentError{}} =
               repo.transaction(fn ->
                 try do
                   Consensus.intent(b.service, @prefix, :forbid)
                 rescue
                   error -> repo.rollback(error)
                 end
               end)
    end
  end

  describe "the handover" do
    test "accepted: the token moves in four messages, main with it", ctx do
      {a, b} = two!(ctx)
      w = watch!([a, b])
      policy(ctx, a, :accept)
      :ok = Consensus.subscribe(a.service, @prefix)
      :ok = Consensus.subscribe(b.service, @prefix)

      assert {:ok, :main} = Consensus.intent(b.service, @prefix, :forbid)

      assert %Token{holder: "device-b", epoch: 2, fence: fence} = token(b)
      assert sha!(b, "main") == fence
      assert branch(b) == "main"
      assert sha!(a, "main") == fence
      assert branch(a) == "writer/device-a"

      assert git!(a.path, ["log", "-1", "--format=%s", "main"]) ==
               "consensus: token to device-b\n"

      assert %Record{token: nil} = record(a)
      eventually(fn -> assert %Record{given: nil} = record(a) end)

      assert_receive {Consensus, @prefix, {:holder, "device-b", 2}}
      assert_receive {Consensus, @prefix, {:holder, "device-b", 2}}

      types =
        for {_from, _to, %type{}} <- LossyTransport.sent(), type != Message.Written, do: type

      assert types == [
               Message.Claim,
               Message.Offer,
               Message.Accept,
               Message.Grant,
               Message.Granted
             ]

      # b answers locally now; a claims from b, which refuses.
      assert {:ok, :main} = Consensus.intent(b.service, @prefix, :forbid)
      assert {:error, :refused} = Consensus.intent(a.service, @prefix, :forbid)

      assert {:ok, %{holds: true, token: %Token{epoch: 2}, claim: nil}} =
               Consensus.status(b.service, @prefix)

      assert {:ok, %{holds: false, holder: %Token{holder: "device-b"}, branch: "writer/device-a"}} =
               Consensus.status(a.service, @prefix)

      never_two_holders!(w)
    end

    test "asked, then accepted or refused by answer/3, or not answered in time", ctx do
      {a, b} = two!(ctx)
      w = watch!([a, b])
      policy(ctx, a, :ask)
      :ok = Consensus.subscribe(a.service, @prefix)
      :ok = Consensus.subscribe(b.service, @prefix)

      # Refused.
      assert {:error, :pending} = Consensus.intent(b.service, @prefix, :forbid)
      assert_receive {:asked, "device-a", ref}
      assert_receive {Consensus, @prefix, {:claimed, "device-b", ^ref}}
      assert {:ok, %{claimed_by: "device-b"}} = Consensus.status(a.service, @prefix)
      assert :ok = Consensus.answer(a.service, ref, :refuse)
      assert {:error, :not_found} = Consensus.answer(a.service, ref, :accept)
      assert_receive {Consensus, @prefix, {:claim, :refused}}

      # Not answered in time.
      Process.sleep(350)
      assert {:ok, {:branch, _}, :pending} = Consensus.intent(b.service, @prefix, :branch)
      assert_receive {:asked, "device-a", _ref}
      assert_receive {Consensus, @prefix, {:claim, :refused}}, 2_000

      # Accepted.
      Process.sleep(350)
      assert {:error, :pending} = Consensus.intent(b.service, @prefix, :forbid)
      assert_receive {:asked, "device-a", ref}
      assert {:ok, %{claim: :pending}} = Consensus.status(b.service, @prefix)
      assert :ok = Consensus.answer(a.service, ref, :accept)
      assert_receive {Consensus, @prefix, {:holder, "device-b", 2}}
      eventually(fn -> assert %Token{holder: "device-b", epoch: 2} = token(b) end)
      assert {:ok, :main} = Consensus.intent(b.service, @prefix, :forbid)

      never_two_holders!(w)
    end

    test "an unreachable holder: nobody gets the token", ctx do
      {a, b} = two!(ctx)
      policy(ctx, a, :accept)
      :ok = Local.disconnect(a.writer, b.writer)

      assert {:error, :unreachable} = Consensus.intent(b.service, @prefix, :forbid)
      sent = claims_sent()
      assert {:ok, {:branch, _}, :unreachable} = Consensus.intent(b.service, @prefix, :branch)
      assert claims_sent() == sent
      assert token(b) == nil
      assert %Token{epoch: 1} = token(a)

      :ok = Local.reconnect(a.writer, b.writer)
      Process.sleep(350)
      assert {:ok, :main} = Consensus.intent(b.service, @prefix, :forbid)
    end

    test "a repository nobody holds is written as before", ctx do
      _a = start!(ctx, :a)
      b = start!(ctx, :b)

      assert {:ok, :main} = Consensus.intent(b.service, @prefix, :forbid)
      assert claims_sent() == 0
      assert {:ok, %{holds: false, holder: nil}} = Consensus.status(b.service, @prefix)
      # Not under a consensus: the checkout is left alone.
      assert branch(b) == "main"
    end

    test "three writers: a claim follows the hint to the new holder", ctx do
      {a, b} = two!(ctx)
      c = start!(ctx, :c)
      w = watch!([a, b, c])
      policy(ctx, a, :accept)
      policy(ctx, b, :accept)

      assert {:ok, :main} = Consensus.intent(b.service, @prefix, :forbid)

      # c's main is origin's: it names nobody; c broadcasts, a answers
      # not_holder with b, c follows it.
      assert {:ok, :main} = Consensus.intent(c.service, @prefix, :forbid)
      assert %Token{holder: "device-c", epoch: 3, fence: fence} = token(c)
      assert sha!(c, "main") == fence
      assert {:ok, %Token{holder: "device-c", epoch: 3}} = History.holder(c.git_repo)
      assert git!(c.path, ["log", "--format=%s", "main"]) =~ "token to device-b\n"
      assert token(a) == nil and token(b) == nil

      never_two_holders!(w)
    end

    test "commits through the git remote", ctx do
      {a, b} = two!(ctx, transport: RemoteTransport)
      policy(ctx, a, :accept)

      assert {:ok, :main} = Consensus.intent(b.service, @prefix, :forbid)
      %Token{fence: fence} = token(b)
      assert git!(ctx.origin, ["rev-parse", "main"]) == fence <> "\n"
      assert sha!(b, "refs/remotes/origin/main") == fence

      assert [{_, _, %Message.Offer{pack: nil}}] =
               for({_, _, %Message.Offer{}} = sent <- LossyTransport.sent(), do: sent)
    end

    test "a writer whose repository is the git server (remote: nil) pushes nothing", ctx do
      server_opts = [
        transport: RemoteTransport,
        remote: nil,
        writer_checkout: worktree_of(ctx, "a-writer")
      ]

      a = start!(ctx, :a, server_opts)
      {:ok, _token} = Consensus.adopt(a.service, @prefix)
      # Others push to it, as to a git server.
      git!(a.path, ["config", "receive.denyCurrentBranch", "updateInstead"])
      b = start!(ctx, :b, transport: RemoteTransport, clone_from: a.path)
      policy(ctx, a, :accept)
      origin_main = git!(ctx.origin, ["rev-parse", "main"])

      assert {:ok, :main} = Consensus.intent(b.service, @prefix, :forbid)
      %Token{fence: fence} = token(b)
      # The fence is a's own; b fetched it from a; nothing went elsewhere.
      assert sha!(a, "main") == fence and branch(a) == "main"
      assert sha!(b, "refs/remotes/origin/main") == fence
      assert git!(ctx.origin, ["rev-parse", "main"]) == origin_main

      # b writes main and pushes it to a; a, without the token, follows it
      # from its own refs, its writer branch (in its worktree) rebuilt on it.
      :ok = Consensus.subscribe(a.service, @prefix)
      File.write!(Path.join(b.path, "note.md"), "b\n")
      git!(b.path, ["add", "note.md"])
      git!(b.path, ["commit", "-q", "-m", "note"])
      # Pushed with git, as to the real server (libgit2 does not push to a
      # checked-out branch); announced as the relay would.
      git!(b.path, ["push", "-q", "origin", "main"])
      head = sha!(b, "main")

      written = %Message.Written{
        repo: @prefix,
        ref: "refs/heads/main",
        sha: head,
        writer: "device-b"
      }

      :ok = Consensus.deliver(a.service, "device-b", written)

      assert_receive {Consensus, @prefix, {:written, "refs/heads/main", ^head, "device-b"}}
      assert sha!(a, "main") == head
      eventually(fn -> assert sha!(a, "writer/device-a") == head end)
    end

    test "a worktree writer keeps main checked out", ctx do
      worktree = fn writer -> {:worktree, &Path.join([ctx.dir, writer, &1])} end
      a = start!(ctx, :a, writer_checkout: worktree.("a-writer"))
      b = start!(ctx, :b, writer_checkout: worktree.("b-writer"))
      {:ok, _token} = Consensus.adopt(a.service, @prefix)
      git!(a.path, ["push", "-q", "origin", "main"])
      git!(b.path, ["pull", "-q", "--ff-only", "origin", "main"])
      policy(ctx, a, :accept)

      assert {:ok, :main} = Consensus.intent(b.service, @prefix, :forbid)
      %Token{fence: fence} = token(b)

      for w <- [a, b], do: assert(branch(w) == "main")
      assert sha!(b, "HEAD") == fence
      assert git!(b.path, ["status", "--porcelain"]) == ""

      a_tree = Path.join([ctx.dir, "a-writer", @prefix])
      assert git!(a_tree, ["rev-parse", "--abbrev-ref", "HEAD"]) == "writer/device-a\n"
      assert git!(a.path, ["worktree", "list"]) =~ a_tree
    end
  end

  describe "lost messages" do
    test "a lost offer: the holder keeps the token at n+2", ctx do
      {a, b} = two!(ctx)
      w = watch!([a, b])
      policy(ctx, a, :accept)
      LossyTransport.drop(Message.Offer)

      assert {:error, :pending} = Consensus.intent(b.service, @prefix, :forbid)

      eventually(fn -> assert %Token{holder: "device-a", epoch: 3} = token(a) end)
      %Token{fence: kept} = token(a)
      assert git!(a.path, ["log", "-1", "--format=%s", kept]) == "consensus: token kept\n"
      assert branch(a) == "main"
      assert {:ok, :main} = Consensus.intent(a.service, @prefix, :forbid)
      assert token(b) == nil
      never_two_holders!(w)
    end

    test "a lost accept: grant? stands for it while the offer is open", ctx do
      {a, b} = two!(ctx)
      w = watch!([a, b])
      policy(ctx, a, :accept)
      LossyTransport.drop(Message.Accept)

      assert {:error, :pending} = Consensus.intent(b.service, @prefix, :forbid)
      eventually(fn -> assert %Token{holder: "device-b", epoch: 2} = token(b) end)
      assert token(a) == nil
      never_two_holders!(w)
    end

    test "a lost accept and its queries: the offer is cancelled", ctx do
      {a, b} = two!(ctx)
      w = watch!([a, b])
      policy(ctx, a, :accept)
      LossyTransport.drop(Message.Accept)
      LossyTransport.drop(Message.GrantQuery, :infinity)

      assert {:error, :pending} = Consensus.intent(b.service, @prefix, :forbid)
      eventually(fn -> assert %Token{holder: "device-a", epoch: 3} = token(a) end)
      assert %Record{accepted: {"device-a", 2}, token: nil} = record(b)

      # They meet again: a late accept is answered cancelled.
      LossyTransport.deliver_all()
      eventually(fn -> assert %Record{accepted: nil, token: nil} = record(b) end)
      assert %Token{holder: "device-a", epoch: 3} = token(a)
      never_two_holders!(w)
    end

    test "a lost grant leaves the token with nobody, until they meet again", ctx do
      {a, b} = two!(ctx)
      w = watch!([a, b])
      policy(ctx, a, :accept)
      LossyTransport.drop(Message.Grant)
      LossyTransport.drop(Message.GrantQuery, :infinity)

      assert {:error, :pending} = Consensus.intent(b.service, @prefix, :forbid)
      eventually(fn -> assert %Record{token: nil, given: {"device-b", 2}} = record(a) end)
      eventually(fn -> assert %Record{token: nil, accepted: {"device-a", 2}} = record(b) end)
      Process.sleep(400)
      assert token(a) == nil and token(b) == nil
      assert {:ok, %{claim: {:accepted, 2}}} = Consensus.status(b.service, @prefix)

      LossyTransport.deliver_all()
      eventually(fn -> assert %Token{holder: "device-b", epoch: 2} = token(b) end)
      eventually(fn -> assert %Record{given: nil, token: nil} = record(a) end)
      never_two_holders!(w)
    end

    test "a lost confirmation: the grant again is confirmed again", ctx do
      {a, b} = two!(ctx)
      policy(ctx, a, :accept)
      LossyTransport.drop(Message.Granted)

      assert {:ok, :main} = Consensus.intent(b.service, @prefix, :forbid)
      assert %Record{given: {"device-b", 2}} = record(a)

      # b's grant? never comes now it holds; a's grant again would be
      # confirmed. Simulated: a answers b's late query.
      send(server(a), {Message, "device-b", %Message.GrantQuery{repo: @prefix, epoch: 2}})
      eventually(fn -> assert %Record{given: nil} = record(a) end)
      assert %Token{holder: "device-b"} = token(b)
    end
  end

  describe "crashes" do
    test "the holder stopped between the fence and the accept keeps the token", ctx do
      {a, b} = two!(ctx)
      w = watch!([a, b])
      policy(ctx, a, :accept)
      LossyTransport.drop(Message.Offer)

      assert {:error, :pending} = Consensus.intent(b.service, @prefix, :forbid)
      assert {:ok, %{claimed_by: "device-b"}} = Consensus.status(a.service, @prefix)
      Process.exit(server(a), :kill)

      assert {:ok, %{holds: true, token: %Token{epoch: 3, fence: kept}}} =
               Consensus.status(a.service, @prefix)

      assert git!(a.path, ["log", "-1", "--format=%s", kept]) == "consensus: token kept\n"
      assert branch(a) == "main"
      never_two_holders!(w)
    end

    test "the claimant stopped after accepting gets the grant when it restarts", ctx do
      {a, b} = two!(ctx)
      w = watch!([a, b])
      policy(ctx, a, :accept)
      LossyTransport.drop(Message.Grant)
      LossyTransport.drop(Message.GrantQuery, :infinity)

      assert {:error, :pending} = Consensus.intent(b.service, @prefix, :forbid)
      eventually(fn -> assert %Record{accepted: {"device-a", 2}} = record(b) end)
      Process.exit(server(b), :kill)
      LossyTransport.deliver_all()

      assert {:ok, %{claim: {:accepted, 2}}} = Consensus.status(b.service, @prefix)
      eventually(fn -> assert %Token{holder: "device-b", epoch: 2} = token(b) end)
      assert branch(b) == "main"
      never_two_holders!(w)
    end

    test "a message for a repository whose server is not running starts it", ctx do
      {a, b} = two!(ctx)
      policy(ctx, a, :accept)
      Process.exit(server(a), :kill)

      assert {:ok, :main} = Consensus.intent(b.service, @prefix, :forbid)
    end
  end
end
