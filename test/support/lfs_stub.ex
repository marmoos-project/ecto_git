defmodule GitStore.Test.LFSStub do
  @moduledoc """
  A `GitStore.LFS.Transfer` for the tests: a server in an `Agent`, given as
  the transfer's config, `lfs_transfer: {GitStore.Test.LFSStub, agent}`.
  It records the uploads, and can fail them or corrupt the downloads.
  """
  @behaviour GitStore.LFS.Transfer

  @doc "A stub server holding `objects` (`%{oid => content}`)."
  def start(objects \\ %{}) do
    {:ok, agent} =
      Agent.start_link(fn ->
        %{objects: objects, uploads: [], batches: [], fail_upload: false, corrupt: false}
      end)

    agent
  end

  def set(agent, key, value), do: Agent.update(agent, &Map.put(&1, key, value))
  def get(agent, key), do: Agent.get(agent, &Map.fetch!(&1, key))

  @impl GitStore.LFS.Transfer
  def batch(agent, url, operation, objects, headers) do
    Agent.update(agent, &%{&1 | batches: [{url, operation, objects, headers} | &1.batches]})
    stored = get(agent, :objects)

    {:ok,
     Enum.map(objects, fn %{oid: oid, size: size} ->
       object = %{"oid" => oid, "size" => size}

       case {operation, Map.has_key?(stored, oid)} do
         {:upload, true} ->
           object

         {:upload, false} ->
           Map.put(object, "actions", %{"upload" => %{"href" => "stub://" <> oid}})

         {:download, true} ->
           Map.put(object, "actions", %{"download" => %{"href" => "stub://" <> oid}})

         {:download, false} ->
           Map.put(object, "error", %{"code" => 404, "message" => "missing"})
       end
     end)}
  end

  @impl GitStore.LFS.Transfer
  def upload(agent, %{"href" => "stub://" <> oid}, source) do
    if get(agent, :fail_upload) do
      {:error, :boom}
    else
      content = File.read!(source)

      Agent.update(agent, fn state ->
        %{state | objects: Map.put(state.objects, oid, content), uploads: [oid | state.uploads]}
      end)
    end
  end

  @impl GitStore.LFS.Transfer
  def download(agent, %{"href" => "stub://" <> oid}, dest) do
    content = Map.fetch!(get(agent, :objects), oid)
    content = if get(agent, :corrupt), do: "x" <> content, else: content
    File.write!(dest, content)
  end
end
