defmodule GitStore.Codec.MarkdownTest do
  use ExUnit.Case, async: true

  alias GitStore.Codec.Markdown
  alias GitStore.Test.LogEntry

  test "the path is the repository, the source and the path" do
    schema_meta = %{schema: LogEntry, source: "logbook"}

    assert Markdown.path(%{path: "/repo"}, schema_meta, path: "1", title: "One") ==
             "/repo/logbook/1.md"
  end

  test "a document survives encode and decode" do
    assert {:ok, content} = Markdown.encode(%{"title" => "One"}, "Body\n")
    assert {:ok, %{"title" => "One"}, "Body\n"} = Markdown.decode(content)
  end

  test "decode gives the front matter error" do
    assert {:error, :invalid_front_matter} = Markdown.decode("Body")
  end
end
