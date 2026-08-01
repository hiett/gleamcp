//// Describes a tool's arguments in one place. A single spec produces both
//// the JSON Schema that clients see in `tools/list` and the decoder that
//// validates each call, so the advertised schema can never disagree with
//// what the code accepts. Handlers receive your own type, never `Dynamic`;
//// a call with bad arguments is answered with an error the model can read,
//// and your handler is not called.
////
//// ```gleam
//// type Forecast {
////   Forecast(location: String, days: Int)
//// }
////
//// let forecast_args = {
////   use location <- args.field(
////     "location",
////     args.string() |> args.description("City name"),
////   )
////   use days <- args.optional("days", args.int(), default: 1)
////   args.to(Forecast(location:, days:))
//// }
////
//// gleamcp.new("weather", "1.0.0")
//// |> gleamcp.tool(
////   tool.new("get_forecast") |> tool.read_only,
////   forecast_args,
////   fn(forecast: Forecast, _ctx) { ... },
//// )
//// ```
////
//// One rule: a spec must always declare the same fields. The schema is
//// produced by running the spec once with placeholder values, so a field
//// that only appears under some condition would be missing from it.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None}
import gleam/result
import gleam/string

/// A single argument's type: a JSON Schema fragment, a decoder, and a
/// placeholder value used during schema extraction.
pub opaque type Arg(t) {
  Arg(fields: List(#(String, Json)), decoder: decode.Decoder(t), zero: t)
}

type Property {
  Property(name: String, fields: List(#(String, Json)), required: Bool)
}

/// A full argument specification for a tool, producing values of type `a`.
pub opaque type Args(a) {
  Args(properties: List(Property), decoder: decode.Decoder(a), zero: a)
}

pub fn string() -> Arg(String) {
  Arg([#("type", json.string("string"))], decode.string, "")
}

pub fn int() -> Arg(Int) {
  Arg([#("type", json.string("integer"))], decode.int, 0)
}

pub fn float() -> Arg(Float) {
  Arg([#("type", json.string("number"))], decode.float, 0.0)
}

pub fn bool() -> Arg(Bool) {
  Arg([#("type", json.string("boolean"))], decode.bool, False)
}

/// A string argument restricted to a fixed set of values, each mapped to a
/// value of your own type:
///
/// ```gleam
/// args.enum(#("celsius", Celsius), [#("fahrenheit", Fahrenheit)])
/// ```
pub fn enum(first: #(String, t), rest: List(#(String, t))) -> Arg(t) {
  let all = [first, ..rest]
  let #(_, zero) = first
  let names = list.map(all, fn(pair) { pair.0 })
  let decoder =
    decode.string
    |> decode.then(fn(name) {
      case list.key_find(all, name) {
        Ok(value) -> decode.success(value)
        Error(Nil) ->
          decode.failure(zero, "One of: " <> string.join(names, ", "))
      }
    })
  Arg(
    [
      #("type", json.string("string")),
      #("enum", json.array(names, json.string)),
    ],
    decoder,
    zero,
  )
}

pub fn list_of(item: Arg(t)) -> Arg(List(t)) {
  Arg(
    [#("type", json.string("array")), #("items", json.object(item.fields))],
    decode.list(item.decoder),
    [],
  )
}

/// Attach a description. Descriptions are hints to the model — write them
/// like good docstrings.
pub fn description(arg: Arg(t), description: String) -> Arg(t) {
  keyword(arg, "description", json.string(description))
}

/// Add an arbitrary JSON Schema keyword to this argument.
pub fn keyword(arg: Arg(t), keyword: String, value: Json) -> Arg(t) {
  Arg(list.append(arg.fields, [#(keyword, value)]), arg.decoder, arg.zero)
}

/// A required argument.
pub fn field(name: String, arg: Arg(t), next: fn(t) -> Args(a)) -> Args(a) {
  let rest = next(arg.zero)
  Args(
    properties: [Property(name, arg.fields, True), ..rest.properties],
    decoder: {
      use value <- decode.field(name, arg.decoder)
      next(value).decoder
    },
    zero: rest.zero,
  )
}

/// An optional argument, taking `default` when absent.
pub fn optional(
  name: String,
  arg: Arg(t),
  default default: t,
  next next: fn(t) -> Args(a),
) -> Args(a) {
  let rest = next(default)
  Args(
    properties: [Property(name, arg.fields, False), ..rest.properties],
    decoder: {
      use value <- decode.optional_field(name, default, arg.decoder)
      next(value).decoder
    },
    zero: rest.zero,
  )
}

/// An optional argument surfaced as `Option`: `None` when absent.
pub fn maybe(
  name: String,
  arg: Arg(t),
  next: fn(Option(t)) -> Args(a),
) -> Args(a) {
  let rest = next(None)
  Args(
    properties: [Property(name, arg.fields, False), ..rest.properties],
    decoder: {
      use value <- decode.optional_field(
        name,
        None,
        decode.optional(arg.decoder),
      )
      next(value).decoder
    },
    zero: rest.zero,
  )
}

/// Finish a spec with the constructed value. Every `use` chain ends here.
pub fn to(value: a) -> Args(a) {
  Args(properties: [], decoder: decode.success(value), zero: value)
}

/// A spec for tools that take no arguments.
pub fn none() -> Args(Nil) {
  to(Nil)
}

/// The JSON Schema for this spec: an object schema with one property per
/// declared argument, and required entries for `field` arguments. This is
/// what the server advertises as the tool's `inputSchema`.
pub fn json_schema(args: Args(a)) -> Json {
  let properties =
    json.object(
      list.map(args.properties, fn(p) { #(p.name, json.object(p.fields)) }),
    )
  let required =
    args.properties
    |> list.filter(fn(p) { p.required })
    |> list.map(fn(p) { p.name })
  let fields = [
    #("type", json.string("object")),
    #("properties", properties),
  ]
  let fields = case required {
    [] -> fields
    _ -> list.append(fields, [#("required", json.array(required, json.string))])
  }
  json.object(fields)
}

/// Validate and decode a tool call's arguments against the spec. The error
/// is a human-readable description of every mismatch, intended to be shown
/// to the calling model so it can correct itself.
pub fn run(args: Args(a), arguments: Dynamic) -> Result(a, String) {
  decode.run(arguments, args.decoder)
  |> result.map_error(describe_errors)
}

fn describe_errors(errors: List(decode.DecodeError)) -> String {
  let descriptions =
    list.map(errors, fn(error) {
      let path = case error.path {
        [] -> ""
        path -> " at ." <> string.join(path, ".")
      }
      "expected " <> error.expected <> ", found " <> error.found <> path
    })
  "Invalid arguments: " <> string.join(descriptions, "; ")
}
