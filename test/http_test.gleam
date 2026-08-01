//// Integration tests for the Streamable HTTP transport (2026-07-28).
////
//// Each test starts its own real mist server on a unique fixed port and
//// talks to it over TCP with gleam_httpc, so the full stack — mist request
//// parsing, header validation, dispatch, response encoding — is exercised.

import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/httpc
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleamcp
import gleamcp/args
import gleamcp/content
import gleamcp/prompt
import gleamcp/resource
import gleamcp/tool
import gleamcp/transport/streamable_http
import mist

// --- Servers under test ----------------------------------------------------

fn test_server() -> gleamcp.Server(Nil) {
  gleamcp.new("http-test-server", "1.2.3")
  |> gleamcp.instructions("A server for HTTP transport tests.")
  |> gleamcp.tool(
    tool.new("echo") |> tool.description("Echoes text back") |> tool.read_only,
    {
      use text <- args.field("text", args.string())
      use times <- args.optional("times", args.int(), default: 1)
      args.to(#(text, times))
    },
    fn(arguments, _ctx) {
      let #(text, times) = arguments
      tool.text("echo: " <> string.repeat(text, times))
    },
  )
  |> gleamcp.resource(
    resource.new(uri: "test://greeting", name: "greeting"),
    fn(_ctx) { Ok([resource.text("test://greeting", "hello")]) },
  )
  |> gleamcp.prompt(
    prompt.new("review") |> prompt.argument("file", "The file to review"),
    fn(_args, _ctx) {
      Ok(prompt.result([prompt.user(content.text("review this"))]))
    },
  )
}

/// A server whose per-request context is a username derived from the
/// bearer token; the whoami tool echoes it back so tests can prove the
/// handler saw the authenticated context.
fn auth_server() -> gleamcp.Server(String) {
  gleamcp.new("auth-server", "0.0.1")
  |> gleamcp.tool(tool.new("whoami"), args.none(), fn(_args, ctx) {
    tool.text("you are " <> ctx.data)
  })
}

const challenge = "Bearer resource_metadata=\"https://x/.well-known/oauth-protected-resource\""

fn check_bearer(
  req: request.Request(Nil),
) -> Result(String, streamable_http.Denied) {
  case streamable_http.bearer_token(req) {
    Ok("ali-token") -> Ok("ali")
    // A denial that deliberately advertises no authorization server.
    Ok("quiet-token") -> Error(streamable_http.Denied(None))
    _ -> Error(streamable_http.Denied(Some(challenge)))
  }
}

// --- Server startup --------------------------------------------------------

fn not_found() -> response.Response(mist.ResponseData) {
  response.new(404)
  |> response.set_body(mist.Bytes(bytes_tree.new()))
}

/// Start a mist server routing /mcp to the given handler, all else 404.
/// Binds an OS-assigned ephemeral port so concurrent test runs never
/// collide, and returns it. The adapter here is the one the transport's
/// module documentation tells users to write: read the body, hand over a
/// `Request(String)`, wrap the `Response(String)`.
fn serve(
  handle: fn(request.Request(String)) -> response.Response(String),
) -> Int {
  serve_limited(1024 * 1024, handle)
}

fn serve_limited(
  max_body_bytes: Int,
  handle: fn(request.Request(String)) -> response.Response(String),
) -> Int {
  serve_mist(fn(req) {
    case mist.read_body(req, max_body_bytes) {
      Ok(req) ->
        request.map(req, fn(body) {
          bit_array.to_string(body) |> result.unwrap("")
        })
        |> handle
        |> response.map(fn(body) { mist.Bytes(bytes_tree.from_string(body)) })
      Error(_) ->
        response.new(413)
        |> response.set_body(mist.Bytes(bytes_tree.new()))
    }
  })
}

fn serve_mist(
  handle: fn(request.Request(mist.Connection)) ->
    response.Response(mist.ResponseData),
) -> Int {
  let bound = process.new_subject()
  let assert Ok(_) =
    mist.new(fn(req) {
      case request.path_segments(req) {
        ["mcp"] -> handle(req)
        _ -> not_found()
      }
    })
    |> mist.port(0)
    |> mist.after_start(fn(port, _scheme, _ip) { process.send(bound, port) })
    |> mist.start
  let assert Ok(port) = process.receive(bound, 5000)
  port
}

fn start_default() -> Int {
  let server = test_server()
  serve(streamable_http.handle(server, _))
}

fn start_with(config: streamable_http.Config(Nil)) -> Int {
  let server = test_server()
  serve(streamable_http.handle_with(server, _, config))
}

fn start_modern_only() -> Int {
  let server = test_server() |> gleamcp.modern_only
  serve(streamable_http.handle(server, _))
}

fn start_auth() -> Int {
  let server = auth_server()
  serve(fn(req) {
    streamable_http.handle_with(
      server,
      req,
      streamable_http.authenticated(check_bearer),
    )
  })
}

// --- HTTP client helpers ---------------------------------------------------

fn base_request(port: Int) -> request.Request(String) {
  request.new()
  |> request.set_scheme(http.Http)
  |> request.set_host("127.0.0.1")
  |> request.set_port(port)
  |> request.set_path("/mcp")
  |> request.set_body("")
}

fn send(req: request.Request(String)) -> response.Response(String) {
  retry_send(req, 50)
}

fn retry_send(
  req: request.Request(String),
  attempts: Int,
) -> response.Response(String) {
  case httpc.send(req), attempts {
    Ok(resp), _ -> resp
    Error(_), 0 -> panic as "HTTP request kept failing"
    Error(_), _ -> {
      process.sleep(10)
      retry_send(req, attempts - 1)
    }
  }
}

fn post(
  port: Int,
  headers: List(#(String, String)),
  body: String,
) -> response.Response(String) {
  let req =
    base_request(port)
    |> request.set_method(http.Post)
    |> request.set_body(body)
  list.fold(headers, req, fn(req, header) {
    request.set_header(req, header.0, header.1)
  })
  |> send
}

/// The two headers every MCP request must carry.
fn valid_headers(method: String) -> List(#(String, String)) {
  [#("mcp-protocol-version", "2026-07-28"), #("mcp-method", method)]
}

/// The three headers required for named requests (tools/call, prompts/get,
/// resources/read).
fn named_headers(method: String, name: String) -> List(#(String, String)) {
  [#("mcp-name", name), ..valid_headers(method)]
}

/// The `=?base64?...?=` sentinel encoding of a header value.
fn sentinel(value: String) -> String {
  "=?base64?"
  <> bit_array.base64_encode(bit_array.from_string(value), True)
  <> "?="
}

// --- Body builders ---------------------------------------------------------

fn rpc_versioned(
  id: Int,
  method: String,
  params: String,
  version: String,
) -> String {
  "{\"jsonrpc\":\"2.0\",\"id\":"
  <> int.to_string(id)
  <> ",\"method\":\""
  <> method
  <> "\",\"params\":{"
  <> params
  <> "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\""
  <> version
  <> "\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}"
}

/// A valid request body; `params` is either empty or JSON fields ending in
/// a trailing comma, before the standard _meta block.
fn rpc(id: Int, method: String, params: String) -> String {
  rpc_versioned(id, method, params, "2026-07-28")
}

fn echo_call(id: Int) -> String {
  rpc(id, "tools/call", "\"name\":\"echo\",\"arguments\":{\"text\":\"hi\"},")
}

/// A legacy request body: no `_meta` at all. `params` is a complete list of
/// JSON fields with no trailing comma.
fn legacy_rpc(id: Int, method: String, params: String) -> String {
  "{\"jsonrpc\":\"2.0\",\"id\":"
  <> int.to_string(id)
  <> ",\"method\":\""
  <> method
  <> "\",\"params\":{"
  <> params
  <> "}}"
}

/// The legacy opening handshake, as every shipping client still sends it.
fn initialize_body(id: Int, version: String) -> String {
  legacy_rpc(
    id,
    "initialize",
    "\"protocolVersion\":\""
      <> version
      <> "\",\"capabilities\":{},"
      <> "\"clientInfo\":{\"name\":\"claude-code\",\"version\":\"1.0.0\"}",
  )
}

/// The one header a legacy client sends after `initialize` — and the only
/// one it knows about.
fn legacy_headers(version: String) -> List(#(String, String)) {
  [#("mcp-protocol-version", version)]
}

// --- Response decoding helpers ---------------------------------------------

fn decode_body(
  resp: response.Response(String),
  decoder: decode.Decoder(a),
) -> a {
  let assert Ok(value) = json.parse(resp.body, decoder)
  value
}

fn error_code(resp: response.Response(String)) -> Int {
  decode_body(resp, decode.at(["error", "code"], decode.int))
}

fn result_type(resp: response.Response(String)) -> String {
  decode_body(resp, decode.at(["result", "resultType"], decode.string))
}

fn first_text(resp: response.Response(String), path: List(String)) -> String {
  let texts =
    decode_body(
      resp,
      decode.at(path, decode.list(decode.at(["text"], decode.string))),
    )
  let assert [first, ..] = texts
  first
}

// --- Method gating ---------------------------------------------------------

pub fn get_returns_405_test() {
  let port = start_default()
  let resp =
    base_request(port)
    |> request.set_method(http.Get)
    |> send
  assert resp.status == 405
  assert response.get_header(resp, "allow") == Ok("POST")
  assert resp.body == ""
}

pub fn delete_returns_405_test() {
  let port = start_default()
  let resp =
    base_request(port)
    |> request.set_method(http.Delete)
    |> send
  assert resp.status == 405
  assert response.get_header(resp, "allow") == Ok("POST")
}

pub fn put_returns_405_test() {
  let port = start_default()
  let resp =
    base_request(port)
    |> request.set_method(http.Put)
    |> request.set_body(echo_call(1))
    |> send
  assert resp.status == 405
  assert response.get_header(resp, "allow") == Ok("POST")
}

pub fn unknown_path_is_404_test() {
  // The router around the transport, not the transport itself: only /mcp
  // is mounted.
  let port = start_default()
  let resp =
    base_request(port)
    |> request.set_method(http.Post)
    |> request.set_path("/other")
    |> request.set_body(echo_call(1))
    |> send
  assert resp.status == 404
  assert resp.body == ""
}

// --- Happy paths -----------------------------------------------------------

pub fn tools_call_ok_test() {
  let port = start_default()
  let resp = post(port, named_headers("tools/call", "echo"), echo_call(1))
  assert resp.status == 200
  assert response.get_header(resp, "content-type") == Ok("application/json")
  assert result_type(resp) == "complete"
  assert first_text(resp, ["result", "content"]) == "echo: hi"
}

pub fn tools_call_with_arguments_test() {
  let port = start_default()
  let body =
    rpc(
      1,
      "tools/call",
      "\"name\":\"echo\",\"arguments\":{\"text\":\"hi\",\"times\":2},",
    )
  let resp = post(port, named_headers("tools/call", "echo"), body)
  assert resp.status == 200
  assert first_text(resp, ["result", "content"]) == "echo: hihi"
}

pub fn tools_list_ok_test() {
  // No Mcp-Name header is required for list methods.
  let port = start_default()
  let resp = post(port, valid_headers("tools/list"), rpc(1, "tools/list", ""))
  assert resp.status == 200
  let names =
    decode_body(
      resp,
      decode.at(
        ["result", "tools"],
        decode.list(decode.at(["name"], decode.string)),
      ),
    )
  assert names == ["echo"]
}

pub fn resources_read_ok_test() {
  let port = start_default()
  let resp =
    post(
      port,
      named_headers("resources/read", "test://greeting"),
      rpc(1, "resources/read", "\"uri\":\"test://greeting\","),
    )
  assert resp.status == 200
  assert first_text(resp, ["result", "contents"]) == "hello"
}

pub fn prompts_get_ok_test() {
  let port = start_default()
  let resp =
    post(
      port,
      named_headers("prompts/get", "review"),
      rpc(1, "prompts/get", "\"name\":\"review\","),
    )
  assert resp.status == 200
  let texts =
    decode_body(
      resp,
      decode.at(
        ["result", "messages"],
        decode.list(decode.at(["content", "text"], decode.string)),
      ),
    )
  assert texts == ["review this"]
}

pub fn prompts_list_ok_test() {
  let port = start_default()
  let resp =
    post(port, valid_headers("prompts/list"), rpc(1, "prompts/list", ""))
  assert resp.status == 200
  let names =
    decode_body(
      resp,
      decode.at(
        ["result", "prompts"],
        decode.list(decode.at(["name"], decode.string)),
      ),
    )
  assert names == ["review"]
}

pub fn resources_list_ok_test() {
  let port = start_default()
  let resp =
    post(port, valid_headers("resources/list"), rpc(1, "resources/list", ""))
  assert resp.status == 200
  let uris =
    decode_body(
      resp,
      decode.at(
        ["result", "resources"],
        decode.list(decode.at(["uri"], decode.string)),
      ),
    )
  assert uris == ["test://greeting"]
}

pub fn server_discover_ok_test() {
  let port = start_default()
  let resp =
    post(port, valid_headers("server/discover"), rpc(1, "server/discover", ""))
  assert resp.status == 200
  let versions =
    decode_body(
      resp,
      decode.at(["result", "supportedVersions"], decode.list(decode.string)),
    )
  assert versions == ["2026-07-28"]
}

// --- Application-level errors ride HTTP 200 --------------------------------

pub fn unknown_tool_is_http_200_test() {
  let port = start_default()
  let resp =
    post(
      port,
      named_headers("tools/call", "nope"),
      rpc(1, "tools/call", "\"name\":\"nope\",\"arguments\":{},"),
    )
  assert resp.status == 200
  assert error_code(resp) == -32_602
}

pub fn tool_error_result_is_http_200_test() {
  // Missing required argument: the tool reports isError in a successful
  // JSON-RPC result, so HTTP stays 200.
  let port = start_default()
  let resp =
    post(
      port,
      named_headers("tools/call", "echo"),
      rpc(1, "tools/call", "\"name\":\"echo\",\"arguments\":{},"),
    )
  assert resp.status == 200
  let is_error =
    decode_body(resp, decode.at(["result", "isError"], decode.bool))
  assert is_error
}

pub fn unknown_prompt_is_http_200_test() {
  let port = start_default()
  let resp =
    post(
      port,
      named_headers("prompts/get", "nope"),
      rpc(1, "prompts/get", "\"name\":\"nope\","),
    )
  assert resp.status == 200
  assert error_code(resp) == -32_602
}

pub fn unknown_resource_is_http_200_test() {
  let port = start_default()
  let resp =
    post(
      port,
      named_headers("resources/read", "test://nope"),
      rpc(1, "resources/read", "\"uri\":\"test://nope\","),
    )
  assert resp.status == 200
  assert error_code(resp) == -32_602
}

pub fn malformed_params_is_http_200_test() {
  // tools/call without a name in the body: header validation has nothing
  // to compare against, so the dispatcher reports invalid params over a
  // successful HTTP exchange.
  let port = start_default()
  let resp = post(port, valid_headers("tools/call"), rpc(1, "tools/call", ""))
  assert resp.status == 200
  assert error_code(resp) == -32_602
}

// --- Unknown methods get 404 -----------------------------------------------

pub fn unknown_method_is_404_test() {
  // 404 by specification, so legacy clients can tell a modern server from
  // an old HTTP+SSE deployment.
  let port = start_default()
  let resp =
    post(port, valid_headers("nope/nothing"), rpc(1, "nope/nothing", ""))
  assert resp.status == 404
  assert error_code(resp) == -32_601
}

pub fn tasks_without_manager_is_404_test() {
  // The test server has no task manager, so tasks/* is method-not-found.
  let port = start_default()
  let resp =
    post(
      port,
      valid_headers("tasks/get"),
      rpc(1, "tasks/get", "\"taskId\":\"task_x\","),
    )
  assert resp.status == 404
  assert error_code(resp) == -32_601
}

// --- Protocol version validation -------------------------------------------

pub fn unsupported_version_test() {
  // Header and body agree on 2025-06-18, which this server does not
  // serve: -32022 with the supported list in error data.
  let port = start_default()
  let resp =
    post(
      port,
      [#("mcp-protocol-version", "2025-06-18"), #("mcp-method", "tools/list")],
      rpc_versioned(1, "tools/list", "", "2025-06-18"),
    )
  assert resp.status == 400
  assert error_code(resp) == -32_022
  let supported =
    decode_body(
      resp,
      decode.at(["error", "data", "supported"], decode.list(decode.string)),
    )
  assert supported == ["2026-07-28"]
}

pub fn version_mismatch_test() {
  // Header says 2026-07-28, body says 2025-06-18: HeaderMismatch, not
  // UnsupportedProtocolVersion.
  let port = start_default()
  let resp =
    post(
      port,
      valid_headers("tools/list"),
      rpc_versioned(1, "tools/list", "", "2025-06-18"),
    )
  assert resp.status == 400
  assert error_code(resp) == -32_020
}

pub fn missing_version_header_test() {
  let port = start_default()
  let resp =
    post(port, [#("mcp-method", "tools/list")], rpc(1, "tools/list", ""))
  assert resp.status == 400
  assert error_code(resp) == -32_020
}

pub fn body_without_version_test() {
  // The header is present but the body carries no _meta protocol version,
  // so they cannot match.
  let port = start_default()
  let body =
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{}}"
  let resp = post(port, valid_headers("tools/list"), body)
  assert resp.status == 400
  assert error_code(resp) == -32_020
}

// --- Mcp-Method validation -------------------------------------------------

pub fn missing_method_header_test() {
  let port = start_default()
  let resp =
    post(
      port,
      [#("mcp-protocol-version", "2026-07-28")],
      rpc(1, "tools/list", ""),
    )
  assert resp.status == 400
  assert error_code(resp) == -32_020
}

pub fn method_header_mismatch_test() {
  let port = start_default()
  let resp = post(port, valid_headers("tools/list"), echo_call(1))
  assert resp.status == 400
  assert error_code(resp) == -32_020
}

// --- Mcp-Name validation ---------------------------------------------------

pub fn missing_name_header_tools_call_test() {
  let port = start_default()
  let resp = post(port, valid_headers("tools/call"), echo_call(1))
  assert resp.status == 400
  assert error_code(resp) == -32_020
}

pub fn name_header_mismatch_test() {
  let port = start_default()
  let resp = post(port, named_headers("tools/call", "other"), echo_call(1))
  assert resp.status == 400
  assert error_code(resp) == -32_020
}

pub fn missing_name_header_prompts_get_test() {
  let port = start_default()
  let resp =
    post(
      port,
      valid_headers("prompts/get"),
      rpc(1, "prompts/get", "\"name\":\"review\","),
    )
  assert resp.status == 400
  assert error_code(resp) == -32_020
}

pub fn missing_name_header_resources_read_test() {
  // resources/read mirrors params.uri in Mcp-Name.
  let port = start_default()
  let resp =
    post(
      port,
      valid_headers("resources/read"),
      rpc(1, "resources/read", "\"uri\":\"test://greeting\","),
    )
  assert resp.status == 400
  assert error_code(resp) == -32_020
}

pub fn name_header_base64_sentinel_test() {
  // A base64 sentinel is decoded before comparison, even when the plain
  // value would have been header-safe.
  let port = start_default()
  let resp =
    post(port, named_headers("tools/call", sentinel("echo")), echo_call(1))
  assert resp.status == 200
  assert first_text(resp, ["result", "content"]) == "echo: hi"
}

pub fn name_header_base64_wrong_value_test() {
  // Valid base64, wrong decoded value.
  let port = start_default()
  let resp =
    post(port, named_headers("tools/call", sentinel("wrong")), echo_call(1))
  assert resp.status == 400
  assert error_code(resp) == -32_020
}

pub fn name_header_invalid_base64_test() {
  // Undecodable base64 falls back to the literal value, which mismatches.
  let port = start_default()
  let resp =
    post(port, named_headers("tools/call", "=?base64?!!!?="), echo_call(1))
  assert resp.status == 400
  assert error_code(resp) == -32_020
}

pub fn resources_read_base64_uri_test() {
  // URIs contain characters like "://" that some header pipelines dislike;
  // the sentinel encoding of the uri must be accepted.
  let port = start_default()
  let resp =
    post(
      port,
      named_headers("resources/read", sentinel("test://greeting")),
      rpc(1, "resources/read", "\"uri\":\"test://greeting\","),
    )
  assert resp.status == 200
  assert first_text(resp, ["result", "contents"]) == "hello"
}

// --- Request IDs in transport errors ---------------------------------------

pub fn error_id_propagated_test() {
  // Header validation failures echo the request id, which was decodable.
  let port = start_default()
  let resp = post(port, valid_headers("tools/call"), echo_call(7))
  assert resp.status == 400
  assert decode_body(resp, decode.at(["id"], decode.int)) == 7
}

pub fn string_id_round_trip_test() {
  let port = start_default()
  let body =
    "{\"jsonrpc\":\"2.0\",\"id\":\"abc-1\",\"method\":\"tools/list\",\"params\":{"
    <> "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}"
  let resp = post(port, valid_headers("tools/list"), body)
  assert resp.status == 200
  assert decode_body(resp, decode.at(["id"], decode.string)) == "abc-1"
}

pub fn parse_error_id_is_null_test() {
  let port = start_default()
  let resp = post(port, valid_headers("tools/list"), "not json")
  assert resp.status == 400
  assert decode_body(resp, decode.at(["id"], decode.optional(decode.int)))
    == None
}

// --- Notifications ---------------------------------------------------------

pub fn notification_is_202_test() {
  // Notifications need no MCP headers at all; acknowledged with an empty
  // 202.
  let port = start_default()
  let resp =
    post(
      port,
      [],
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{}}",
    )
  assert resp.status == 202
  assert resp.body == ""
}

pub fn notification_unknown_method_is_202_test() {
  let port = start_default()
  let resp =
    post(
      port,
      [],
      "{\"jsonrpc\":\"2.0\",\"method\":\"wat/ever\",\"params\":{}}",
    )
  assert resp.status == 202
  assert resp.body == ""
}

pub fn notification_ignores_header_mismatch_test() {
  // Header validation only applies to requests; a notification carrying a
  // contradictory Mcp-Method is still accepted.
  let port = start_default()
  let resp =
    post(
      port,
      valid_headers("tools/list"),
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{}}",
    )
  assert resp.status == 202
}

pub fn request_without_headers_is_400_test() {
  // The same body with an id is a request, and requests need the headers.
  let port = start_default()
  let resp = post(port, [], rpc(1, "tools/list", ""))
  assert resp.status == 400
  assert error_code(resp) == -32_020
}

// --- Body decoding errors --------------------------------------------------

pub fn parse_error_test() {
  let port = start_default()
  let resp = post(port, valid_headers("tools/list"), "{ not json")
  assert resp.status == 400
  assert response.get_header(resp, "content-type") == Ok("application/json")
  assert error_code(resp) == -32_700
}

pub fn empty_body_test() {
  let port = start_default()
  let resp = post(port, valid_headers("tools/list"), "")
  assert resp.status == 400
  assert error_code(resp) == -32_700
}

pub fn non_rpc_json_test() {
  // Valid JSON that is not a JSON-RPC message: invalid request, not parse
  // error.
  let port = start_default()
  let resp = post(port, valid_headers("tools/list"), "{\"jsonrpc\":\"2.0\"}")
  assert resp.status == 400
  assert error_code(resp) == -32_600
}

// --- Legacy clients over HTTP (dual-era) -----------------------------------

fn tool_names(resp: response.Response(String)) -> List(String) {
  decode_body(
    resp,
    decode.at(
      ["result", "tools"],
      decode.list(decode.at(["name"], decode.string)),
    ),
  )
}

pub fn legacy_initialize_without_headers_test() {
  // The opening handshake carries no MCP headers at all: the client has
  // agreed no version yet, and its era predates these headers entirely.
  let port = start_default()
  let resp = post(port, [], initialize_body(0, "2025-06-18"))
  assert resp.status == 200
  let version =
    decode_body(resp, decode.at(["result", "protocolVersion"], decode.string))
  assert version == "2025-06-18"
}

pub fn legacy_initialized_notification_test() {
  let port = start_default()
  let resp =
    post(
      port,
      legacy_headers("2025-06-18"),
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
    )
  assert resp.status == 202
}

pub fn legacy_tools_list_without_method_header_test() {
  // After initialize a legacy client sends MCP-Protocol-Version, but has
  // never heard of Mcp-Method: the modern header checks must not apply.
  let port = start_default()
  let resp =
    post(port, legacy_headers("2025-06-18"), legacy_rpc(1, "tools/list", ""))
  assert resp.status == 200
  assert tool_names(resp) == ["echo"]
}

pub fn legacy_tools_call_without_name_header_test() {
  let port = start_default()
  let resp =
    post(
      port,
      legacy_headers("2025-06-18"),
      legacy_rpc(
        1,
        "tools/call",
        "\"name\":\"echo\",\"arguments\":{\"text\":\"hi\"}",
      ),
    )
  assert resp.status == 200
  assert first_text(resp, ["result", "content"]) == "echo: hi"
}

pub fn legacy_request_without_version_header_test() {
  // Revisions before 2025-06-18 did not require the header either.
  let port = start_default()
  let resp = post(port, [], legacy_rpc(1, "tools/list", ""))
  assert resp.status == 200
  assert tool_names(resp) == ["echo"]
}

pub fn legacy_ping_test() {
  let port = start_default()
  let resp = post(port, legacy_headers("2025-06-18"), legacy_rpc(1, "ping", ""))
  assert resp.status == 200
}

pub fn legacy_unknown_method_is_200_test() {
  // 404 tells a modern client it reached a modern server; to a legacy one
  // it reads as a session that no longer exists, so it must stay 200.
  let port = start_default()
  let resp =
    post(port, legacy_headers("2025-06-18"), legacy_rpc(1, "nope/nothing", ""))
  assert resp.status == 200
  assert error_code(resp) == -32_601
}

pub fn legacy_full_handshake_sequence_test() {
  // The whole opening sequence a shipping client performs, in order,
  // against one server: initialize, initialized, then real work.
  let port = start_default()
  let init = post(port, [], initialize_body(0, "2025-06-18"))
  assert init.status == 200
  let capabilities =
    decode_body(
      init,
      decode.at(
        ["result", "capabilities"],
        decode.dict(decode.string, decode.dynamic),
      ),
    )
  assert list.sort(dict.keys(capabilities), string.compare)
    == ["prompts", "resources", "tools"]

  let ack =
    post(
      port,
      legacy_headers("2025-06-18"),
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
    )
  assert ack.status == 202

  let listed =
    post(port, legacy_headers("2025-06-18"), legacy_rpc(1, "tools/list", ""))
  assert listed.status == 200
  assert tool_names(listed) == ["echo"]

  let called =
    post(
      port,
      legacy_headers("2025-06-18"),
      legacy_rpc(
        2,
        "tools/call",
        "\"name\":\"echo\",\"arguments\":{\"text\":\"hi\"}",
      ),
    )
  assert called.status == 200
  assert first_text(called, ["result", "content"]) == "echo: hi"
}

pub fn modern_client_is_unaffected_by_legacy_support_test() {
  // The modern path still validates every header, on the same endpoint.
  let port = start_default()
  assert post(port, named_headers("tools/call", "echo"), echo_call(1)).status
    == 200
  assert post(port, valid_headers("tools/call"), echo_call(1)).status == 400
}

// --- JSON-RPC batching over HTTP (2025-03-26) ------------------------------

fn batch(members: List(String)) -> String {
  "[" <> string.join(members, ",") <> "]"
}

fn response_ids(resp: response.Response(String)) -> List(Int) {
  decode_body(resp, decode.list(decode.at(["id"], decode.int)))
}

pub fn batch_over_http_test() {
  // 2025-03-26 requires servers to accept batches, and its clients send
  // none of the modern headers.
  let port = start_default()
  let resp =
    post(
      port,
      [],
      batch([legacy_rpc(1, "tools/list", ""), legacy_rpc(2, "prompts/list", "")]),
    )
  assert resp.status == 200
  assert response.get_header(resp, "content-type") == Ok("application/json")
  assert response_ids(resp) == [1, 2]
}

pub fn batch_with_legacy_version_header_test() {
  let port = start_default()
  let resp =
    post(
      port,
      legacy_headers("2025-03-26"),
      batch([legacy_rpc(1, "tools/list", "")]),
    )
  assert resp.status == 200
  assert response_ids(resp) == [1]
}

pub fn batch_of_only_notifications_is_202_test() {
  let port = start_default()
  let resp =
    post(
      port,
      [],
      batch([
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{}}",
      ]),
    )
  assert resp.status == 202
  assert resp.body == ""
}

pub fn batch_member_error_stays_http_200_test() {
  // Per-member errors ride inside the array; only a body the server will
  // not answer at all is a 4xx.
  let port = start_default()
  let resp =
    post(
      port,
      [],
      batch([
        legacy_rpc(1, "tools/list", ""),
        legacy_rpc(2, "nope/nothing", ""),
      ]),
    )
  assert resp.status == 200
  assert response_ids(resp) == [1, 2]
}

pub fn batch_with_modern_version_header_is_400_test() {
  // A modern MCP-Protocol-Version header on an array: whatever the body
  // looks like, the caller is not a 2025-03-26 client.
  let port = start_default()
  let resp =
    post(
      port,
      [#("mcp-protocol-version", "2026-07-28")],
      batch([legacy_rpc(1, "tools/list", "")]),
    )
  assert resp.status == 400
  assert error_code(resp) == -32_020
}

pub fn empty_batch_over_http_is_400_test() {
  let port = start_default()
  let resp = post(port, [], "[]")
  assert resp.status == 400
  assert error_code(resp) == -32_600
}

pub fn modern_only_rejects_batch_test() {
  let port = start_modern_only()
  let resp = post(port, [], batch([legacy_rpc(1, "tools/list", "")]))
  assert resp.status == 400
  assert error_code(resp) == -32_600
}

// --- modern_only: refusing the legacy era ----------------------------------

pub fn modern_only_rejects_legacy_initialize_test() {
  let port = start_modern_only()
  let resp = post(port, [], initialize_body(0, "2025-06-18"))
  assert resp.status == 400
  assert error_code(resp) == -32_022
}

pub fn modern_only_error_names_supported_versions_test() {
  // A legacy client cannot fall forward, so this message is the only
  // diagnostic a human ever sees: it must name the versions on offer.
  let port = start_modern_only()
  let resp = post(port, [], initialize_body(0, "2025-06-18"))
  let message =
    decode_body(resp, decode.at(["error", "message"], decode.string))
  assert string.contains(message, "2026-07-28")
}

pub fn modern_only_still_serves_modern_test() {
  let port = start_modern_only()
  let resp = post(port, named_headers("tools/call", "echo"), echo_call(1))
  assert resp.status == 200
  assert first_text(resp, ["result", "content"]) == "echo: hi"
}

// --- Origin policy ---------------------------------------------------------

pub fn any_origin_accepts_origin_test() {
  let port = start_default()
  let resp =
    post(
      port,
      [
        #("origin", "http://anywhere.example"),
        ..named_headers("tools/call", "echo")
      ],
      echo_call(1),
    )
  assert resp.status == 200
}

pub fn any_origin_accepts_absent_origin_test() {
  let port = start_default()
  let resp = post(port, named_headers("tools/call", "echo"), echo_call(1))
  assert resp.status == 200
}

fn allowlist_config() -> streamable_http.Config(Nil) {
  streamable_http.Config(
    origin: streamable_http.AllowOrigins(["http://ok.example"]),
    authenticate: fn(_) { Ok(Nil) },
  )
}

pub fn allowlist_matching_origin_test() {
  let port = start_with(allowlist_config())
  let resp =
    post(
      port,
      [#("origin", "http://ok.example"), ..named_headers("tools/call", "echo")],
      echo_call(1),
    )
  assert resp.status == 200
}

pub fn allowlist_rejects_origin_test() {
  let port = start_with(allowlist_config())
  let resp =
    post(
      port,
      [
        #("origin", "http://evil.example"),
        ..named_headers("tools/call", "echo")
      ],
      echo_call(1),
    )
  assert resp.status == 403
  assert error_code(resp) == -32_600
}

pub fn allowlist_accepts_absent_origin_test() {
  // Non-browser MCP clients send no Origin; that must always pass.
  let port = start_with(allowlist_config())
  let resp = post(port, named_headers("tools/call", "echo"), echo_call(1))
  assert resp.status == 200
}

pub fn allowlist_method_gate_first_test() {
  // The method check runs before origin validation: a GET from a
  // disallowed origin is 405, not 403.
  let port = start_with(allowlist_config())
  let resp =
    base_request(port)
    |> request.set_method(http.Get)
    |> request.set_header("origin", "http://evil.example")
    |> send
  assert resp.status == 405
}

// --- Authentication --------------------------------------------------------

fn whoami_call() -> String {
  rpc(1, "tools/call", "\"name\":\"whoami\",\"arguments\":{},")
}

fn whoami_headers() -> List(#(String, String)) {
  named_headers("tools/call", "whoami")
}

pub fn auth_missing_header_test() {
  let port = start_auth()
  let resp = post(port, whoami_headers(), whoami_call())
  assert resp.status == 401
  assert response.get_header(resp, "www-authenticate") == Ok(challenge)
  assert error_code(resp) == -32_600
}

pub fn auth_wrong_scheme_test() {
  let port = start_auth()
  let resp =
    post(
      port,
      [#("authorization", "Basic abc"), ..whoami_headers()],
      whoami_call(),
    )
  assert resp.status == 401
}

pub fn auth_wrong_token_test() {
  let port = start_auth()
  let resp =
    post(
      port,
      [#("authorization", "Bearer nope"), ..whoami_headers()],
      whoami_call(),
    )
  assert resp.status == 401
  assert response.get_header(resp, "www-authenticate") == Ok(challenge)
}

pub fn auth_denied_without_challenge_test() {
  // Denied(None): 401 with no WWW-Authenticate header at all.
  let port = start_auth()
  let resp =
    post(
      port,
      [#("authorization", "Bearer quiet-token"), ..whoami_headers()],
      whoami_call(),
    )
  assert resp.status == 401
  assert response.get_header(resp, "www-authenticate") == Error(Nil)
}

pub fn auth_valid_token_test() {
  // The handler sees the context the authenticate hook derived.
  let port = start_auth()
  let resp =
    post(
      port,
      [#("authorization", "Bearer ali-token"), ..whoami_headers()],
      whoami_call(),
    )
  assert resp.status == 200
  assert first_text(resp, ["result", "content"]) == "you are ali"
}

pub fn auth_runs_before_body_test() {
  // Authentication precedes body processing: garbage body without
  // credentials is 401, not 400.
  let port = start_auth()
  let resp = post(port, [], "total garbage")
  assert resp.status == 401
}

pub fn auth_then_header_validation_test() {
  // With valid credentials, ordinary header validation still applies.
  let port = start_auth()
  let resp = post(port, [#("authorization", "Bearer ali-token")], whoami_call())
  assert resp.status == 400
  assert error_code(resp) == -32_020
}

// --- Body size limit -------------------------------------------------------

/// A server whose adapter enforces a 100-byte body limit. Body limits
/// belong to the adapter, which answers 413 for oversized bodies.
fn start_tiny() -> Int {
  serve_limited(100, streamable_http.handle(test_server(), _))
}

pub fn oversized_body_test() {
  let port = start_tiny()
  let body =
    rpc(
      1,
      "tools/call",
      "\"name\":\"echo\",\"arguments\":{\"text\":\""
        <> string.repeat("x", 300)
        <> "\"},",
    )
  let resp = post(port, named_headers("tools/call", "echo"), body)
  assert resp.status == 413
}

pub fn body_within_limit_test() {
  // A small notification fits under the same limit.
  let port = start_tiny()
  let resp = post(port, [], "{\"jsonrpc\":\"2.0\",\"method\":\"ping\"}")
  assert resp.status == 202
}

// --- Header name case-insensitivity ----------------------------------------

pub fn header_names_case_insensitive_test() {
  // gleam/http's set_header lowercases names, so build the raw header list
  // directly; erlang httpc sends the names verbatim and mist lowercases on
  // receipt.
  let port = start_default()
  let req =
    base_request(port)
    |> request.set_method(http.Post)
    |> request.set_body(echo_call(1))
  let req =
    request.Request(..req, headers: [
      #("MCP-Protocol-Version", "2026-07-28"),
      #("mCp-MeThOd", "tools/call"),
      #("MCP-NAME", "echo"),
    ])
  let resp = send(req)
  assert resp.status == 200
  assert first_text(resp, ["result", "content"]) == "echo: hi"
}
