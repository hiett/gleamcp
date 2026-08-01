//// Tests for the wire encodings of content blocks, resources, prompts,
//// and tools. Every assertion re-parses the serialised JSON — field order
//// is never relied on.

import gleam/dynamic/decode
import gleam/json
import gleam/result
import gleamcp/args
import gleamcp/content
import gleamcp/prompt
import gleamcp/resource
import gleamcp/tool

// --- Helpers ---------------------------------------------------------------

fn parse(encoded: json.Json, decoder: decode.Decoder(a)) -> a {
  let assert Ok(value) = json.parse(json.to_string(encoded), decoder)
  value
}

fn has_field(encoded: json.Json, path: List(String)) -> Bool {
  json.parse(json.to_string(encoded), decode.at(path, decode.dynamic))
  |> result.is_ok
}

fn fields_object(fields: List(#(String, json.Json))) -> json.Json {
  json.object(fields)
}

// --- Content ---------------------------------------------------------------

pub fn content_text_test() {
  let encoded = content.encode(content.text("hello"))
  assert parse(encoded, decode.at(["type"], decode.string)) == "text"
  assert parse(encoded, decode.at(["text"], decode.string)) == "hello"
}

pub fn content_text_unicode_test() {
  let encoded = content.encode(content.text("héllo 世界 ✓"))
  assert parse(encoded, decode.at(["text"], decode.string)) == "héllo 世界 ✓"
}

pub fn content_image_test() {
  let encoded = content.encode(content.image("aGk=", "image/png"))
  assert parse(encoded, decode.at(["type"], decode.string)) == "image"
  assert parse(encoded, decode.at(["data"], decode.string)) == "aGk="
  assert parse(encoded, decode.at(["mimeType"], decode.string)) == "image/png"
}

pub fn content_audio_test() {
  let encoded = content.encode(content.audio("c291bmQ=", "audio/wav"))
  assert parse(encoded, decode.at(["type"], decode.string)) == "audio"
  assert parse(encoded, decode.at(["data"], decode.string)) == "c291bmQ="
  assert parse(encoded, decode.at(["mimeType"], decode.string)) == "audio/wav"
}

pub fn content_link_minimal_test() {
  let encoded =
    content.encode(content.link(resource.new(uri: "file:///a", name: "a")))
  assert parse(encoded, decode.at(["type"], decode.string)) == "resource_link"
  assert parse(encoded, decode.at(["uri"], decode.string)) == "file:///a"
  assert parse(encoded, decode.at(["name"], decode.string)) == "a"
  assert !has_field(encoded, ["title"])
  assert !has_field(encoded, ["description"])
  assert !has_field(encoded, ["mimeType"])
  assert !has_field(encoded, ["size"])
}

pub fn content_link_full_test() {
  let encoded =
    content.encode(content.link(
      resource.new(uri: "file:///b", name: "b")
      |> resource.title("B file")
      |> resource.description("The b")
      |> resource.mime_type("text/plain")
      |> resource.size(12),
    ))
  assert parse(encoded, decode.at(["title"], decode.string)) == "B file"
  assert parse(encoded, decode.at(["description"], decode.string)) == "The b"
  assert parse(encoded, decode.at(["mimeType"], decode.string)) == "text/plain"
  assert parse(encoded, decode.at(["size"], decode.int)) == 12
}

pub fn content_link_size_only_test() {
  let encoded =
    content.encode(content.link(
      resource.new(uri: "file:///c", name: "c") |> resource.size(0),
    ))
  assert parse(encoded, decode.at(["size"], decode.int)) == 0
  assert !has_field(encoded, ["mimeType"])
}

pub fn content_embedded_text_test() {
  let encoded =
    content.encode(content.embedded(resource.text("file:///t", "body")))
  assert parse(encoded, decode.at(["type"], decode.string)) == "resource"
  assert parse(encoded, decode.at(["resource", "uri"], decode.string))
    == "file:///t"
  assert parse(encoded, decode.at(["resource", "text"], decode.string))
    == "body"
  assert !has_field(encoded, ["resource", "blob"])
}

pub fn content_embedded_blob_test() {
  let encoded =
    content.encode(
      content.embedded(resource.blob("file:///bin", "AAEC", "application/zip")),
    )
  assert parse(encoded, decode.at(["type"], decode.string)) == "resource"
  assert parse(encoded, decode.at(["resource", "blob"], decode.string))
    == "AAEC"
  assert parse(encoded, decode.at(["resource", "mimeType"], decode.string))
    == "application/zip"
  assert !has_field(encoded, ["resource", "text"])
}

// --- Resource --------------------------------------------------------------

pub fn resource_encode_minimal_test() {
  let encoded = resource.encode(resource.new(uri: "mem://x", name: "x"))
  assert parse(encoded, decode.at(["uri"], decode.string)) == "mem://x"
  assert parse(encoded, decode.at(["name"], decode.string)) == "x"
  assert !has_field(encoded, ["title"])
  assert !has_field(encoded, ["description"])
  assert !has_field(encoded, ["mimeType"])
  assert !has_field(encoded, ["size"])
}

pub fn resource_encode_title_test() {
  let encoded =
    resource.encode(
      resource.new(uri: "mem://x", name: "x") |> resource.title("The X"),
    )
  assert parse(encoded, decode.at(["title"], decode.string)) == "The X"
}

pub fn resource_encode_description_test() {
  let encoded =
    resource.encode(
      resource.new(uri: "mem://x", name: "x")
      |> resource.description("about x"),
    )
  assert parse(encoded, decode.at(["description"], decode.string)) == "about x"
}

pub fn resource_encode_mime_type_test() {
  let encoded =
    resource.encode(
      resource.new(uri: "mem://x", name: "x")
      |> resource.mime_type("application/json"),
    )
  assert parse(encoded, decode.at(["mimeType"], decode.string))
    == "application/json"
}

pub fn resource_encode_size_test() {
  let encoded =
    resource.encode(
      resource.new(uri: "mem://x", name: "x") |> resource.size(99),
    )
  assert parse(encoded, decode.at(["size"], decode.int)) == 99
}

pub fn resource_encode_all_builders_test() {
  let encoded =
    resource.encode(
      resource.new(uri: "mem://all", name: "all")
      |> resource.title("All")
      |> resource.description("everything")
      |> resource.mime_type("text/plain")
      |> resource.size(1),
    )
  assert parse(encoded, decode.at(["uri"], decode.string)) == "mem://all"
  assert parse(encoded, decode.at(["title"], decode.string)) == "All"
  assert parse(encoded, decode.at(["description"], decode.string))
    == "everything"
  assert parse(encoded, decode.at(["mimeType"], decode.string)) == "text/plain"
  assert parse(encoded, decode.at(["size"], decode.int)) == 1
}

pub fn resource_template_minimal_test() {
  let encoded =
    resource.encode_template(resource.new_template(
      uri_template: "file:///{path}",
      name: "files",
    ))
  assert parse(encoded, decode.at(["uriTemplate"], decode.string))
    == "file:///{path}"
  assert parse(encoded, decode.at(["name"], decode.string)) == "files"
  assert !has_field(encoded, ["title"])
  assert !has_field(encoded, ["description"])
  assert !has_field(encoded, ["mimeType"])
  // Templates have no uri or size fields.
  assert !has_field(encoded, ["uri"])
  assert !has_field(encoded, ["size"])
}

pub fn resource_template_builders_test() {
  let encoded =
    resource.encode_template(
      resource.new_template(uri_template: "db://{table}", name: "tables")
      |> resource.template_description("A table")
      |> resource.template_mime_type("application/json"),
    )
  assert parse(encoded, decode.at(["description"], decode.string)) == "A table"
  assert parse(encoded, decode.at(["mimeType"], decode.string))
    == "application/json"
}

pub fn resource_contents_text_test() {
  let encoded = resource.encode_contents(resource.text("mem://t", "hello"))
  assert parse(encoded, decode.at(["uri"], decode.string)) == "mem://t"
  assert parse(encoded, decode.at(["text"], decode.string)) == "hello"
  assert !has_field(encoded, ["blob"])
  // resource.text sets no mime type.
  assert !has_field(encoded, ["mimeType"])
}

pub fn resource_contents_text_with_mime_type_test() {
  let encoded =
    resource.encode_contents(
      resource.text("mem://t", "{}")
      |> resource.contents_mime_type("application/json"),
    )
  assert parse(encoded, decode.at(["mimeType"], decode.string))
    == "application/json"
  assert parse(encoded, decode.at(["text"], decode.string)) == "{}"
}

pub fn resource_contents_blob_test() {
  let encoded =
    resource.encode_contents(resource.blob("mem://b", "AQID", "image/png"))
  assert parse(encoded, decode.at(["uri"], decode.string)) == "mem://b"
  assert parse(encoded, decode.at(["blob"], decode.string)) == "AQID"
  // resource.blob always carries a mime type.
  assert parse(encoded, decode.at(["mimeType"], decode.string)) == "image/png"
  assert !has_field(encoded, ["text"])
}

pub fn resource_contents_blob_mime_type_override_test() {
  let encoded =
    resource.encode_contents(
      resource.blob("mem://b", "AQID", "image/png")
      |> resource.contents_mime_type("image/jpeg"),
    )
  assert parse(encoded, decode.at(["mimeType"], decode.string)) == "image/jpeg"
}

// --- Prompt ----------------------------------------------------------------

pub fn prompt_encode_minimal_test() {
  let encoded = prompt.encode(prompt.new("review"))
  assert parse(encoded, decode.at(["name"], decode.string)) == "review"
  assert !has_field(encoded, ["title"])
  assert !has_field(encoded, ["description"])
  // No arguments registered: the field is omitted entirely.
  assert !has_field(encoded, ["arguments"])
}

pub fn prompt_encode_title_description_test() {
  let encoded =
    prompt.encode(
      prompt.new("review")
      |> prompt.title("Code Review")
      |> prompt.description("Reviews code"),
    )
  assert parse(encoded, decode.at(["title"], decode.string)) == "Code Review"
  assert parse(encoded, decode.at(["description"], decode.string))
    == "Reviews code"
}

pub fn prompt_required_argument_test() {
  let encoded =
    prompt.encode(prompt.new("review") |> prompt.argument("file", "The file"))
  let names =
    parse(
      encoded,
      decode.at(["arguments"], decode.list(decode.at(["name"], decode.string))),
    )
  assert names == ["file"]
  let required =
    parse(
      encoded,
      decode.at(
        ["arguments"],
        decode.list(decode.at(["required"], decode.bool)),
      ),
    )
  assert required == [True]
  let descriptions =
    parse(
      encoded,
      decode.at(
        ["arguments"],
        decode.list(decode.at(["description"], decode.string)),
      ),
    )
  assert descriptions == ["The file"]
}

pub fn prompt_optional_argument_test() {
  let encoded =
    prompt.encode(
      prompt.new("review") |> prompt.optional_argument("style", "The style"),
    )
  let required =
    parse(
      encoded,
      decode.at(
        ["arguments"],
        decode.list(decode.at(["required"], decode.bool)),
      ),
    )
  assert required == [False]
}

pub fn prompt_multiple_arguments_order_test() {
  let encoded =
    prompt.encode(
      prompt.new("review")
      |> prompt.argument("file", "The file")
      |> prompt.optional_argument("style", "The style"),
    )
  let names =
    parse(
      encoded,
      decode.at(["arguments"], decode.list(decode.at(["name"], decode.string))),
    )
  assert names == ["file", "style"]
  let required =
    parse(
      encoded,
      decode.at(
        ["arguments"],
        decode.list(decode.at(["required"], decode.bool)),
      ),
    )
  assert required == [True, False]
}

pub fn prompt_message_user_role_test() {
  let encoded = prompt.encode_message(prompt.user(content.text("hi")))
  assert parse(encoded, decode.at(["role"], decode.string)) == "user"
  assert parse(encoded, decode.at(["content", "type"], decode.string)) == "text"
  assert parse(encoded, decode.at(["content", "text"], decode.string)) == "hi"
}

pub fn prompt_message_assistant_role_test() {
  let encoded = prompt.encode_message(prompt.assistant(content.text("sure")))
  assert parse(encoded, decode.at(["role"], decode.string)) == "assistant"
  assert parse(encoded, decode.at(["content", "text"], decode.string)) == "sure"
}

pub fn prompt_message_image_content_test() {
  let encoded =
    prompt.encode_message(prompt.user(content.image("aW1n", "image/gif")))
  assert parse(encoded, decode.at(["content", "type"], decode.string))
    == "image"
  assert parse(encoded, decode.at(["content", "mimeType"], decode.string))
    == "image/gif"
}

pub fn prompt_result_fields_without_description_test() {
  let encoded =
    fields_object(
      prompt.result_fields(prompt.result([prompt.user(content.text("go"))])),
    )
  assert !has_field(encoded, ["description"])
  let texts =
    parse(
      encoded,
      decode.at(
        ["messages"],
        decode.list(decode.at(["content", "text"], decode.string)),
      ),
    )
  assert texts == ["go"]
}

pub fn prompt_result_fields_with_description_test() {
  let encoded =
    fields_object(prompt.result_fields(
      prompt.result([
        prompt.user(content.text("review")),
        prompt.assistant(content.text("ok")),
      ])
      |> prompt.result_description("A review prompt"),
    ))
  assert parse(encoded, decode.at(["description"], decode.string))
    == "A review prompt"
  let roles =
    parse(
      encoded,
      decode.at(["messages"], decode.list(decode.at(["role"], decode.string))),
    )
  assert roles == ["user", "assistant"]
}

pub fn prompt_result_fields_empty_messages_test() {
  let encoded = fields_object(prompt.result_fields(prompt.result([])))
  let messages =
    parse(encoded, decode.at(["messages"], decode.list(decode.dynamic)))
  assert messages == []
}

// --- Tool ------------------------------------------------------------------

fn sum_output_spec() -> args.Args(Int) {
  use sum <- args.field("sum", args.int())
  args.to(sum)
}

pub fn tool_encode_minimal_test() {
  let encoded = tool.encode(tool.new("t"))
  assert parse(encoded, decode.at(["name"], decode.string)) == "t"
  // inputSchema is always present, defaulting to an object schema.
  assert parse(encoded, decode.at(["inputSchema", "type"], decode.string))
    == "object"
  assert !has_field(encoded, ["title"])
  assert !has_field(encoded, ["description"])
  assert !has_field(encoded, ["outputSchema"])
  assert !has_field(encoded, ["annotations"])
}

pub fn tool_encode_title_test() {
  let encoded = tool.encode(tool.new("t") |> tool.title("The Tool"))
  assert parse(encoded, decode.at(["title"], decode.string)) == "The Tool"
  assert !has_field(encoded, ["description"])
}

pub fn tool_encode_description_test() {
  let encoded = tool.encode(tool.new("t") |> tool.description("Does things"))
  assert parse(encoded, decode.at(["description"], decode.string))
    == "Does things"
  assert !has_field(encoded, ["title"])
}

pub fn tool_encode_output_schema_test() {
  let encoded = tool.encode(tool.new("t") |> tool.output(sum_output_spec()))
  assert parse(encoded, decode.at(["outputSchema", "type"], decode.string))
    == "object"
  let required =
    parse(
      encoded,
      decode.at(["outputSchema", "required"], decode.list(decode.string)),
    )
  assert required == ["sum"]
}

pub fn tool_annotations_absent_by_default_test() {
  let encoded = tool.encode(tool.new("t") |> tool.description("plain"))
  assert !has_field(encoded, ["annotations"])
}

pub fn tool_read_only_annotations_test() {
  // Setting one hint materialises the whole annotations object with the
  // conservative defaults for the rest.
  let encoded = tool.encode(tool.new("t") |> tool.read_only)
  assert parse(encoded, decode.at(["annotations", "readOnlyHint"], decode.bool))
  assert parse(
    encoded,
    decode.at(["annotations", "destructiveHint"], decode.bool),
  )
  assert !parse(
    encoded,
    decode.at(["annotations", "idempotentHint"], decode.bool),
  )
  assert parse(
    encoded,
    decode.at(["annotations", "openWorldHint"], decode.bool),
  )
}

pub fn tool_idempotent_annotations_test() {
  let encoded = tool.encode(tool.new("t") |> tool.idempotent)
  assert parse(
    encoded,
    decode.at(["annotations", "idempotentHint"], decode.bool),
  )
  assert !parse(
    encoded,
    decode.at(["annotations", "readOnlyHint"], decode.bool),
  )
}

pub fn tool_non_destructive_annotations_test() {
  let encoded = tool.encode(tool.new("t") |> tool.non_destructive)
  assert !parse(
    encoded,
    decode.at(["annotations", "destructiveHint"], decode.bool),
  )
  assert parse(
    encoded,
    decode.at(["annotations", "openWorldHint"], decode.bool),
  )
}

pub fn tool_closed_world_annotations_test() {
  let encoded = tool.encode(tool.new("t") |> tool.closed_world)
  assert !parse(
    encoded,
    decode.at(["annotations", "openWorldHint"], decode.bool),
  )
}

pub fn tool_combined_annotations_test() {
  let encoded =
    tool.encode(
      tool.new("t")
      |> tool.read_only
      |> tool.idempotent
      |> tool.non_destructive
      |> tool.closed_world,
    )
  assert parse(encoded, decode.at(["annotations", "readOnlyHint"], decode.bool))
  assert !parse(
    encoded,
    decode.at(["annotations", "destructiveHint"], decode.bool),
  )
  assert parse(
    encoded,
    decode.at(["annotations", "idempotentHint"], decode.bool),
  )
  assert !parse(
    encoded,
    decode.at(["annotations", "openWorldHint"], decode.bool),
  )
}

pub fn tool_result_fields_text_test() {
  let encoded = fields_object(tool.result_fields(tool.text("done")))
  let texts =
    parse(
      encoded,
      decode.at(["content"], decode.list(decode.at(["text"], decode.string))),
    )
  assert texts == ["done"]
  assert !has_field(encoded, ["structuredContent"])
  // isError is omitted (not false) on success.
  assert !has_field(encoded, ["isError"])
}

pub fn tool_result_fields_ok_multiple_blocks_test() {
  let encoded =
    fields_object(
      tool.result_fields(
        tool.ok([content.text("a"), content.image("aW1n", "image/png")]),
      ),
    )
  let types =
    parse(
      encoded,
      decode.at(["content"], decode.list(decode.at(["type"], decode.string))),
    )
  assert types == ["text", "image"]
}

pub fn tool_result_fields_fail_test() {
  let encoded = fields_object(tool.result_fields(tool.fail("no such file")))
  assert parse(encoded, decode.at(["isError"], decode.bool))
  let texts =
    parse(
      encoded,
      decode.at(["content"], decode.list(decode.at(["text"], decode.string))),
    )
  assert texts == ["no such file"]
  assert !has_field(encoded, ["structuredContent"])
}

pub fn tool_structured_adds_text_fallback_test() {
  // With no unstructured content yet, structured() adds a serialised text
  // block so clients that ignore structuredContent still see the value.
  let value = json.object([#("sum", json.int(3))])
  let encoded =
    fields_object(tool.result_fields(tool.ok([]) |> tool.structured(value)))
  assert parse(encoded, decode.at(["structuredContent", "sum"], decode.int))
    == 3
  let texts =
    parse(
      encoded,
      decode.at(["content"], decode.list(decode.at(["text"], decode.string))),
    )
  let assert [serialised] = texts
  // The fallback block is the serialised structured value.
  assert json.parse(serialised, decode.at(["sum"], decode.int)) == Ok(3)
}

pub fn tool_structured_keeps_existing_content_test() {
  let value = json.object([#("sum", json.int(9))])
  let encoded =
    fields_object(tool.result_fields(
      tool.text("nine") |> tool.structured(value),
    ))
  assert parse(encoded, decode.at(["structuredContent", "sum"], decode.int))
    == 9
  let texts =
    parse(
      encoded,
      decode.at(["content"], decode.list(decode.at(["text"], decode.string))),
    )
  // No serialised fallback is added when content already exists.
  assert texts == ["nine"]
}

pub fn tool_structured_preserves_is_error_test() {
  let value = json.object([#("reason", json.string("bad"))])
  let encoded =
    fields_object(tool.result_fields(tool.fail("bad") |> tool.structured(value)))
  assert parse(encoded, decode.at(["isError"], decode.bool))
  assert parse(
      encoded,
      decode.at(["structuredContent", "reason"], decode.string),
    )
    == "bad"
}
