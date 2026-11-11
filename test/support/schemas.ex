defmodule GitStore.Test.Trip do
  @moduledoc """
  The singleton document of a `GitStore.Test.Voyage` repository, `meta.md`:
  a fixture for the tests.
  """
  use GitStore.Schema

  @primary_key :singleton

  document "meta" do
    field(:name, :string)
    body(:description)
  end
end

defmodule GitStore.Test.LogEntry do
  @moduledoc """
  A document with a UUID `:id`, a body and timestamps, in the `logbook`
  collection of a `GitStore.Test.Voyage`: a fixture for the tests.
  """
  use GitStore.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  document "logbook" do
    body(:message)
    timestamps()
  end
end

defmodule GitStore.Test.Voyage do
  @moduledoc """
  A repository: its `meta.md` and its logbook. A fixture for the tests.
  """
  use GitStore.Schema

  repo "voyage" do
    document(:meta, GitStore.Test.Trip)
    collection(:logbook, GitStore.Test.LogEntry)
  end
end
