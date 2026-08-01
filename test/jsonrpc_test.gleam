//// Tests for src/gleamcp/jsonrpc.gleam: message decoding, error
//// constructors, and response/notification encoders.

import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleamcp/jsonrpc.{IntId, Notification, Request, StringId}

// --- Helpers ---------------------------------------------------------------

fn parse(encoded: json.Json, decoder: decode.Decoder(a)) -> a {
  let assert Ok(value) = json.parse(json.to_string(encoded), decoder)
  value
}

fn has_field(encoded: json.Json, path: List(String)) -> Bool {
  json.parse(json.to_string(encoded), decode.at(path, decode.dynamic))
  |> result.is_ok
}

/// The data payload of an RpcError, parsed with the given decoder.
fn error_data(error: jsonrpc.RpcError, decoder: decode.Decoder(a)) -> a {
  let assert Some(data) = error.data
  parse(data, decoder)
}

// --- decode_message: requests ----------------------------------------------

pub fn decode_request_int_id_test() {
  let assert Ok(Request(id, method, _)) =
    jsonrpc.decode_message("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}")
  assert id == IntId(1)
  assert method == "ping"
}

pub fn decode_request_zero_id_test() {
  let assert Ok(Request(id, _, _)) =
    jsonrpc.decode_message("{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"ping\"}")
  assert id == IntId(0)
}

pub fn decode_request_negative_id_test() {
  let assert Ok(Request(id, _, _)) =
    jsonrpc.decode_message(
      "{\"jsonrpc\":\"2.0\",\"id\":-7,\"method\":\"ping\"}",
    )
  assert id == IntId(-7)
}

pub fn decode_request_large_id_test() {
  let assert Ok(Request(id, _, _)) =
    jsonrpc.decode_message(
      "{\"jsonrpc\":\"2.0\",\"id\":9007199254740991,\"method\":\"ping\"}",
    )
  assert id == IntId(9_007_199_254_740_991)
}

pub fn decode_request_string_id_test() {
  let assert Ok(Request(id, _, _)) =
    jsonrpc.decode_message(
      "{\"jsonrpc\":\"2.0\",\"id\":\"abc-123\",\"method\":\"ping\"}",
    )
  assert id == StringId("abc-123")
}

pub fn decode_request_empty_string_id_test() {
  // An empty string is still a valid string ID.
  let assert Ok(Request(id, _, _)) =
    jsonrpc.decode_message(
      "{\"jsonrpc\":\"2.0\",\"id\":\"\",\"method\":\"ping\"}",
    )
  assert id == StringId("")
}

pub fn decode_notification_test() {
  let assert Ok(Notification(method, _)) =
    jsonrpc.decode_message(
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\"}",
    )
  assert method == "notifications/cancelled"
}

pub fn decode_explicit_null_id_test() {
  // MCP request IDs are strings or integers only — stricter than base
  // JSON-RPC. An explicit `"id": null` is neither a valid request nor a
  // notification (treating it as one would leave the client waiting for a
  // response forever), so it is rejected as an invalid request.
  let assert Error(error) =
    jsonrpc.decode_message(
      "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}",
    )
  assert error.code == -32_600
}

pub fn decode_missing_params_defaults_test() {
  // Absent params defaults to a nil dynamic rather than failing.
  let assert Ok(Request(_, _, params)) =
    jsonrpc.decode_message("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}")
  assert params == dynamic.nil()
}

pub fn decode_params_object_test() {
  let assert Ok(Request(_, _, params)) =
    jsonrpc.decode_message(
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"sum\",\"params\":{\"a\":1,\"b\":2}}",
    )
  assert decode.run(params, decode.at(["a"], decode.int)) == Ok(1)
  assert decode.run(params, decode.at(["b"], decode.int)) == Ok(2)
}

pub fn decode_notification_params_test() {
  let assert Ok(Notification(_, params)) =
    jsonrpc.decode_message(
      "{\"jsonrpc\":\"2.0\",\"method\":\"note\",\"params\":{\"ok\":true}}",
    )
  assert decode.run(params, decode.at(["ok"], decode.bool)) == Ok(True)
}

pub fn decode_method_with_slashes_test() {
  let assert Ok(Request(_, method, _)) =
    jsonrpc.decode_message(
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"resources/templates/list\"}",
    )
  assert method == "resources/templates/list"
}

pub fn decode_unicode_strings_test() {
  let assert Ok(Request(id, method, params)) =
    jsonrpc.decode_message(
      "{\"jsonrpc\":\"2.0\",\"id\":\"idé-✓\",\"method\":\"grüße/holen\",\"params\":{\"text\":\"héllo 世界\"}}",
    )
  assert id == StringId("idé-✓")
  assert method == "grüße/holen"
  assert decode.run(params, decode.at(["text"], decode.string))
    == Ok("héllo 世界")
}

// --- decode_message: failures ----------------------------------------------

pub fn decode_invalid_json_test() {
  let assert Error(error) = jsonrpc.decode_message("{not json")
  assert error.code == -32_700
}

pub fn decode_truncated_json_test() {
  let assert Error(error) =
    jsonrpc.decode_message("{\"jsonrpc\":\"2.0\",\"id\":1")
  assert error.code == -32_700
}

