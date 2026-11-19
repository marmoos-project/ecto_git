defmodule GitStore.AdapterTest do
  use ExUnit.Case, async: true

  alias GitStore.Adapter
  alias GitStore.Codec.FrontMatter

  defmodule Repo do
    use Ecto.Repo, otp_app: :git_store, adapter: GitStore.Adapter
  end

  defmodule Item do
    use Ecto.Schema

    embedded_schema do
      field(:at, :utc_datetime)
    end
  end

  defmodule Thing do
    use Ecto.Schema

    @primary_key {:id, :binary_id, autogenerate: true}
    schema "things" do
      field(:string, :string)
      field(:integer, :integer)
      field(:float, :float)
      field(:boolean, :boolean)
      field(:decimal, :decimal)
      field(:binary, :binary)
      field(:utc_datetime, :utc_datetime)
      field(:utc_datetime_usec, :utc_datetime_usec)
      field(:naive_datetime, :naive_datetime)
      field(:naive_datetime_usec, :naive_datetime_usec)
      field(:date, :date)
      field(:time, :time)
      field(:time_usec, :time_usec)
      field(:dates, {:array, :date})
      field(:map, {:map, :decimal})
      field(:enum, Ecto.Enum, values: [:sail, :motor])

      embeds_one(:item, Item)
      embeds_many(:items, Item)
    end
  end

  # What Repo.insert hands the adapter, written and read back the way the
  # adapter stores it.
  defp round_trip(struct) do
    %schema{} = struct

    {:ok, matter, nil} =
      for field <- schema.__schema__(:fields), into: %{} do
        type = schema.__schema__(:type, field)
        {:ok, value} = Ecto.Type.adapter_dump(Adapter, type, Map.fetch!(struct, field))
        {field, value}
      end
      |> FrontMatter.encode()
      |> FrontMatter.decode()

    Repo.load(schema, matter)
  end

  test "values survive a dump, YAML and load" do
    thing = %Thing{
      id: Ecto.UUID.generate(),
      string: "123",
      integer: 3,
      float: 1.5,
      boolean: true,
      decimal: Decimal.new("1.50"),
      binary: <<0, 10, 9>>,
      utc_datetime: ~U[2026-10-26 08:00:00Z],
      utc_datetime_usec: ~U[2026-10-26 08:00:00.123456Z],
      naive_datetime: ~N[2026-10-26 08:00:00],
      naive_datetime_usec: ~N[2026-10-26 08:00:00.123456],
      date: ~D[2026-10-26],
      time: ~T[08:00:00],
      time_usec: ~T[08:00:00.123456],
      dates: [~D[2026-10-26], ~D[2026-10-27]],
      map: %{"fuel" => Decimal.new("12.5")},
      enum: :sail,
      item: %Item{id: Ecto.UUID.generate(), at: ~U[2026-10-26 08:00:00Z]},
      items: [%Item{id: Ecto.UUID.generate(), at: ~U[2026-10-27 08:00:00Z]}]
    }

    loaded = round_trip(thing)

    for field <- Thing.__schema__(:fields) do
      assert Map.fetch!(loaded, field) == Map.fetch!(thing, field), "field #{field}"
    end
  end

  test "nil values are left out and load back as nil" do
    loaded = round_trip(%Thing{id: Ecto.UUID.generate()})
    assert %Thing{decimal: nil, utc_datetime: nil, items: []} = loaded
  end

  test "a binary that is not UTF-8 is refused" do
    assert :error = Ecto.Type.adapter_dump(Adapter, :binary, <<0, 255>>)
  end

  test "an invalid stored value does not load" do
    assert_raise ArgumentError, ~r/cannot load `"yesterday"` as type :date/, fn ->
      Repo.load(Thing, %{"date" => "yesterday"})
    end
  end
end
