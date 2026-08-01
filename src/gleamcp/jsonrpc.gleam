//// JSON-RPC 2.0 message types and codecs, as used by MCP.
////
//// MCP messages are always UTF-8 encoded JSON-RPC 2.0. In protocol revision
//// 2026-07-28 there is no batching: every message is a single request or
//// notification from the client, answered by a single response (or, on some
//// transports, a stream of notifications followed by the response).

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/option.{type Option, None, Some}
import gleam/string

/// A JSON-RPC request ID. The spec allows strings and integers.
pub type Id {
  IntId(Int)
  StringId(String)
}

/// A decoded incoming JSON-RPC message. Under the 2026-07-28 revision
/// clients only ever send requests and notifications; responses flow
/// exclusively server-to-client.
pub type Message {
  Request(id: Id, method: String, params: Dynamic)
  Notification(method: String, params: Dynamic)
}

/// A decoded request body. `Batch` is a JSON-RPC batch — an array of
/// messages in one body, answered with an array of responses — which only
/// the 2025-03-26 revision defines; 2025-06-18 removed it and no revision
/// before it required one.
pub type Body {
  Single(Message)
  Batch(List(Message))
}

/// A JSON-RPC error object.
pub type RpcError {
  RpcError(code: Int, message: String, data: Option(Json))
}

// Standard JSON-RPC error codes.
pub const parse_error_code = -32_700

pub const invalid_request_code = -32_600

pub const method_not_found_code = -32_601

pub const invalid_params_code = -32_602

pub const internal_error_code = -32_603

// MCP-reserved error codes (allocated from -32020..-32099 as of 2026-07-28).
pub const header_mismatch_code = -32_020

pub const missing_client_capability_code = -32_021

pub const unsupported_protocol_version_code = -32_022

pub fn parse_error() -> RpcError {
  RpcError(parse_error_code, "Parse error", None)
}

pub fn invalid_request(message: String) -> RpcError {
  RpcError(invalid_request_code, message, None)
}

pub fn method_not_found(method: String) -> RpcError {
  RpcError(method_not_found_code, "Method not found: " <> method, None)
}

pub fn invalid_params(message: String) -> RpcError {
  RpcError(invalid_params_code, message, None)
}

pub fn internal_error(message: String) -> RpcError {
  RpcError(internal_error_code, message, None)
}

pub fn header_mismatch(message: String) -> RpcError {
  RpcError(header_mismatch_code, message, None)
}