pub fn decode_empty_string_test() {
  let assert Error(error) = jsonrpc.decode_message("")
  assert error.code == -32_700
}

pub fn decode_whitespace_only_test() {
  let assert Error(error) = jsonrpc.decode_message("  \n\t ")
  assert error.code == -32_700
}

pub fn decode_missing_method_test() {
  let assert Error(error) =
    jsonrpc.decode_message("{\"jsonrpc\":\"2.0\",\"id\":1}")
  assert error.code == -32_600
}

pub fn decode_wrong_jsonrpc_version_test() {
  let assert Error(error) =
    jsonrpc.decode_message("{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"ping\"}")
  assert error.code == -32_600
}

pub fn decode_missing_jsonrpc_test() {
  let assert Error(error) =
    jsonrpc.decode_message("{\"id\":1,\"method\":\"ping\"}")
  assert error.code == -32_600
}

pub fn decode_float_id_test() {
  // The spec says numeric IDs should not contain fractional parts.
  let assert Error(error) =
    jsonrpc.decode_message(
      "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"ping\"}",
    )
  assert error.code == -32_600
}

pub fn decode_bool_id_test() {
  let assert Error(error) =
    jsonrpc.decode_message(
      "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"ping\"}",
    )
  assert error.code == -32_600
}

pub fn decode_object_id_test() {
  let assert Error(error) =
    jsonrpc.decode_message(
      "{\"jsonrpc\":\"2.0\",\"id\":{\"nested\":1},\"method\":\"ping\"}",
    )
  assert error.code == -32_600
}

pub fn decode_non_string_method_test() {
  let assert Error(error) =
    jsonrpc.decode_message("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":42}")
  assert error.code == -32_600
}

pub fn decode_top_level_array_test() {
  // No batching in 2026-07-28: an array is not a valid message shape.
  // `decode_body` is the entry point that accepts one.
  let assert Error(error) =
    jsonrpc.decode_message(
      "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}]",
    )
  assert error.code == -32_600
}

// --- decode_body: one message or a batch -----------------------------------

pub fn decode_body_single_test() {
  let assert Ok(jsonrpc.Single(jsonrpc.Request(_, method, _))) =
    jsonrpc.decode_body("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}")
  assert method == "ping"
}

pub fn decode_body_single_notification_test() {
  let assert Ok(jsonrpc.Single(jsonrpc.Notification(method, _))) =
    jsonrpc.decode_body("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/x\"}")
  assert method == "notifications/x"
}

pub fn decode_body_batch_test() {
  let assert Ok(jsonrpc.Batch([first, second])) =
    jsonrpc.decode_body(
      "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"},"
      <> "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/x\"}]",
    )
  let assert jsonrpc.Request(jsonrpc.IntId(1), "ping", _) = first
  let assert jsonrpc.Notification("notifications/x", _) = second
}

pub fn decode_body_single_member_batch_test() {
  let assert Ok(jsonrpc.Batch([_])) =
    jsonrpc.decode_body("[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}]")
}

pub fn decode_body_empty_batch_test() {
  let assert Error(error) = jsonrpc.decode_body("[]")
  assert error.code == -32_600
}

pub fn decode_body_batch_invalid_member_test() {
  let assert Error(error) =
    jsonrpc.decode_body("[{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"ping\"}]")
  assert error.code == -32_600
}

pub fn decode_body_parse_error_test() {
  let assert Error(error) = jsonrpc.decode_body("{ not json")
  assert error.code == -32_700
}

pub fn decode_body_non_rpc_object_test() {
  let assert Error(error) = jsonrpc.decode_body("{\"jsonrpc\":\"2.0\"}")
  assert error.code == -32_600
}

// --- Error constructors ----------------------------------------------------

pub fn error_code_constants_test() {
  assert jsonrpc.parse_error_code == -32_700
  assert jsonrpc.invalid_request_code == -32_600
  assert jsonrpc.method_not_found_code == -32_601
  assert jsonrpc.invalid_params_code == -32_602
  assert jsonrpc.internal_error_code == -32_603
  assert jsonrpc.header_mismatch_code == -32_020
  assert jsonrpc.missing_client_capability_code == -32_021
  assert jsonrpc.unsupported_protocol_version_code == -32_022
}

pub fn parse_error_test() {
  let error = jsonrpc.parse_error()
  assert error.code == -32_700
  assert error.message == "Parse error"
  assert error.data == None
}

pub fn invalid_request_test() {
  let error = jsonrpc.invalid_request("bad shape")
  assert error.code == -32_600
  assert error.message == "bad shape"
  assert error.data == None
}

pub fn method_not_found_test() {
  let error = jsonrpc.method_not_found("tools/frobnicate")
  assert error.code == -32_601
  assert string.contains(error.message, "tools/frobnicate")
  assert error.data == None
}

pub fn invalid_params_test() {
  let error = jsonrpc.invalid_params("missing uri")
  assert error.code == -32_602
  assert error.message == "missing uri"
  assert error.data == None
}

