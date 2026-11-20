defmodule GitStore.Schema.Repo do
  @moduledoc """
  Declares the layout of a git repository: its singleton documents and its
  collections. See [Repositories](GitStore.Schema.html#module-repositories).
  """
  alias GitStore.Schema

  @doc """
  Defines the layout of a repository: see
  [Repositories](GitStore.Schema.html#module-repositories).
  """
  defmacro repo(name, do: block) do
    quote do
      @before_compile unquote(__MODULE__)

      unquote(__MODULE__).__repo__!(__MODULE__, unquote(name))
      @__git_in_repo__ true
      unquote(block)
      @__git_in_repo__ false
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    {:repo, name} = Module.get_attribute(env.module, :__git_schema__)

    quote do
      @doc false
      def __git_schema__(:type), do: :repo
      def __git_schema__(:name), do: unquote(name)
      def __git_schema__(:documents), do: Map.new(@__git_documents__)
      def __git_schema__(:collections), do: Map.new(@__git_collections__)
      def __git_schema__(:collection_dirs), do: Map.new(@__git_collection_dirs__)
      def __git_schema__(:lfs_thresholds), do: Map.new(@__git_lfs_thresholds__)
      def __git_schema__(:singleton), do: false
    end
  end

  @doc false
  def __repo__!(module, name) do
    unless is_binary(name) and name != "",
      do: raise(ArgumentError, "repo/2 needs a name, got: #{inspect(name)}")

    Schema.__define__!(module, :repo, name)
  end

  @doc false
  def __document__!(module, name, schema) do
    unless Module.get_attribute(module, :__git_in_repo__),
      do: raise(ArgumentError, "document(name, schema) must be called in a repo/2 block")

    Schema.__declare__!(module, :__git_documents__, "document/2", name, schema)
  end
end
