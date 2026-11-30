# Plain YAML documents

`GitStore.Codec.Markdown` (the default) stores a document as markdown with a
YAML front matter. `GitStore.Codec.Yaml` stores it as a plain YAML file,
for documents with no body and a deep structure, which read and diff better
that way (Marmoos' checklist catalogs, in `checklist-<uuid>/catalogs/`). A
schema selects it with `use GitStore.Schema, codec: GitStore.Codec.Yaml`.

## `GitStore.Codec.Yaml`

- `ext/0` is `"yaml"`, `path/3` is `Schema.path(…, "yaml")`: a document is
  `<repository>/<source>/<primary key>.yaml`. `embedded_format/0` is
  `:yaml`, as for markdown.
- `encode(document, nil)` writes one YAML mapping by the front matter's
  rules: keys sorted at any depth, `nil` left out, lists in their order.
  The `nil` compaction is `GitStore.Codec.FrontMatter.compact/1`, shared by
  both codecs. Any other body is `{:error, :body_not_supported}`: a schema
  using this codec declares no `body/1` field, or `Schema.dump/1` and the
  adapter raise on a non-nil one.
- Strings that yamerl would not read back as written plain (`1.`, `.5`,
  `1.e3`, `---`) are single-quoted, by
  `GitStore.Codec.FrontMatter.protect_strings/1`, shared by both codecs. It
  checks the distinct strings Ymlr writes plain in **one** parse, as a
  block sequence, rather than one parse each (about 0.4 ms apiece: seconds
  for a catalog of thousands of strings). Strings starting like a document
  marker, and every string if that sequence does not parse into one element
  per string, are parsed one by one, so the result is the same.
- `decode/1` gives string keys, dates and times as strings, and a `nil`
  body. An empty (or comment-only) file is `%{}`. A top level that is not a
  mapping is `{:error, :invalid_yaml}`; YAML that does not parse is
  `{:error, {:invalid_yaml, message}}`.
- `api_version` is the schema's business: `Schema.dump/1` adds it at the top
  of the mapping and `Schema.load/2` checks it, whatever the codec.
- `Schema.to_document/1` gives the mapping `Schema.dump/1` writes, as
  `decode/1` reads it back (string keys, atoms and dates as strings, `nil`
  left out, no body), without writing and parsing YAML: for code that wants
  a document's data as a plain map, such as marmoos_model's
  `Checklist.Catalog.to_section/1`.

Nothing else depends on the codec: collections, references, transactions
and moves go through `Schema.codec/1`, and `GitStore.load/4` lists a
collection by the codec's `ext/0`, so a `.md` file in a YAML collection's
directory is not one of its documents.

Not supported: choosing the key order. Keys are always sorted.

## Tests

- `test/git_store/codec/yaml_test.exs`: the codec alone.
- `test/git_store/adapter_yaml_test.exs`: a YAML schema through the adapter
  (insert, read, update, delete, `api_version`), and a YAML collection
  listed beside a markdown one in the same repository.