pub fn internal_error_test() {
  let error = jsonrpc.internal_error("boom")
  assert error.code == -32_603
  assert error.message == "boom"
  assert error.data == None
}

pub fn header_mismatch_test() {
  let error = jsonrpc.header_mismatch("session header does not match")
  assert error.code == -32_020
  assert error.message == "session header does not match"
  assert error.data == None
}

pub fn missing_client_capability_test() {
  let error = jsonrpc.missing_client_capability("sampling")
  assert error.code == -32_021
  assert string.contains(error.message, "sampling")
  let capability = error_data(error, decode.at(["capability"], decode.string))
  assert capability == "sampling"
}

pub fn unsupported_protocol_version_some_test() {
  let error =
    jsonrpc.unsupported_protocol_version(Some("2025-06-18"), [
      "2026-07-28",
      "2026-01-01",
    ])
  assert error.code == -32_022
  let requested = error_data(error, decode.at(["requested"], decode.string))
  assert requested == "2025-06-18"
  let supported =
    error_data(error, decode.at(["supported"], decode.list(decode.string)))
  assert supported == ["2026-07-28", "2026-01-01"]
}

pub fn unsupported_protocol_version_none_test() {
  // With no requested version, data.requested is JSON null (not omitted).
  let error = jsonrpc.unsupported_protocol_version(None, ["2026-07-28"])
  assert error.code == -32_022
  let requested =
    error_data(error, decode.at(["requested"], decode.optional(decode.string)))
  assert requested == None
  let supported =
    error_data(error, decode.at(["supported"], decode.list(decode.string)))
  assert supported == ["2026-07-28"]
}

// --- Encoders --------------------------------------------------------------

pub fn response_int_id_test() {
  let encoded =
    jsonrpc.response(IntId(3), json.object([#("ok", json.bool(True))]))
  assert parse(encoded, decode.at(["jsonrpc"], decode.string)) == "2.0"
  assert parse(encoded, decode.at(["id"], decode.int)) == 3
  assert parse(encoded, decode.at(["result", "ok"], decode.bool))
}

pub fn response_string_id_test() {
  let encoded = jsonrpc.response(StringId("req-9"), json.object([]))
  assert parse(encoded, decode.at(["id"], decode.string)) == "req-9"
}

pub fn error_response_with_id_test() {
  let encoded =
    jsonrpc.error_response(Some(IntId(5)), jsonrpc.method_not_found("x/y"))
  assert parse(encoded, decode.at(["jsonrpc"], decode.string)) == "2.0"
  assert parse(encoded, decode.at(["id"], decode.int)) == 5
  assert parse(encoded, decode.at(["error", "code"], decode.int)) == -32_601
  assert string.contains(
    parse(encoded, decode.at(["error", "message"], decode.string)),
    "x/y",
  )
}

pub fn error_response_null_id_test() {
  // When the request ID could not be determined the id must be JSON null.
  let encoded = jsonrpc.error_response(None, jsonrpc.parse_error())
  assert has_field(encoded, ["id"])
  assert parse(encoded, decode.at(["id"], decode.optional(decode.int))) == None
  assert parse(encoded, decode.at(["error", "code"], decode.int)) == -32_700
}

pub fn error_response_omits_data_when_none_test() {
  let encoded = jsonrpc.error_response(Some(IntId(1)), jsonrpc.parse_error())
  assert !has_field(encoded, ["error", "data"])
}

pub fn error_response_includes_data_when_some_test() {
  let encoded =
    jsonrpc.error_response(
      Some(IntId(1)),
      jsonrpc.missing_client_capability("elicitation"),
    )
  assert parse(
      encoded,
      decode.at(["error", "data", "capability"], decode.string),
    )
    == "elicitation"
}

pub fn encode_error_test() {
  let encoded = jsonrpc.encode_error(jsonrpc.internal_error("oops"))
  assert parse(encoded, decode.at(["code"], decode.int)) == -32_603
  assert parse(encoded, decode.at(["message"], decode.string)) == "oops"
  assert !has_field(encoded, ["data"])
}

pub fn notification_encoder_test() {
  let encoded =
    jsonrpc.notification(
      "notifications/progress",
      json.object([#("progress", json.int(50))]),
    )
  assert parse(encoded, decode.at(["jsonrpc"], decode.string)) == "2.0"
  assert parse(encoded, decode.at(["method"], decode.string))
    == "notifications/progress"
  assert parse(encoded, decode.at(["params", "progress"], decode.int)) == 50
  assert !has_field(encoded, ["id"])
}

pub fn notification_round_trips_through_decoder_test() {
  let encoded = jsonrpc.notification("notifications/ping", json.object([]))
  let assert Ok(Notification(method, _)) =
    jsonrpc.decode_message(json.to_string(encoded))
  assert method == "notifications/ping"
}

pub fn encode_id_int_test() {
  let assert Ok(value) =
    json.parse(json.to_string(jsonrpc.encode_id(IntId(42))), decode.int)
  assert value == 42
}

pub fn encode_id_string_test() {
  let assert Ok(value) =
    json.parse(
      json.to_string(jsonrpc.encode_id(StringId("session-1"))),
      decode.string,
    )
  assert value == "session-1"
}
