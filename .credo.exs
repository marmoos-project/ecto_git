# Credo, strict: run `mix credo`.

%{
  configs: [
    %{
      name: "default",
      files: %{
        included: ["lib/", "test/"],
        excluded: [~r"/_build/", ~r"/deps/"]
      },
      strict: true,
      checks: %{
        disabled: [
          # Pipes with a single function call are fine in this codebase.
          {Credo.Check.Readability.SinglePipe, []}
        ],
        extra: [
          {Credo.Check.Refactor.Nesting, max_nesting: 3}
        ]
      }
    }
  ]
}
