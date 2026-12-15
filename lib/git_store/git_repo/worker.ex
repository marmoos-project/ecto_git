defmodule GitStore.GitRepo.Worker do
  @moduledoc false
  # Runs `GitStore.GitRepo`'s git operations, each in a task of its own,
  # supervised by this `Task.Supervisor` (started by `GitStore.Application`).
  #
  # `start/2` launches a function and returns a reference at once; the task
  # sends its result to the launcher as `{GitStore.GitRepo.Worker, ref,
  # result}`. `await/2` waits for it, and stops the task on timeout.
  #
  # egit's network operations are asynchronous and report to the process that
  # asked: run in a task, `network/3` waits for that report, so the launcher's
  # mailbox only ever gets the one result message.

  alias GitStore.Adapter.GitDir

  @type result :: term()

  @doc false
  def child_spec(_opts) do
    Supervisor.child_spec({Task.Supervisor, name: __MODULE__}, id: __MODULE__)
  end

  @doc """
  Runs `fun` in a task. Its result, or `{:error, {:exit, message}}` if it
  raises or exits, goes to `launcher` as `{GitStore.GitRepo.Worker, ref,
  result}`.
  """
  @spec start((-> result()), pid()) :: reference()
  def start(fun, launcher \\ self()) when is_function(fun, 0) do
    {_pid, ref} = launch(fun, launcher)
    ref
  end

  @doc """
  Waits for the result of `start/2`'s `ref`, at most `timeout` ms:
  `{:error, :timeout}` then.
  """
  @spec await(reference(), timeout()) :: result() | {:error, :timeout}
  def await(ref, timeout) do
    receive do
      {__MODULE__, ^ref, result} -> result
    after
      timeout -> {:error, :timeout}
    end
  end

  @doc """
  Runs `fun` in a task, and waits for its result, at most `timeout` ms: the
  task is then stopped, and the result is `{:error, :timeout}`. A git operation
  that egit has started goes on, in egit's process.
  """
  @spec run((-> result()), timeout()) :: result() | {:error, :timeout}
  def run(fun, timeout) do
    {pid, ref} = launch(fun, self())

    case await(ref, timeout) do
      {:error, :timeout} ->
        Task.Supervisor.terminate_child(__MODULE__, pid)

        # Sent while it was being stopped.
        receive do
          {__MODULE__, ^ref, _result} -> :ok
        after
          0 -> :ok
        end

        {:error, :timeout}

      result ->
        result
    end
  end

  defp launch(fun, launcher) do
    ref = make_ref()

    {:ok, pid} =
      Task.Supervisor.start_child(__MODULE__, fn ->
        send(launcher, {__MODULE__, ref, safely(fun)})
      end)

    {pid, ref}
  end

  defp safely(fun) do
    fun.()
  catch
    kind, reason -> {:error, {:exit, Exception.format_banner(kind, reason)}}
  end

  @doc """
  In a task: runs egit's network operation `op` (`Egit.fetch/3`,
  `Egit.push/4`...) with `args`, and waits for egit's report on `repo`:
  `:ok` or `{:error, reason}`. egit's `:deferred` (the host was unreachable
  in the background: egit runs it again later, reporting to nobody) is
  `{:error, :deferred}`.
  """
  @spec network(Egit.repo(), atom(), list()) :: :ok | {:error, term()}
  def network(repo, op, args) do
    :ok = apply(Egit, op, [repo | args])
    report(repo, op)
  end

  @doc """
  In a task: clones `url` into `path` with `Egit.clone/3`, and waits for
  egit's report: `:ok` or `{:error, reason}`.

  `{:error, :already_open}` when egit had a process for `path`: it returns that
  one, clones nothing, and reports nothing.
  """
  @spec clone(String.t(), Path.t(), map()) :: :ok | {:error, term()}
  def clone(url, path, opts) do
    with {:ok, repo} <- Egit.clone(url, path, opts) do
      # The report, if there is one, is sent before the answer to this.
      GitDir.wait(repo)
      report(repo, :clone, 0)
    end
  end

  defp report(repo, op, timeout \\ :infinity) do
    receive do
      {:egit, ^repo, {^op, :ok}} -> :ok
      {:egit, ^repo, {^op, :deferred}} -> {:error, :deferred}
      {:egit, ^repo, {^op, {:error, reason}}} -> {:error, reason}
    after
      timeout -> {:error, :already_open}
    end
  end
end
