# Contributing

Bug reports, questions and pull requests are welcome, on
[GitHub](https://github.com/marmoos-project/ecto_git/issues).

## Reporting a bug

Give the versions of ecto_git, Elixir, Erlang/OTP and libgit2
(`pkg-config --modversion libgit2`), your schema, the call, and what you got.
For a problem with a file, its content helps most.

## Running the tests

You need Elixir 1.19 or later, the `git` command, and what egit needs to compile: a C++20
compiler, `make`, `pkg-config` and libgit2's headers (the README's
"Installation" has the packages).

```console
$ mix deps.get
$ mix test
```

In the test environment egit's native library is built by itself. Many tests
commit without naming an author, so git needs an identity:

```console
$ git config --global user.name "Your Name"
$ git config --global user.email "you@example.com"
```

CI runs these on every pull request, and they all have to pass. It compiles and
runs the tests on Elixir 1.19 and 1.20, the rest on 1.20 only:

```console
$ mix format --check-formatted
$ mix compile --warnings-as-errors
$ mix credo
$ mix test
$ MIX_ENV=dev mix docs --warnings-as-errors
```

## Proposing a change

- For anything larger than a fix, open an issue first, so that we agree on what
  it should do before you write it.
- One subject per pull request, with its tests, on a branch from `master`.
- Documentation is part of the change: the `@doc` or `@moduledoc`, and a line
  under `Unreleased` in `CHANGELOG.md` when users can see the difference.
- The guides and the README are run by `test/guides_test.exs`: their `elixir`
  blocks in order, then the commands of their `console` blocks, whose output
  has to be the one shown. A block after a `<!-- not run -->` line is skipped.
- The format of the files is a promise: people have repositories written by older
  versions. A change that writes files differently has to keep reading the old
  ones, and says so.

By contributing, you agree that your work is under the project's licence,
[Apache-2.0](LICENSE).
