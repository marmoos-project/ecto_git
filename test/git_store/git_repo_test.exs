defmodule GitStore.GitRepoTest do
  use ExUnit.Case, async: true

  alias GitStore.GitRepo
  alias GitStore.GitRepo.Worker
  alias GitStore.Schema
  alias GitStore.Test.{GitHttpServer, LogEntry, Trip, Voyage}

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "repos")
    start_supervised!({Repo, path: root, flat: true})

    origin = Path.join(dir, "trip.git")
    seed = Path.join(dir, "seed")
    git!(dir, ["init", "-q", "--bare", "-b", "main", origin])
    git!(dir, ["clone", "-q", origin, seed])
    commit!(seed, "meta.md", "---\napi_version: 1\nname: Out\n---\n", "meta")
    git!(seed, ["push", "-q", "origin", "HEAD:main"])

    %{root: root, origin: origin, seed: seed, uri: URI.new!("file://#{origin}")}
  end

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.email=t@t", "-c", "user.name=t" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    out
  end

  defp commit!(dir, file, content, message) do
    File.write!(Path.join(dir, file), content)
    git!(dir, ["add", file])
    git!(dir, ["commit", "-q", "-m", message])
  end

  defp log(dir, ref \\ "HEAD"),
    do: dir |> git!(["log", "--format=%s", ref]) |> String.split("\n", trim: true)

  defp checkout!(uri) do
    {:ok, git_repo} = uri |> GitRepo.init() |> GitRepo.checkout(Repo, Voyage)
    git_repo
  end

  test "init/1 makes the reference the origin remote", %{uri: uri} do
    assert GitRepo.init(uri) == %GitRepo{path: nil, remotes: %{"origin" => uri}, branches: %{}}
  end

  test "prefix/2 is the repo's name and the origin's last segment", %{uri: uri} do
    assert GitRepo.prefix(Voyage, uri) == "voyage-trip"
    assert GitRepo.prefix(Voyage, URI.new!("https://host/a/ship/")) == "voyage-ship"
    assert GitRepo.prefix(Voyage, URI.new!("http://host/repos/1.git")) == "voyage-1"
    assert_raise ArgumentError, ~r/is not a repo/, fn -> GitRepo.prefix(Trip, uri) end
  end

  test "prefix/2 keeps a segment that is already the prefix" do
    # A server naming its repositories by their prefix:
    # the checkout has the prefix it was created with.
    assert GitRepo.prefix(Voyage, URI.new!("https://host/git/voyage-1")) == "voyage-1"
    assert GitRepo.prefix(Voyage, URI.new!("https://host/git/voyage-1.git/")) == "voyage-1"
    # Another layout's name is not this one's prefix.
    assert GitRepo.prefix(Voyage, URI.new!("https://host/git/ship-1")) == "voyage-ship-1"
    # "voyage" alone, or "voyages-1", is an id.
    assert GitRepo.prefix(Voyage, URI.new!("https://host/git/voyage")) == "voyage-voyage"
    assert GitRepo.prefix(Voyage, URI.new!("https://host/git/voyages-1")) == "voyage-voyages-1"
  end

  describe "checkout/4" do
    test "clones into the Ecto repo's root, as <name>-<id>", %{root: root, uri: uri} do
      git_repo = checkout!(uri)

      assert git_repo.path == Path.join(root, "voyage-trip")
      assert git_repo.remotes == %{"origin" => uri}
      assert git_repo.branches == %{"main" => "origin"}

      assert {:ok, %Trip{name: "Out"}} = GitStore.get(Repo, Voyage, :meta, prefix: "voyage-trip")
    end

    test "writes the other remotes", %{root: root, uri: uri} do
      {:ok, git_repo} = uri |> GitRepo.init() |> GitRepo.add_remote("backup", "file:///srv/b")
      {:ok, git_repo} = GitRepo.checkout(git_repo, Repo, Voyage)

      assert git_repo.remotes["backup"] == URI.new!("file:///srv/b")

      assert git!(Path.join(root, "voyage-trip"), ["config", "remote.backup.url"]) ==
               "file:///srv/b\n"
    end

    test "a repository already there is written, not cloned again", %{uri: uri} do
      checkout!(uri)
      {:ok, git_repo} = uri |> GitRepo.init() |> GitRepo.add_remote("backup", "file:///srv/b")

      assert {:ok, %GitRepo{remotes: %{"backup" => _, "origin" => _}}} =
               GitRepo.checkout(git_repo, Repo, Voyage)
    end

    test "errors", %{tmp_dir: dir, uri: uri} do
      assert {:error, _} =
               "file://#{dir}/missing.git"
               |> URI.new!()
               |> GitRepo.init()
               |> GitRepo.checkout(Repo, Voyage)

      assert_raise ArgumentError, ~r/no origin remote/, fn ->
        GitRepo.checkout(%GitRepo{}, Repo, Voyage)
      end

      assert_raise ArgumentError, ~r/is not a repo/, fn ->
        uri |> GitRepo.init() |> GitRepo.checkout(Repo, Trip)
      end
    end
  end

  describe "read/1 and write/1" do
    test "round trip through .git/config", %{uri: uri} do
      git_repo = checkout!(uri)

      changed = %{
        git_repo
        | remotes: %{"origin" => uri, "up" => URI.new!("https://host/up.git")},
          branches: %{"main" => "up"}
      }

      assert :ok = GitRepo.write(changed)
      assert {:ok, ^changed} = GitRepo.read(git_repo.path)
      assert git!(git_repo.path, ["config", "branch.main.merge"]) == "refs/heads/main\n"

      # A remote left out is removed, a changed URL set.
      assert :ok =
               GitRepo.write(%{
                 changed
                 | remotes: %{"origin" => URI.new!("file:///srv/o")},
                   branches: %{}
               })

      assert {:ok, %GitRepo{remotes: remotes}} = GitRepo.read(git_repo.path)
      assert remotes == %{"origin" => URI.new!("file:///srv/o")}
    end

    test "write/1 needs a path, read/1 a repository", %{tmp_dir: dir, uri: uri} do
      assert {:error, :not_checked_out} = uri |> GitRepo.init() |> GitRepo.write()
      assert {:error, _} = GitRepo.read(Path.join(dir, "none"))
    end
  end

  describe "add_remote/3 and del_remote/2" do
    test "without a path, change the struct only", %{uri: uri} do
      git_repo = GitRepo.init(uri)

      assert {:ok, %GitRepo{remotes: %{"up" => %URI{host: "host"}}} = with_up} =
               GitRepo.add_remote(git_repo, "up", URI.new!("https://host/up.git"))

      assert {:error, {:exists, "up"}} = GitRepo.add_remote(with_up, "up", "https://other")
      assert {:ok, ^git_repo} = GitRepo.del_remote(with_up, "up")
      assert {:error, {:not_found, "up"}} = GitRepo.del_remote(git_repo, "up")
    end

    test "once checked out, change .git/config too", %{uri: uri} do
      git_repo = checkout!(uri)

      {:ok, git_repo} = GitRepo.add_remote(git_repo, "up", "https://host/up.git")
      assert git!(git_repo.path, ["config", "remote.up.url"]) == "https://host/up.git\n"
      assert {:ok, ^git_repo} = GitRepo.read(git_repo.path)

      {:ok, git_repo} = GitRepo.del_remote(git_repo, "origin")
      assert git_repo.branches == %{}
      assert {:ok, %GitRepo{remotes: remotes}} = GitRepo.read(git_repo.path)
      assert Map.keys(remotes) == ["up"]
    end
  end

  describe "push/3" do
    test "pushes the current branch to its remote", %{origin: origin, uri: uri} do
      git_repo = checkout!(uri)
      commit!(git_repo.path, "a.md", "a", "a")

      assert :ok = GitRepo.push(git_repo)
      assert log(origin, "main") == ["a", "meta"]
    end

    test "what the Ecto repo commits", %{origin: origin, uri: uri} do
      git_repo = checkout!(uri)

      Repo.insert!(Schema.cast_parent(%LogEntry{message: "Cape"}, :logbook, Voyage),
        prefix: "voyage-trip"
      )

      assert :ok = GitRepo.push(git_repo, "origin")
      assert [_insert, "meta"] = log(origin, "main")
    end

    test "errors", %{uri: uri} do
      assert {:error, :not_checked_out} = uri |> GitRepo.init() |> GitRepo.push()

      git_repo = checkout!(uri)
      assert {:error, {:not_found, "nope"}} = GitRepo.push(git_repo, "nope")

      {:ok, git_repo} = GitRepo.add_remote(git_repo, "gone", "file:///nonexistent/gone.git")
      assert {:error, _} = GitRepo.push(git_repo, "gone")
    end
  end

  describe "pull/3" do
    test "fast-forwards the working tree", %{seed: seed, uri: uri} do
      git_repo = checkout!(uri)
      commit!(seed, "b.md", "b", "b")
      git!(seed, ["push", "-q", "origin", "HEAD:main"])

      assert :ok = GitRepo.pull(git_repo)
      assert File.read!(Path.join(git_repo.path, "b.md")) == "b"
      assert log(git_repo.path) == ["b", "meta"]
      assert git!(git_repo.path, ["status", "--porcelain"]) == ""

      assert :ok = GitRepo.pull(git_repo)
    end

    test "diverged history is an error, the working tree left as it was", %{seed: seed, uri: uri} do
      git_repo = checkout!(uri)
      commit!(git_repo.path, "a.md", "a", "a")
      commit!(seed, "b.md", "b", "b")
      git!(seed, ["push", "-q", "origin", "HEAD:main"])

      assert {:error, :diverged} = GitRepo.pull(git_repo)
      assert log(git_repo.path) == ["a", "meta"]
      refute File.exists?(Path.join(git_repo.path, "b.md"))
      assert git!(git_repo.path, ["status", "--porcelain"]) == ""
    end

    test "errors", %{uri: uri} do
      assert {:error, :not_checked_out} = uri |> GitRepo.init() |> GitRepo.pull()

      git_repo = checkout!(uri)
      git!(git_repo.path, ["checkout", "-q", "-b", "local"])
      assert {:error, {:no_remote, "origin/local"}} = GitRepo.pull(git_repo)

      git!(git_repo.path, ["checkout", "-q", "--detach"])
      assert {:error, :detached} = GitRepo.pull(git_repo)
    end
  end

  describe "checkout/4 where egit has a process already" do
    @timeout 10_000

    # Nothing is wrong with the server: an error here is a checkout that waits
    # for a report that never comes.
    defp checkout(uri, timeout \\ @timeout),
      do: uri |> GitRepo.init() |> GitRepo.checkout(Repo, Voyage, timeout: timeout)

    # A server that holds the first request of a clone.
    defp held(origin) do
      port = GitHttpServer.start(Path.dirname(origin), hold: true)
      URI.new!("http://127.0.0.1:#{port}/trip.git")
    end

    # git asks for the refs once per clone.
    defp clones(acc \\ 0) do
      receive do
        {:git_http, :GET, _path, _headers} -> clones(acc + 1)
      after
        0 -> acc
      end
    end

    defp trip, do: GitStore.get(Repo, Voyage, :meta, prefix: "voyage-trip")

    test "the directory was removed", %{uri: uri} do
      File.rm_rf!(checkout!(uri).path)

      assert {:ok, %GitRepo{branches: %{"main" => "origin"}}} = checkout(uri)
      assert {:ok, %Trip{name: "Out"}} = trip()
    end

    test "the directory was renamed", %{root: root, uri: uri} do
      File.rename!(checkout!(uri).path, Path.join(root, "aside"))

      assert {:ok, _git_repo} = checkout(uri)
      assert {:ok, %Trip{}} = trip()
      assert {:ok, %Trip{}} = GitStore.get(Repo, Voyage, :meta, prefix: "aside")
    end

    test "a checkout timed out, and its clone is running", %{origin: origin} do
      uri = held(origin)
      assert {:error, :timeout} = checkout(uri, 100)

      again = Task.async(fn -> checkout(uri) end)
      refute Task.yield(again, 100)
      GitHttpServer.release()

      assert {:ok, %GitRepo{remotes: %{"origin" => ^uri}}} = Task.await(again)
      assert {:ok, %Trip{name: "Out"}} = trip()
      assert clones() == 1
    end

    test "a checkout timed out, and its directory was removed", %{root: root, origin: origin} do
      uri = held(origin)
      assert {:error, :timeout} = checkout(uri, 100)
      File.rm_rf!(Path.join(root, "voyage-trip"))

      again = Task.async(fn -> checkout(uri) end)
      GitHttpServer.release()

      assert {:ok, _git_repo} = Task.await(again)
      assert {:ok, %Trip{name: "Out"}} = trip()
    end

    test "two at once make one clone", %{origin: origin} do
      uri = held(origin)
      tasks = for _ <- 1..2, do: Task.async(fn -> checkout(uri) end)
      GitHttpServer.release()

      assert [{:ok, git_repo}, {:ok, git_repo}] = Task.await_many(tasks)
      assert clones() == 1
    end

    test "after a failure, the next one clones", %{tmp_dir: dir, origin: origin, uri: uri} do
      away = Path.join(dir, "away.git")
      File.rename!(origin, away)
      assert {:error, {:git, _message}} = checkout(uri)

      File.rename!(away, origin)
      assert {:ok, _git_repo} = checkout(uri)
    end
  end

  describe ":progress" do
    # egit's messages come from its repository process, not through the
    # worker's result: wait for them rather than read the mailbox at once.
    test "checkout/4, pull/3 and push/3 hand it to egit", %{seed: seed, uri: uri} do
      ref = make_ref()
      opts = [progress: {self(), ref}]

      {:ok, git_repo} = uri |> GitRepo.init() |> GitRepo.checkout(Repo, Voyage, opts)
      assert_receive {:egit_progress, ^ref, :fetch, %{total: total}} when total > 0

      commit!(seed, "b.md", "b", "b")
      git!(seed, ["push", "-q", "origin", "HEAD:main"])
      assert :ok = GitRepo.pull(git_repo, nil, opts)
      assert_receive {:egit_progress, ^ref, :fetch, %{total: total}} when total > 0

      commit!(git_repo.path, "c.md", "c", "c")
      assert :ok = GitRepo.push(git_repo, nil, opts)
      assert_receive {:egit_progress, ^ref, :push, %{total: total}} when total > 0
    end

    test "without it, no message", %{seed: seed, uri: uri} do
      git_repo = checkout!(uri)

      commit!(seed, "b.md", "b", "b")
      git!(seed, ["push", "-q", "origin", "HEAD:main"])
      assert :ok = GitRepo.pull(git_repo)

      commit!(git_repo.path, "c.md", "c", "c")
      assert :ok = GitRepo.push(git_repo)

      refute_receive {:egit_progress, _, _, _}, 200
    end
  end

  describe "over HTTP" do
    # The origin, served by git http-backend; its update hook refuses a
    # commit on main whose subject says "forbidden".
    setup %{origin: origin} do
      git!(origin, ["config", "http.receivepack", "true"])
      hook = Path.join([origin, "hooks", "update"])

      File.write!(hook, """
      #!/bin/sh
      if [ "$1" = refs/heads/main ] && git log -1 --format=%s "$3" | grep -q forbidden; then
        echo "main is read-only" >&2
        exit 1
      fi
      """)

      File.chmod!(hook, 0o755)

      port = GitHttpServer.start(Path.dirname(origin))
      %{http: URI.new!("http://127.0.0.1:#{port}/trip.git")}
    end

    @headers ["Authorization: Bearer t0ken"]

    # The headers of every request received so far.
    defp requests(acc \\ []) do
      receive do
        {:git_http, _method, _path, headers} -> requests([headers | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    test "checkout/4, pull/3 and push/3 send the headers", %{http: http, origin: origin} do
      {:ok, git_repo} =
        http |> GitRepo.init() |> GitRepo.checkout(Repo, Voyage, headers: @headers)

      assert :ok = GitRepo.pull(git_repo, nil, headers: @headers)
      commit!(git_repo.path, "a.md", "a", "a")
      assert :ok = GitRepo.push(git_repo, nil, headers: @headers)

      assert log(origin, "main") == ["a", "meta"]
      assert [_ | _] = requests = requests()
      assert Enum.all?(requests, &(&1["authorization"] == "Bearer t0ken"))
    end

    test "without :headers, none is sent", %{http: http} do
      {:ok, _git_repo} = http |> GitRepo.init() |> GitRepo.checkout(Repo, Voyage)
      assert Enum.all?(requests(), &(not Map.has_key?(&1, "authorization")))
    end

    test "a push the server refuses: each ref, its reason, the remote lines",
         %{http: http, origin: origin} do
      {:ok, git_repo} = http |> GitRepo.init() |> GitRepo.checkout(Repo, Voyage)
      commit!(git_repo.path, "a.md", "a", "forbidden")

      assert {:error, {:rejected, [{"refs/heads/main", "hook declined"}], messages}} =
               GitRepo.push(git_repo)

      assert "main is read-only" in messages
      assert log(origin, "main") == ["meta"]
    end
  end

  describe "Worker" do
    test "start/2 and await/2" do
      ref = Worker.start(fn -> :done end)
      assert Worker.await(ref, 1_000) == :done
      assert Worker.await(make_ref(), 0) == {:error, :timeout}
    end

    test "run/2 stops a task past its timeout" do
      parent = self()

      assert {:error, :timeout} =
               Worker.run(fn -> send(parent, {:task, self()}) && Process.sleep(:infinity) end, 50)

      assert_received {:task, pid}
      refute Process.alive?(pid)
      refute_received {Worker, _, _}
    end

    test "a raise is an error result" do
      assert {:error, {:exit, message}} = Worker.run(fn -> raise "boom" end, 1_000)
      assert message =~ "boom"
    end
  end
end
