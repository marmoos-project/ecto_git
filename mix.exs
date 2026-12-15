defmodule GitStore.MixProject do
  use Mix.Project

  @version "0.1.5"
  @source_url "https://github.com/marmoos-project/ecto_git"

  def project do
    [
      app: :git_store,
      version: @version,
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      name: "ecto_git",
      description:
        "An Ecto adapter that stores each record as a Markdown or YAML file " <>
          "in a git repository, and each write as a commit",
      source_url: @source_url,
      package: package(),
      docs: docs()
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
      # fixes the libgit2 it was tested with (RELEASING.md). Consumers
      # override egit with the same commit.
      {:egit, github: "marmoos-project/egit", ref: "79f67d8"},
      {:yaml_elixir, "~> 2.12"},
      {:ymlr, "~> 5.1"},
      {:mime, "~> 2.0"},
      # The default LFS transfer (GitStore.LFS.Transfer.Req): optional, an app
      # may give its own.
      {:req, "~> 0.5", optional: true},
      {:stream_data, "~> 1.2", only: :test},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end

  # `git_store` is another package on Hex.
  defp package do
    [
      name: "ecto_git",
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => @source_url <> "/blob/master/CHANGELOG.md"
      },
      files: ~w(lib guides .formatter.exs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: [
        "README.md",
        "guides/getting-started.md",
        "guides/repository-layout.md",
        "guides/formats.md",
        "guides/several-repositories.md",
        "guides/transactions-and-moves.md",
        "guides/photos-and-large-files.md",
        "guides/syncing-two-devices.md",
        "CHANGELOG.md",
        "LICENSE"
      ],
      groups_for_extras: [Guides: ~r"^guides/"],
      groups_for_modules: [
        Schemas: [
          GitStore.Schema,
          GitStore.Schema.Document,
          GitStore.Schema.Repo,
          GitStore.Schema.Collection,
          GitStore.Reference,
          GitStore.Timestamp
        ],
        Medias: [
          GitStore.Media,
          GitStore.LFS,
          GitStore.LFS.Pointer,
          GitStore.LFS.Transfer,
          GitStore.LFS.Transfer.Req
        ],
        Sync: [GitStore.GitRepo],
        Codecs: [
          GitStore.Codec,
          GitStore.Codec.Markdown,
          GitStore.Codec.Yaml,
          GitStore.Codec.FrontMatter
        ]
      ]
    ]
  end
end
