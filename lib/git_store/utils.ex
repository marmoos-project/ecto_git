defmodule GitStore.Utils do
  @moduledoc false

  @doc false
  def page(names, %{order: order, offset: offset, limit: limit}) do
    names
    |> Enum.sort(order)
    |> Enum.drop(offset)
    |> then(&if(limit, do: Enum.take(&1, limit), else: &1))
  end

  @doc false
  def adapter_meta(repo) do
    Ecto.Adapter.lookup_meta(repo.get_dynamic_repo())
  end

  @doc false
  def safe_relative(path) do
    case Path.safe_relative(path) do
      {:ok, rel} -> {:ok, rel}
      :error -> {:error, :unsafe_path}
    end
  end

  # A path from a primary key must not leave the repository through a `..`.
  @doc false
  def inside(root, path) do
    rel = Path.relative_to(path, root)

    case ".." in Path.split(path) or Path.safe_relative(rel) do
      {:ok, ^rel} -> {:ok, rel}
      _ -> {:error, :unsafe_path}
    end
  end
end
