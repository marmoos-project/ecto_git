defmodule GitStore.MixProject do
  use Mix.Project

  def project do
    [
      app: :git_store,
      version: "0.1.2",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps()
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      mod: {GitStore.Application, []},
      extra_applications: [:logger]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:ecto, "~> 3.14"},
      # Pinned to a commit of egit's `mob` branch, so that a tag of git_store
      # fixes the libgit2 it was tested with (docs/releases.md). Consumers
      # override egit with the same commit.
      {:egit, github: "marmoos-project/egit", ref: "66bb74796aa7f6a9f294445912d306420e1a6fc2"},
      {:yaml_elixir, "~> 2.12"},
      {:ymlr, "~> 5.1"},
      {:mime, "~> 2.0"},
      # The default LFS transfer (GitStore.LFS.Transfer.Req): optional, an app
      # may give its own.
      {:req, "~> 0.5", optional: true},
      {:stream_data, "~> 1.2", only: :test},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end
end
