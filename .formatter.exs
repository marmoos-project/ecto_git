# Used by "mix format"
locals_without_parens = [
  body: 1,
  collection: 2,
  collection: 3,
  document: 2,
  repo: 2
]

[
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  export: [locals_without_parens: locals_without_parens]
]
