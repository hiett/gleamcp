//// Tests for `gleamcp/args`: schema generation, decoding, error reporting,
//// and the guarantee that the advertised schema and the validation cannot
//// drift apart.

import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleamcp
import gleamcp/args
import gleamcp/tool

// --- Helpers ---------------------------------------------------------------

fn parse(text: String) -> Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

/// The spec's JSON Schema, re-parsed so assertions decode fields rather
/// than comparing raw strings.
fn schema(spec: args.Args(a)) -> Dynamic {
  parse(json.to_string(args.json_schema(spec)))
}

fn get(data: Dynamic, path: List(String), decoder: decode.Decoder(a)) -> a {
  let assert Ok(value) = decode.run(data, decode.at(path, decoder))
  value
}

/// A one-field spec around the given argument, for schema fragment tests.
fn lone(arg: args.Arg(t)) -> args.Args(Nil) {
  use _value <- args.field("x", arg)
  args.to(Nil)
}

/// Decode a value at `path` inside the schema fragment for a lone argument.
fn fragment(
  arg: args.Arg(t),
  path: List(String),
  decoder: decode.Decoder(a),
) -> a {
  get(schema(lone(arg)), ["properties", "x", ..path], decoder)
}

fn run_error(spec: args.Args(a), input: String) -> String {
  let assert Error(message) = args.run(spec, parse(input))
  message
}

type Unit {
  Celsius
  Fahrenheit
}

