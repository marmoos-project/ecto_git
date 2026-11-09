defmodule GitStore.Test.Trip do
  @moduledoc """
  A root document, `meta.md`, holding a logbook: a fixture for the tests.
  """
  use GitStore.Schema

  @primary_key {:path, "meta"}

  schema "/" do
    field(:name, :string)
    body(:description)

    has_many(:logbook, GitStore.Test.LogEntry, layout: :dir)
  end
end

defmodule GitStore.Test.LogEntry do
  @moduledoc """
  A document with a generated `:path`, a body and timestamps, in the
  `logbook/` of a `GitStore.Test.Trip`: a fixture for the tests.
  """
  use GitStore.Schema

  schema "logbook" do
    belongs_to(:trip, GitStore.Test.Trip, layout: :dir)

    body(:message)
    timestamps()
  end
end
