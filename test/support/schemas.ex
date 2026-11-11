defmodule GitStore.Test.Trip do
  @moduledoc """
  A root document, `meta.md`, holding a logbook: a fixture for the tests.
  """
  use GitStore.Schema

  @primary_key {:path, "meta"}

  document "/" do
    field(:name, :string)
    body(:description)

    collection(:logbook, GitStore.Test.LogEntry)
  end
end

defmodule GitStore.Test.LogEntry do
  @moduledoc """
  A document with a generated `:path`, a body and timestamps, in the
  `logbook` collection of a `GitStore.Test.Trip`: a fixture for the tests.
  """
  use GitStore.Schema

  document "logbook" do
    body(:message)
    timestamps()
  end
end