fn unit_arg() -> args.Arg(Unit) {
  args.enum(#("celsius", Celsius), [#("fahrenheit", Fahrenheit)])
}

// --- json_schema: argument types -------------------------------------------

pub fn string_schema_test() {
  assert fragment(args.string(), ["type"], decode.string) == "string"
}

pub fn int_schema_test() {
  assert fragment(args.int(), ["type"], decode.string) == "integer"
}

pub fn float_schema_test() {
  assert fragment(args.float(), ["type"], decode.string) == "number"
}

pub fn bool_schema_test() {
  assert fragment(args.bool(), ["type"], decode.string) == "boolean"
}

pub fn enum_schema_type_test() {
  assert fragment(unit_arg(), ["type"], decode.string) == "string"
}

pub fn enum_schema_values_in_declared_order_test() {
  let values = fragment(unit_arg(), ["enum"], decode.list(decode.string))
  assert values == ["celsius", "fahrenheit"]
}

pub fn enum_single_option_schema_test() {
  let arg = args.enum(#("only", Nil), [])
  assert fragment(arg, ["enum"], decode.list(decode.string)) == ["only"]
}

pub fn list_schema_type_test() {
  assert fragment(args.list_of(args.string()), ["type"], decode.string)
    == "array"
}

pub fn list_schema_items_test() {
  assert fragment(args.list_of(args.string()), ["items", "type"], decode.string)
    == "string"
}

pub fn describe_schema_test() {
  let arg = args.int() |> args.description("How many")
  assert fragment(arg, ["description"], decode.string) == "How many"
}

pub fn describe_keeps_type_test() {
  let arg = args.int() |> args.description("How many")
  assert fragment(arg, ["type"], decode.string) == "integer"
}

pub fn keyword_schema_test() {
  let arg = args.int() |> args.keyword("minimum", json.int(1))
  assert fragment(arg, ["minimum"], decode.int) == 1
}

pub fn keyword_multiple_test() {
  let arg =
    args.string()
    |> args.keyword("minLength", json.int(1))
    |> args.keyword("maxLength", json.int(3))
  assert fragment(arg, ["minLength"], decode.int) == 1
  assert fragment(arg, ["maxLength"], decode.int) == 3
}

pub fn describe_then_keyword_test() {
  let arg =
    args.float()
    |> args.description("A ratio")
    |> args.keyword("maximum", json.float(1.0))
  assert fragment(arg, ["description"], decode.string) == "A ratio"
  assert fragment(arg, ["maximum"], decode.float) == 1.0
}

pub fn list_of_enum_schema_test() {
  let arg = args.list_of(unit_arg())
  assert fragment(arg, ["items", "type"], decode.string) == "string"
  assert fragment(arg, ["items", "enum"], decode.list(decode.string))
    == ["celsius", "fahrenheit"]
}

pub fn nested_list_schema_test() {
  let arg = args.list_of(args.list_of(args.int()))
  assert fragment(arg, ["items", "type"], decode.string) == "array"
  assert fragment(arg, ["items", "items", "type"], decode.string) == "integer"
}

// --- json_schema: object shape ---------------------------------------------

pub fn object_type_test() {
  assert get(schema(lone(args.string())), ["type"], decode.string) == "object"
}

pub fn none_object_type_test() {
  assert get(schema(args.none()), ["type"], decode.string) == "object"
}

pub fn properties_contains_every_field_test() {
  let spec = {
    use a <- args.field("a", args.string())
    use b <- args.optional("b", args.int(), default: 0)
    use c <- args.maybe("c", args.bool())
    args.to(#(a, b, c))
  }
  let properties =
    get(
      schema(spec),
      ["properties"],
      decode.dict(decode.string, decode.dynamic),
    )
  assert list.sort(dict.keys(properties), string.compare) == ["a", "b", "c"]
}

pub fn properties_empty_for_none_test() {
  let properties =
    get(
      schema(args.none()),
      ["properties"],
      decode.dict(decode.string, decode.dynamic),
    )
  assert dict.size(properties) == 0
}

pub fn required_in_declaration_order_test() {
  let spec = {
    use a <- args.field("zed", args.string())
    use b <- args.field("alpha", args.int())
    args.to(#(a, b))
  }
  assert get(schema(spec), ["required"], decode.list(decode.string))
    == ["zed", "alpha"]
}

pub fn required_absent_when_all_optional_test() {
  let spec = {
    use a <- args.optional("a", args.int(), default: 0)
    use b <- args.maybe("b", args.string())
    args.to(#(a, b))
  }
  let assert Error(_) =
    decode.run(
      schema(spec),
      decode.at(["required"], decode.list(decode.string)),
    )
}

pub fn required_absent_for_none_test() {
  let assert Error(_) =
    decode.run(
      schema(args.none()),
      decode.at(["required"], decode.list(decode.string)),
    )
}

pub fn mixed_required_test() {
  let spec = {
    use a <- args.field("a", args.string())
    use b <- args.optional("b", args.int(), default: 0)
    use c <- args.maybe("c", args.bool())
    use d <- args.field("d", args.float())
    args.to(#(a, b, c, d))
  }
  assert get(schema(spec), ["required"], decode.list(decode.string))
    == ["a", "d"]
}

pub fn optional_still_in_properties_test() {
  let spec = {
    use limit <- args.optional("limit", args.int(), default: 10)
    args.to(limit)
  }
  assert get(schema(spec), ["properties", "limit", "type"], decode.string)
    == "integer"
}

pub fn maybe_still_in_properties_test() {
  let spec = {
    use tag <- args.maybe("tag", args.string())
    args.to(tag)
  }
  assert get(schema(spec), ["properties", "tag", "type"], decode.string)
    == "string"
}

// --- run: happy paths -------------------------------------------------------

pub fn run_string_test() {
  let spec = {
    use s <- args.field("s", args.string())
    args.to(s)
  }
  assert args.run(spec, parse("{\"s\":\"hi\"}")) == Ok("hi")
}

pub fn run_int_test() {
  let spec = {
    use n <- args.field("n", args.int())
    args.to(n)
  }
  assert args.run(spec, parse("{\"n\":42}")) == Ok(42)
}

pub fn run_float_test() {
  let spec = {
    use x <- args.field("x", args.float())
    args.to(x)
  }
  assert args.run(spec, parse("{\"x\":2.5}")) == Ok(2.5)
}

pub fn run_bool_test() {
  let spec = {
    use b <- args.field("b", args.bool())
    args.to(b)
  }
  assert args.run(spec, parse("{\"b\":true}")) == Ok(True)
}

pub fn run_enum_test() {
  let spec = {
    use unit <- args.field("unit", unit_arg())
    args.to(unit)
  }
  assert args.run(spec, parse("{\"unit\":\"celsius\"}")) == Ok(Celsius)
}

pub fn run_enum_second_variant_test() {
  let spec = {
    use unit <- args.field("unit", unit_arg())
    args.to(unit)
  }
  assert args.run(spec, parse("{\"unit\":\"fahrenheit\"}")) == Ok(Fahrenheit)
}

pub fn run_list_test() {
  let spec = {
    use tags <- args.field("tags", args.list_of(args.string()))
    args.to(tags)
  }
  assert args.run(spec, parse("{\"tags\":[\"a\",\"b\"]}")) == Ok(["a", "b"])
}

pub fn run_empty_list_test() {
  let spec = {
    use tags <- args.field("tags", args.list_of(args.int()))
    args.to(tags)
  }
  assert args.run(spec, parse("{\"tags\":[]}")) == Ok([])
}

pub fn run_list_of_enum_test() {
  let spec = {
    use units <- args.field("units", args.list_of(unit_arg()))
    args.to(units)
  }
  assert args.run(spec, parse("{\"units\":[\"fahrenheit\",\"celsius\"]}"))
    == Ok([Fahrenheit, Celsius])
}

pub fn run_nested_list_test() {
  let spec = {
    use grid <- args.field("grid", args.list_of(args.list_of(args.int())))
    args.to(grid)
  }
  assert args.run(spec, parse("{\"grid\":[[1,2],[3]]}")) == Ok([[1, 2], [3]])
}

pub fn run_optional_default_test() {
  let spec = {
    use limit <- args.optional("limit", args.int(), default: 10)
    args.to(limit)
  }
  assert args.run(spec, parse("{}")) == Ok(10)
}

pub fn run_optional_present_test() {
  let spec = {
    use limit <- args.optional("limit", args.int(), default: 10)
    args.to(limit)
  }
  assert args.run(spec, parse("{\"limit\":3}")) == Ok(3)
}

pub fn run_maybe_absent_test() {
  let spec = {
    use tag <- args.maybe("tag", args.string())
    args.to(tag)
  }
  assert args.run(spec, parse("{}")) == Ok(None)
}

pub fn run_maybe_present_test() {
  let spec = {
    use tag <- args.maybe("tag", args.string())
    args.to(tag)
  }
  assert args.run(spec, parse("{\"tag\":\"urgent\"}")) == Ok(Some("urgent"))
}

type Query {
  Query(text: String, limit: Int, unit: Unit, exact: Bool)
}

fn query_spec() -> args.Args(Query) {
  use text <- args.field("text", args.string())
  use limit <- args.optional("limit", args.int(), default: 10)
  use unit <- args.field("unit", unit_arg())
  use exact <- args.optional("exact", args.bool(), default: False)
  args.to(Query(text:, limit:, unit:, exact:))
}

pub fn run_record_test() {
  assert args.run(
      query_spec(),
      parse("{\"text\":\"london\",\"unit\":\"fahrenheit\",\"exact\":true}"),
    )
    == Ok(Query(text: "london", limit: 10, unit: Fahrenheit, exact: True))
}

pub fn run_none_empty_object_test() {
  assert args.run(args.none(), parse("{}")) == Ok(Nil)
}

pub fn run_none_extra_fields_ignored_test() {
  assert args.run(args.none(), parse("{\"surprise\":1,\"extra\":true}"))
    == Ok(Nil)
}

pub fn run_extra_fields_ignored_test() {
  let spec = {
    use s <- args.field("s", args.string())
    args.to(s)
  }
  assert args.run(spec, parse("{\"s\":\"hi\",\"unrelated\":[1,2]}")) == Ok("hi")
}

pub fn run_to_alone_test() {
  assert args.run(args.to("constant"), parse("{}")) == Ok("constant")
}

pub fn run_to_alone_non_object_input_test() {
  // to's decoder always succeeds, whatever the input looks like.
  assert args.run(args.to(7), parse("\"anything\"")) == Ok(7)
}

// --- run: error paths -------------------------------------------------------

pub fn run_missing_required_test() {
  let spec = {
    use crs <- args.field("crs", args.string())
    args.to(crs)
  }
  let message = run_error(spec, "{}")
  assert string.contains(message, "crs")
}

pub fn run_error_prefix_test() {
  let spec = {
    use crs <- args.field("crs", args.string())
    args.to(crs)
  }
  assert string.starts_with(run_error(spec, "{}"), "Invalid arguments: ")
}

pub fn run_wrong_type_string_test() {
  let spec = {
    use s <- args.field("s", args.string())
    args.to(s)
  }
  let message = run_error(spec, "{\"s\":5}")
  assert string.contains(message, "String")
  assert string.contains(message, "s")
}

pub fn run_wrong_type_int_test() {
  let spec = {
    use n <- args.field("n", args.int())
    args.to(n)
  }
  let message = run_error(spec, "{\"n\":\"five\"}")
  assert string.contains(message, "Int")
}

pub fn run_wrong_type_float_test() {
  let spec = {
    use x <- args.field("x", args.float())
    args.to(x)
  }
  let message = run_error(spec, "{\"x\":\"half\"}")
  assert string.contains(message, "Float")
}

pub fn run_wrong_type_bool_test() {
  let spec = {
    use b <- args.field("b", args.bool())
    args.to(b)
  }
  let message = run_error(spec, "{\"b\":\"yes\"}")
  assert string.contains(message, "Bool")
}

pub fn run_wrong_type_list_test() {
  let spec = {
    use tags <- args.field("tags", args.list_of(args.string()))
    args.to(tags)
  }
  let message = run_error(spec, "{\"tags\":\"not-a-list\"}")
  assert string.contains(message, "List")
}

pub fn run_wrong_type_optional_test() {
  // A present-but-mistyped optional is an error, not the default.
  let spec = {
    use limit <- args.optional("limit", args.int(), default: 10)
    args.to(limit)
  }
  let message = run_error(spec, "{\"limit\":\"lots\"}")
  assert string.contains(message, "Int")
}

pub fn run_enum_invalid_value_test() {
  let spec = {
    use unit <- args.field("unit", unit_arg())
    args.to(unit)
  }
  let message = run_error(spec, "{\"unit\":\"sideways\"}")
  // The error names every allowed value so the model can correct itself.
  assert string.contains(message, "One of: celsius, fahrenheit")
}

pub fn run_list_bad_element_test() {
  let spec = {
    use tags <- args.field("tags", args.list_of(args.string()))
    args.to(tags)
  }
  let message = run_error(spec, "{\"tags\":[\"ok\",5]}")
  // The error path names the field and the offending index.
  assert string.contains(message, "tags")
  assert string.contains(message, "1")
}

pub fn run_multiple_errors_joined_test() {
  let spec = {
    use a <- args.field("a", args.string())
    use b <- args.field("b", args.int())
    args.to(#(a, b))
  }
  let message = run_error(spec, "{\"a\":1,\"b\":\"two\"}")
  assert string.contains(message, "; ")
  assert string.contains(message, "String")
  assert string.contains(message, "Int")
}

pub fn run_missing_and_wrong_type_test() {
  let spec = {
    use a <- args.field("a", args.string())
    use b <- args.field("b", args.bool())
    args.to(#(a, b))
  }
  let message = run_error(spec, "{\"b\":3}")
  assert string.starts_with(message, "Invalid arguments: ")
  assert string.contains(message, "; ")
  assert string.contains(message, "a")
  assert string.contains(message, "Bool")
}

// --- Zero-value schema extraction ------------------------------------------

pub fn schema_unchanged_after_run_test() {
  // Both strings come from the same encoder built the same way, so a raw
  // comparison is safe here.
  let spec = query_spec()
  let before = json.to_string(args.json_schema(spec))
  let assert Ok(_) =
    args.run(spec, parse("{\"text\":\"paris\",\"unit\":\"celsius\"}"))
  let after = json.to_string(args.json_schema(spec))
  assert before == after
}

pub fn schema_unchanged_after_failed_run_test() {
  let spec = query_spec()
  let before = json.to_string(args.json_schema(spec))
  let assert Error(_) = args.run(spec, parse("{}"))
  let after = json.to_string(args.json_schema(spec))
  assert before == after
}

pub fn spec_decodes_independently_test() {
  let spec = {
    use n <- args.field("n", args.int())
    args.to(n)
  }
  assert args.run(spec, parse("{\"n\":1}")) == Ok(1)
  assert args.run(spec, parse("{\"n\":2}")) == Ok(2)
  assert args.run(spec, parse("{\"n\":1}")) == Ok(1)
}

// --- End-to-end drift-proofing ----------------------------------------------

const meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}"

pub fn tools_list_schema_matches_spec_test() {
  // The inputSchema served over the wire must be exactly the spec's
  // json_schema: parsed JSON compares structurally, so field order is
  // irrelevant.
  let spec = query_spec()
  let server =
    gleamcp.new("drift", "0.0.1")
    |> gleamcp.tool(tool.new("search"), spec, fn(_query, _ctx) {
      tool.text("ok")
    })
  let assert gleamcp.Reply(response, option.None) =
    gleamcp.handle_message(
      server,
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{"
        <> meta
        <> "}}",
      Nil,
      fn(_) { Nil },
    )
  let served =
    get(
      parse(json.to_string(response)),
      ["result", "tools"],
      decode.list(decode.at(["inputSchema"], decode.dynamic)),
    )
  assert served == [schema(spec)]
}

pub fn tools_list_schema_matches_none_spec_test() {
  let server =
    gleamcp.new("drift", "0.0.1")
    |> gleamcp.tool(tool.new("ping"), args.none(), fn(_args, _ctx) {
      tool.text("pong")
    })
  let assert gleamcp.Reply(response, option.None) =
    gleamcp.handle_message(
      server,
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{"
        <> meta
        <> "}}",
      Nil,
      fn(_) { Nil },
    )
  let served =
    get(
      parse(json.to_string(response)),
      ["result", "tools"],
      decode.list(decode.at(["inputSchema"], decode.dynamic)),
    )
  assert served == [schema(args.none())]
}