pub fn missing_client_capability(capability: String) -> RpcError {
  RpcError(
    missing_client_capability_code,
    "Missing required client capability: " <> capability,
    Some(json.object([#("capability", json.string(capability))])),
  )
}

/// The error a server must return when the request's protocol version is
/// absent or not supported. `data.supported` lists the versions the server
/// implements so the client can retry with one of them.
pub fn unsupported_protocol_version(
  requested: Option(String),
  supported: List(String),
) -> RpcError {
  let requested_json = case requested {
    Some(v) -> json.string(v)
    None -> json.null()
  }
  RpcError(
    unsupported_protocol_version_code,
    "Unsupported protocol version",
    Some(
      json.object([
        #("requested", requested_json),
        #("supported", json.array(supported, json.string)),
      ]),
    ),
  )
}

/// The error a server that refuses legacy clients returns to an
/// `initialize` request. The supported revisions go in the message itself,
/// not only in `data`: a legacy client has no fall-forward mechanism, so
/// this text may be the only diagnostic a human ever sees.
pub fn legacy_not_supported(supported: List(String)) -> RpcError {
  RpcError(
    unsupported_protocol_version_code,
    "This server implements MCP "
      <> string.join(supported, ", ")
      <> ", which replaced the initialize handshake with per-request "
      <> "metadata. Connect with a client that speaks it.",
    Some(
      json.object([
        #("requested", json.null()),
        #("supported", json.array(supported, json.string)),
      ]),
    ),
  )
}

/// The error returned for a JSON-RPC batch this server will not answer.
/// Batching is defined by the 2025-03-26 revision alone: 2025-06-18
/// removed it, and no revision before it required one.
pub fn batching_not_supported() -> RpcError {
  invalid_request(
    "JSON-RPC batching is defined only by protocol revision 2025-03-26",
  )
}

fn id_decoder() -> decode.Decoder(Id) {
  decode.one_of(decode.int |> decode.map(IntId), or: [
    decode.string |> decode.map(StringId),
  ])
}

type IdField {
  Absent
  Present(Id)
}

fn id_field_decoder() -> decode.Decoder(IdField) {
  // MCP ids are strings or integers only, stricter than base JSON-RPC.
  // An explicit null id must fail: decoded as a notification, the client
  // would wait forever for its response.
  decode.optional(id_decoder())
  |> decode.then(fn(id) {
    case id {
      Some(id) -> decode.success(Present(id))
      None -> decode.failure(Absent, "String or Int request id")
    }
  })
}

fn message_decoder() -> decode.Decoder(Message) {
  use version <- decode.field("jsonrpc", decode.string)
  use method <- decode.field("method", decode.string)
  use id <- decode.optional_field("id", Absent, id_field_decoder())
  use params <- decode.optional_field("params", dynamic.nil(), decode.dynamic)
  case version, id {
    "2.0", Present(id) -> decode.success(Request(id, method, params))
    "2.0", Absent -> decode.success(Notification(method, params))
    _, _ -> decode.failure(Notification("", dynamic.nil()), "jsonrpc 2.0")
  }
}

/// Decode a single JSON-RPC message from its wire form. A batch is not a
/// message: use `decode_body` to accept one.
pub fn decode_message(text: String) -> Result(Message, RpcError) {
  case json.parse(text, message_decoder()) {
    Ok(message) -> Ok(message)
    Error(json.UnableToDecode(_)) ->
      Error(invalid_request("Not a valid JSON-RPC request or notification"))
    Error(_) -> Error(parse_error())
  }
}

fn body_decoder() -> decode.Decoder(Body) {
  // A message first: it is the overwhelmingly common shape, and when the
  // body is neither, its decode errors are the ones worth reporting.
  decode.one_of(message_decoder() |> decode.map(Single), or: [
    decode.list(message_decoder()) |> decode.map(Batch),
  ])
}

/// Decode a request body: one JSON-RPC message, or a 2025-03-26 batch of
/// them. Whether a batch is actually served is the server's decision —
/// see `gleamcp.handle_batch`.
pub fn decode_body(text: String) -> Result(Body, RpcError) {
  case json.parse(text, body_decoder()) {
    // JSON-RPC gives an empty batch no meaning: there is nothing to answer
    // and no id to answer it against.
    Ok(Batch([])) ->
      Error(invalid_request("A JSON-RPC batch must not be empty"))
    Ok(body) -> Ok(body)
    Error(json.UnableToDecode(_)) ->
      Error(invalid_request(
        "Not a valid JSON-RPC request, notification, or batch",
      ))
    Error(_) -> Error(parse_error())
  }
}

pub fn encode_id(id: Id) -> Json {
  case id {
    IntId(n) -> json.int(n)
    StringId(s) -> json.string(s)
  }
}

/// Encode a successful response. `result` must already contain the MCP
/// result envelope fields (`resultType`, `_meta`, and so on).
pub fn response(id: Id, result: Json) -> Json {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("id", encode_id(id)),
    #("result", result),
  ])
}

/// Encode an error response. `id` is `None` when the request ID could not
/// be determined, for example when the body failed to parse.
pub fn error_response(id: Option(Id), error: RpcError) -> Json {
  let id_json = option.map(id, encode_id) |> option.unwrap(json.null())
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("id", id_json),
    #("error", encode_error(error)),
  ])
}

pub fn encode_error(error: RpcError) -> Json {
  [
    option.map(error.data, fn(data) { #("data", data) }),
    Some(#("code", json.int(error.code))),
    Some(#("message", json.string(error.message))),
  ]
  |> option.values
  |> json.object
}

/// Encode a server-to-client notification.
pub fn notification(method: String, params: Json) -> Json {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("method", json.string(method)),
    #("params", params),
  ])
}
