defmodule GitStore.Consensus.TransportTest do
  use ExUnit.Case, async: true

  alias GitStore.Consensus
  alias GitStore.Consensus.Message
  alias GitStore.Consensus.Transport.Local

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({Repo, path: Path.join(dir, "repos"), flat: true})
    :ok
  end

  @sha String.duplicate("a", 40)
  @fence String.duplicate("b", 40)

  # A writer id and a service name unique to the test.
  defp names(name) do
    id = "#{name}-#{System.unique_integer([:positive])}"
    {id, :"consensus_#{id}"}
  end

  defp start_writer!(name, transports \\ [{Local, []}]) do
    {writer, service} = names(name)

    start_supervised!(
      {Consensus, name: service, repo: Repo, writer: writer, transports: transports},
      id: service
    )

    {writer, service}
  end

  @messages [
    %Message.Claim{repo: "ship-1", have: @sha},
    %Message.Claim{repo: "ship-1", have: nil},
    %Message.NotHolder{repo: "ship-1", holder: "device-c", epoch: 7},
    %Message.NotHolder{repo: "ship-1"},
    %Message.Refused{repo: "ship-1"},
    %Message.Offer{repo: "ship-1", epoch: 8, fence: @fence, pack: <<"PACK", 0, 1, 255>>},
    %Message.Offer{repo: "ship-1", epoch: 8, fence: @fence},
    %Message.Accept{repo: "ship-1", epoch: 8},
    %Message.Grant{repo: "ship-1", epoch: 8},
    %Message.GrantQuery{repo: "ship-1", epoch: 8},
    %Message.Granted{repo: "ship-1", epoch: 8},
    %Message.Cancelled{repo: "ship-1", epoch: 8},
    %Message.Written{repo: "ship-1", ref: "refs/heads/main", sha: @sha, writer: "device-a"}
  ]

  describe "Message" do
    test "every message goes through JSON and back, a pack beside it" do
      for message <- @messages do
        {map, pack} = Message.encode(message)
        json = JSON.encode!(map)
        refute json =~ "PACK"
        assert {:ok, ^message} = json |> JSON.decode!() |> Message.decode(pack)
        assert Message.repo(message) == "ship-1"
      end
    end

    test "the encoding names its type and version" do
      assert Message.encode(%Message.GrantQuery{repo: "ship-1", epoch: 3}) ==
               {%{"type" => "grant?", "v" => 1, "repo" => "ship-1", "epoch" => 3}, nil}

      assert Message.encode(%Message.Claim{repo: "ship-1", have: nil}) ==
               {%{"type" => "claim", "v" => 1, "repo" => "ship-1", "have" => nil}, nil}
    end

    test "a malformed or unknown message is refused" do
      {claim, nil} = Message.encode(%Message.Claim{repo: "ship-1", have: @sha})
      {offer, nil} = Message.encode(%Message.Offer{repo: "ship-1", epoch: 1, fence: @fence})

      {written, nil} =
        Message.encode(%Message.Written{
          repo: "r",
          ref: "refs/heads/main",
          sha: @sha,
          writer: "w"
        })

      assert {:error, :unknown} = Message.decode(%{claim | "type" => "steal"})
      assert {:error, :unknown} = Message.decode(%{claim | "v" => 2})
      assert {:error, :unknown} = Message.decode(Map.delete(claim, "v"))
      assert {:error, {:invalid, "repo"}} = Message.decode(%{claim | "repo" => "../x"})
      assert {:error, {:invalid, "repo"}} = Message.decode(Map.delete(claim, "repo"))
      assert {:error, {:invalid, "have"}} = Message.decode(%{claim | "have" => "HEAD"})
      assert {:error, {:invalid, "pack"}} = Message.decode(claim, "PACK")
      assert {:error, {:invalid, "epoch"}} = Message.decode(%{offer | "epoch" => 0})
      assert {:error, {:invalid, "epoch"}} = Message.decode(%{offer | "epoch" => "1"})
      assert {:error, {:invalid, "fence"}} = Message.decode(Map.delete(offer, "fence"))
      assert {:error, {:invalid, "pack"}} = Message.decode(offer, 12)
      assert {:error, {:invalid, "ref"}} = Message.decode(%{written | "ref" => "main"})
      assert {:error, {:invalid, "ref"}} = Message.decode(%{written | "ref" => "refs/a b"})
      assert {:error, {:invalid, "writer"}} = Message.decode(%{written | "writer" => "a b"})
    end
  end

  describe "Transport.Local" do
    test "a message arrives with its sender's id" do
      {a, service_a} = start_writer!("a")
      {b, service_b} = start_writer!("b")
      Consensus.register_inbox(service_b, "ship-1")

      for message <- @messages, not match?(%Message.Written{}, message) do
        assert :ok = Consensus.send(service_a, b, message)
        assert_receive {Message, ^a, ^message}
      end

      assert Consensus.writer(service_a) == a
      assert Consensus.reachable(service_a) |> Enum.member?(b)
      refute Consensus.reachable(service_a) |> Enum.member?(a)
      assert Local.carries() == :pack
    end

    test "only the inboxes of the message's repository get it" do
      {_a, service_a} = start_writer!("a")
      {b, service_b} = start_writer!("b")
      Consensus.register_inbox(service_b, "ship-2")

      assert :ok = Consensus.send(service_a, b, %Message.Refused{repo: "ship-1"})
      refute_receive {Message, _, _}
    end

    test "a partition drops messages both ways, until reconnected" do
      {a, service_a} = start_writer!("a")
      {b, service_b} = start_writer!("b")
      # Broadcasts reach every Local writer of the BEAM: a repository of
      # this test's own.
      repo = "ship-#{System.unique_integer([:positive])}"
      Consensus.register_inbox(service_a, repo)
      Consensus.register_inbox(service_b, repo)
      claim = %Message.Claim{repo: repo, have: nil}

      :ok = Local.disconnect(a, b)
      assert {:error, :not_connected} = Consensus.send(service_a, b, claim)
      assert {:error, :not_connected} = Consensus.send(service_b, a, claim)
      refute b in Consensus.reachable(service_a)
      :ok = Consensus.broadcast(service_a, repo, claim)
      refute_receive {Message, _, _}

      :ok = Local.reconnect(b, a)
      assert :ok = Consensus.send(service_a, b, claim)
      assert_receive {Message, ^a, ^claim}
      assert b in Consensus.reachable(service_a)
    end

    test "an unknown writer, or itself, is not reachable" do
      {a, service_a} = start_writer!("a")
      claim = %Message.Claim{repo: "ship-1", have: nil}

      assert {:error, :not_connected} = Consensus.send(service_a, "nobody", claim)
      assert {:error, :not_connected} = Consensus.send(service_a, a, claim)
    end

    test "a service without a transport reaches nobody" do
      {_a, service_a} = start_writer!("a", [])
      {b, _service_b} = start_writer!("b")

      assert {:error, :not_connected} =
               Consensus.send(service_a, b, %Message.Refused{repo: "ship-1"})

      assert Consensus.reachable(service_a) == []
      assert :ok = Consensus.broadcast(service_a, "ship-1", %Message.Refused{repo: "ship-1"})
    end

    test "a writer id is registered once" do
      {writer, _service} = start_writer!("a")
      {_other, service} = names("dup")

      assert {:error, _reason} =
               start_supervised(
                 {Consensus, name: service, writer: writer, transports: [{Local, []}]},
                 id: service
               )
    end
  end

  describe "events" do
    test "a subscriber gets its repository's events and no other's" do
      {_a, service} = start_writer!("a")
      :ok = Consensus.subscribe(service, "ship-1")

      events = [
        {:written, "refs/heads/main", @sha, "device-b"},
        {:holder, "device-b", 2},
        {:claimed, "device-b", make_ref()},
        {:claim, :refused},
        {:takeover_possible, "device-b", ~U[2026-12-02 10:00:00Z]},
        {:token_lost, 3},
        {:conflict, "device-b", @sha, ["meta.md"]},
        {:integrated, "device-b", @sha}
      ]

      for event <- events do
        :ok = Consensus.publish(service, "ship-1", event)
        :ok = Consensus.publish(service, "ship-2", event)
        assert_receive {Consensus, "ship-1", ^event}
        refute_receive {Consensus, "ship-2", _}
      end

      :ok = Consensus.unsubscribe(service, "ship-1")
      :ok = Consensus.publish(service, "ship-1", {:token_lost, 4})
      refute_receive {Consensus, _, _}
    end

    test ":all gets every repository's events" do
      {_a, service} = start_writer!("a")
      :ok = Consensus.subscribe(service, :all)

      :ok = Consensus.publish(service, "ship-1", {:token_lost, 1})
      :ok = Consensus.publish(service, "ship-2", {:token_lost, 2})
      assert_receive {Consensus, "ship-1", {:token_lost, 1}}
      assert_receive {Consensus, "ship-2", {:token_lost, 2}}
    end

    test "events are the service's own" do
      {_a, service_a} = start_writer!("a")
      {_b, service_b} = start_writer!("b")
      :ok = Consensus.subscribe(service_a, :all)

      :ok = Consensus.publish(service_b, "ship-1", {:token_lost, 1})
      refute_receive {Consensus, _, _}
    end

    test "a write announced by another writer is published as :written" do
      {a, service_a} = start_writer!("a")
      {_b, service_b} = start_writer!("b")
      repo = "ship-#{System.unique_integer([:positive])}"
      :ok = Consensus.subscribe(service_b, repo)
      written = %Message.Written{repo: repo, ref: "refs/heads/main", sha: @sha, writer: a}

      :ok = Consensus.broadcast(service_a, repo, written)
      assert_receive {Consensus, ^repo, {:written, "refs/heads/main", @sha, ^a}}

      assert {:error, :invalid_sender} = Consensus.deliver(service_b, "a b", written)
    end
  end

  test "the options are checked" do
    {writer, service} = names("opts")

    for opts <- [
          [name: service, repo: Repo, writer: "a b"],
          [name: "service", repo: Repo, writer: writer],
          [repo: Repo, writer: writer],
          [name: service, writer: writer],
          [name: service, repo: Repo, writer: writer, other: 1],
          [name: service, repo: Repo, writer: writer, claim_wait: 0],
          [name: service, repo: Repo, writer: writer, writer_checkout: :worktree],
          [name: service, repo: Repo, writer: writer, release_policy: fn -> :accept end]
        ],
        do: assert_raise(ArgumentError, fn -> Consensus.start_link(opts) end)
  end
end
