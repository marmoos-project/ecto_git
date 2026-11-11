defmodule GitStore.Timestamp do
  @moduledoc """
  A UTC date and time, as `:utc_datetime`, that Ecto can generate: for a
  primary key naming documents by their creation time.

      @primary_key {:at, GitStore.Timestamp, autogenerate: true, truncate: :minute}
      document "logbook" do
        ...
      end

  With `autogenerate: true`, Ecto sets it to the current time on insert,
  unless given, truncated to the `:truncate` option: `:second` (default),
  `:minute`, `:hour` or `:day`. Two documents generated within the same
  truncated time have the same key, so the second insert is a unique
  constraint error.

  A document's file is named after it in the ISO 8601 basic format,
  `20261111T103000Z.md` (see `GitStore.Schema.path/4`).
  """
  use Ecto.ParameterizedType

  @truncates [:second, :minute, :hour, :day]

  @type truncate :: :second | :minute | :hour | :day

  @impl true
  def init(opts) do
    truncate = Keyword.get(opts, :truncate, :second)

    unless truncate in @truncates do
      raise ArgumentError,
            "#{inspect(__MODULE__)} :truncate must be one of #{inspect(@truncates)}, " <>
              "got: #{inspect(truncate)}"
    end

    %{truncate: truncate}
  end

  @impl true
  def type(_params), do: :utc_datetime

  @impl true
  def cast(value, _params), do: Ecto.Type.cast(:utc_datetime, value)

  @impl true
  def load(nil, _loader, _params), do: {:ok, nil}
  def load(value, loader, _params), do: loader.(:utc_datetime, value)

  @impl true
  def dump(nil, _dumper, _params), do: {:ok, nil}
  def dump(value, dumper, _params), do: dumper.(:utc_datetime, value)

  @impl true
  def equal?(a, b, _params), do: Ecto.Type.equal?(:utc_datetime, a, b)

  @impl true
  def autogenerate(%{truncate: truncate}), do: now(truncate)

  @impl true
  def format(%{truncate: truncate}), do: "#GitStore.Timestamp<truncate: #{inspect(truncate)}>"

  @doc """
  The current UTC time, truncated to `truncate`.
  """
  @spec now(truncate()) :: DateTime.t()
  def now(truncate \\ :second) do
    at = DateTime.utc_now() |> DateTime.truncate(:second)

    case truncate do
      :second -> at
      :minute -> %{at | second: 0}
      :hour -> %{at | minute: 0, second: 0}
      :day -> %{at | hour: 0, minute: 0, second: 0}
    end
  end
end
