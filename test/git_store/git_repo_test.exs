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
    # A server naming its repositories by their prefix (marmoos_backend):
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
               Worker.run(
                 fn ->
                   send(parent, {:task, self()})
                   Process.sleep(:infinity)
                 end,
                 50
               )

      assert_received {:task, pid}
      refute Process.alive?(pid)
      refute_received {Worker, _, _}
    end

    test "a raise is an error result" do
      assert {:error, {:exit, message}} = Worker.run(fn -> raise "boom" end, 1_000)
      assert message =~ "boom"
    end
  end

  describe "trailers/1 and with_trailers/2" do
    test "read the last paragraph's Key: value lines" do
      assert GitRepo.trailers("a\n\nb\n\nGitStore-Epoch: 3\nGitStore-Writer: w\n") ==
               [{"GitStore-Epoch", "3"}, {"GitStore-Writer", "w"}]

      # A subject alone, or a paragraph with another line, is no trailer.
      assert GitRepo.trailers("Fix: something\n") == []
      assert GitRepo.trailers("a\n\nGitStore-Epoch: 3\nnot a trailer\n") == []
      assert GitRepo.trailers("") == []
    end

    test "add after the trailers, or in a paragraph of their own" do
      assert GitRepo.with_trailers("a\n", []) == "a\n"
      assert GitRepo.with_trailers("a", [{"K", "v"}]) == "a\n\nK: v\n"
      assert GitRepo.with_trailers("a\n\nK: v\n", [{"L", "w"}]) == "a\n\nK: v\nL: w\n"

      assert GitRepo.trailers(GitRepo.with_trailers("a\n", [{"K", "v"}, {"K", "w"}])) ==
               [{"K", "v"}, {"K", "w"}]
    end
  end

  describe "config, empty commits and log" do
    setup %{tmp_dir: dir, origin: origin} do
      %{git_repo: clone!(dir, origin, "holder")}
    end

    test "a config key is read, written and deleted", %{git_repo: git_repo} do
      key = "gitstore.consensus.holder"
      assert {:ok, nil} = GitRepo.get_config(git_repo, key)
      assert :ok = GitRepo.delete_config(git_repo, key)
      assert :ok = GitRepo.put_config(git_repo, key, "device-a")
      assert {:ok, "device-a"} = GitRepo.get_config(git_repo, key)
      assert git!(git_repo.path, ["config", "--get", key]) == "device-a\n"
      assert :ok = GitRepo.delete_config(git_repo, key)
      assert {:ok, nil} = GitRepo.get_config(git_repo, key)
      assert {:error, :not_checked_out} = GitRepo.get_config(%GitRepo{}, key)
    end

    test "commit_empty/3 commits a message alone", %{git_repo: %{path: path} = git_repo} do
      parent = sha!(path)
      assert {:ok, sha} = GitRepo.commit_empty(git_repo, "consensus: token to b\n")
      assert sha == sha!(path)
      assert sha!(path, "HEAD~1") == parent
      assert sha!(path, "HEAD^{tree}") == sha!(path, "HEAD~1^{tree}")
      assert format!(path, "%an <%ae>") == "Holder <holder@example.invalid>"

      assert {:ok, _sha} = GitRepo.commit_empty(git_repo, "again", author: {"A", "a@x.invalid"})
      assert format!(path, "%an <%ae> %cn") == "A <a@x.invalid> A"
      assert clean?(path)
    end

    test "log/2 streams commits and messages, newest first", %{git_repo: %{path: path} = git_repo} do
      {:ok, second} = GitRepo.commit_empty(git_repo, "second\n")
      first = sha!(path, "HEAD~1")

      assert {:ok, log} = GitRepo.log(git_repo, "HEAD")
      assert [{^second, "second\n"}, {^first, "meta\n"}] = Enum.to_list(log)
      assert {:ok, log} = GitRepo.log(git_repo, first)
      assert [{^first, _}] = Enum.to_list(log)
      assert {:error, {:not_found, "nope"}} = GitRepo.log(git_repo, "nope")
    end

    test "log/2 of an unborn branch is empty", %{tmp_dir: dir} do
      path = Path.join(dir, "empty")
      git!(dir, ["init", "-q", "-b", "main", path])

      assert {:ok, []} = GitRepo.log(%GitRepo{path: path}, "HEAD")
      assert {:ok, []} = GitRepo.log(%GitRepo{path: path}, "main")
      assert {:error, {:not_found, "other"}} = GitRepo.log(%GitRepo{path: path}, "other")
    end
  end

  describe "branches, cherry-picks and packs" do
    # Two writers' clones of origin, each with its own signature.
    setup %{tmp_dir: dir, origin: origin} do
      %{writer: clone!(dir, origin, "writer"), holder: clone!(dir, origin, "holder")}
    end

    defp clone!(dir, origin, name) do
      path = Path.join(dir, name)
      git!(dir, ["clone", "-q", origin, path])
      git!(path, ["config", "user.name", String.capitalize(name)])
      git!(path, ["config", "user.email", "#{name}@example.invalid"])
      {:ok, git_repo} = GitRepo.read(path)
      git_repo
    end

    # A commit by the repository's own signature, its author date in the past.
    defp commit_as!(%GitRepo{path: path}, file, content, message) do
      File.write!(Path.join(path, file), content)
      {_out, 0} = System.cmd("git", ["add", file], cd: path)

      {_out, 0} =
        System.cmd("git", ["commit", "-q", "-m", message],
          cd: path,
          env: [{"GIT_AUTHOR_DATE", "1700000000 +0200"}]
        )

      sha!(path)
    end

    defp sha!(path, rev \\ "HEAD"), do: path |> git!(["rev-parse", rev]) |> String.trim()

    defp format!(path, format, rev \\ "HEAD"),
      do: path |> git!(["log", "-1", "--format=#{format}", rev]) |> String.trim()

    defp clean?(path), do: git!(path, ["status", "--porcelain"]) == ""

    # writer's commit reaches holder as a pack, kept as a peer ref.
    defp send!(writer, holder, sha, file) do
      assert {:ok, %{objects: n}} = GitRepo.pack(writer, {sha!(holder.path), sha}, file)
      ref = "refs/remotes/peer/writer/main"
      assert {:ok, %{objects: ^n}} = GitRepo.unpack(holder, file, {ref, sha})
      ref
    end

    test "a commit reaches another clone through pack/3 and unpack/3 alone",
         %{tmp_dir: dir, writer: writer, holder: holder} do
      for %{path: path} <- [writer, holder], do: git!(path, ["remote", "remove", "origin"])
      head = sha!(holder.path)
      sha = commit_as!(writer, "log.md", "log\n", "log")

      ref = send!(writer, holder, sha, Path.join(dir, "sent.pack"))

      assert sha!(holder.path, ref) == sha
      assert format!(holder.path, "%s", ref) == "log"
      assert sha!(holder.path) == head
      assert clean?(holder.path)

      # Sent again, the ref is replaced, not refused.
      assert {:ok, _} = GitRepo.unpack(holder, Path.join(dir, "sent.pack"), {ref, sha})
    end

    test "a corrupt pack is an error, and sets no ref", %{tmp_dir: dir, holder: holder} do
      file = Path.join(dir, "bad.pack")
      File.write!(file, "PACK garbage")
      ref = "refs/remotes/peer/writer/main"

      assert {:error, {:git, _}} = GitRepo.unpack(holder, file, {ref, sha!(holder.path)})
      assert {"", 1} = System.cmd("git", ["rev-parse", "-q", "--verify", ref], cd: holder.path)
    end

    test "a cherry-pick keeps its author and gets its trailers",
         %{tmp_dir: dir, writer: writer, holder: holder} do
      sha = commit_as!(writer, "log.md", "log\n", "log\n\nGitStore-Writer: w\n")
      send!(writer, holder, sha, Path.join(dir, "sent.pack"))

      assert {:ok, new} = GitRepo.cherry_pick(holder, sha, [{"GitStore-Integrated", "w/#{sha}"}])
      assert new == sha!(holder.path)

      assert format!(holder.path, "%an|%ae|%at|%ai|%cn") ==
               "Writer|writer@example.invalid|1700000000|2023-11-15 00:13:20 +0200|Holder"

      assert GitRepo.trailers(format!(holder.path, "%B")) ==
               [{"GitStore-Writer", "w"}, {"GitStore-Integrated", "w/#{sha}"}]

      assert clean?(holder.path)
      # Picked again, it changes nothing.
      assert {:ok, nil} = GitRepo.cherry_pick(holder, sha)
    end

    test "a conflicting cherry-pick reports its paths and changes nothing",
         %{tmp_dir: dir, writer: writer, holder: holder} do
      head = commit_as!(holder, "meta.md", "holder\n", "holder's meta")
      File.write!(Path.join(writer.path, "new.md"), "new\n")
      git!(writer.path, ["add", "new.md"])
      sha = commit_as!(writer, "meta.md", "writer\n", "writer's meta")
      send!(writer, holder, sha, Path.join(dir, "sent.pack"))

      assert {:error, {:conflict, ["meta.md"]}} = GitRepo.cherry_pick(holder, sha)
      assert sha!(holder.path) == head
      assert clean?(holder.path)
      refute File.exists?(Path.join(holder.path, "new.md"))
      refute File.exists?(Path.join([holder.path, ".git", "CHERRY_PICK_HEAD"]))

      # The next one is not refused.
      other = commit_as!(writer, "other.md", "o\n", "other")
      send!(writer, holder, other, Path.join(dir, "other.pack"))
      assert {:ok, _} = GitRepo.cherry_pick(holder, other)
    end

    test "a writer branch is created, rebuilt on a moved main dropping an integrated commit, " <>
           "and force-pushed",
         %{origin: origin, seed: seed, writer: writer} do
      main = sha!(writer.path)
      assert :ok = GitRepo.create_branch(writer, "writer/w", "main")
      assert {:error, {:exists, "writer/w"}} = GitRepo.create_branch(writer, "writer/w", "main")
      assert {:ok, "main"} = GitRepo.current_branch(writer.path)

      assert :ok = GitRepo.checkout_branch(writer, "writer/w")
      assert {:ok, "writer/w"} = GitRepo.current_branch(writer.path)
      integrated = commit_as!(writer, "a.md", "a\n", "a")
      kept = commit_as!(writer, "b.md", "b\n", "b")
      assert :ok = GitRepo.push_branch(writer, "writer/w")
      assert sha!(origin, "writer/w") == kept

      # The holder integrates the first one and moves main on.
      git!(seed, ["fetch", "-q", "origin"])
      git!(seed, ["cherry-pick", integrated])
      commit!(seed, "c.md", "c\n", "c")
      git!(seed, ["push", "-q", "origin", "HEAD:main"])
      moved = sha!(seed)

      assert {:ok, ^moved} = GitRepo.fetch_ref(writer, nil, "main")
      assert {:ok, tip} = GitRepo.rebuild(writer, "origin/main", &(&1 == integrated))
      assert tip == sha!(writer.path)
      assert log(writer.path) == ["b", "c", "a", "meta"]
      assert sha!(writer.path, "HEAD~1") == moved
      assert format!(writer.path, "%an|%at") == "Writer|1700000000"
      assert {:ok, "writer/w"} = GitRepo.current_branch(writer.path)
      assert clean?(writer.path)
      assert main != moved

      # Not a fast-forward: refused, unless forced.
      assert {:error, {:git, message}} = GitRepo.push_branch(writer, "writer/w")
      assert message =~ "non-fastforward"
      assert :ok = GitRepo.push_branch(writer, "writer/w", nil, force: true)
      assert sha!(origin, "writer/w") == tip
      assert {:ok, ^tip} = GitRepo.fetch_ref(writer, nil, "writer/w")
      refute kept == tip
    end

    test "a rebuild stops at the first conflict, the branch left as it was",
         %{seed: seed, writer: writer} do
      :ok = GitRepo.create_branch(writer, "writer/w", "main")
      :ok = GitRepo.checkout_branch(writer, "writer/w")
      first = commit_as!(writer, "a.md", "a\n", "a")
      conflicting = commit_as!(writer, "meta.md", "writer\n", "meta by writer")
      last = commit_as!(writer, "b.md", "b\n", "b")

      commit!(seed, "meta.md", "seed\n", "meta by seed")
      git!(seed, ["push", "-q", "origin", "HEAD:main"])
      {:ok, _} = GitRepo.fetch_ref(writer, nil, "main")

      assert {:error, {:conflict, ^conflicting, ["meta.md"], [^conflicting, ^last]}} =
               GitRepo.rebuild(writer, "origin/main", fn _sha -> false end)

      assert sha!(writer.path) == last
      assert sha!(writer.path, "HEAD~2") == first
      assert clean?(writer.path)
    end

    test "errors", %{tmp_dir: dir, uri: uri, writer: writer} do
      not_out = GitRepo.init(uri)
      assert {:error, :not_checked_out} = GitRepo.create_branch(not_out, "x", "main")
      assert {:error, :not_checked_out} = GitRepo.checkout_branch(not_out, "x")
      assert {:error, :not_checked_out} = GitRepo.push_branch(not_out, "x")
      assert {:error, :not_checked_out} = GitRepo.fetch_ref(not_out, nil, "x")
      assert {:error, :not_checked_out} = GitRepo.pack(not_out, {nil, "main"}, "p")
      assert {:error, :not_checked_out} = GitRepo.unpack(not_out, "p", {"refs/x", "y"})

      assert {:error, {:not_found, "nope"}} = GitRepo.create_branch(writer, "x", "nope")
      assert {:error, {:not_found, "nope"}} = GitRepo.checkout_branch(writer, "nope")
      assert {:error, {:not_found, "nope"}} = GitRepo.push_branch(writer, "nope")
      assert {:error, {:no_remote, "origin/nope"}} = GitRepo.fetch_ref(writer, nil, "nope")
      assert {:error, {:not_found, _}} = GitRepo.cherry_pick(writer, String.duplicate("1", 40))

      # Everything up to main, with no have.
      assert {:ok, %{objects: 3}} =
               GitRepo.pack(writer, {nil, "main"}, Path.join(dir, "all.pack"))
    end
  end
end
