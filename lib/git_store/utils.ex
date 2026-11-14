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

  # See GitStore.Schema.validate_safe_path/1.
  @doc false
  def safe_dir(path) when is_binary(path) do
    with false <- ".." in Path.split(path),
         {:ok, rel} when rel not in ["", "."] <- Path.safe_relative(path),
         false <- Enum.any?(Path.split(rel), &(String.downcase(&1) == ".git")) do
      {:ok, rel}
    else
      _ -> {:error, :unsafe_path}
    end
  end

  def safe_dir(_path), do: {:error, :unsafe_path}
end
