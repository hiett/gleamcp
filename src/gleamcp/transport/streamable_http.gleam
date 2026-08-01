//// The Streamable HTTP transport binding (2026-07-28 revision): one
//// endpoint, POST only, no sessions, each request answered with a single
//// JSON object. Validates `Origin` against DNS rebinding and the
//// `MCP-Protocol-Version`/`Mcp-Method`/`Mcp-Name` headers against the
//// request body.
////
//// The endpoint is dual-era. A request whose body declares no protocol
//// version comes from a client that opens with the legacy `initialize`
//// handshake, which predates these headers; it is passed through to the
//// server unvalidated and answered under legacy semantics, as is a
//// JSON-RPC batch, which only the 2025-03-26 revision defines. See
//// `gleamcp.legacy_versions`, and `gleamcp.modern_only` to refuse them.
////
//// Built on `gleam/http` alone: `handle` turns a `Request(String)` into a
//// `Response(String)`, so any web server that can read a body into a
//// string can serve it. A mist adapter looks like this — read the body,
//// hand over the request, wrap the response:
////
//// ```gleam
//// fn handler(req: Request(mist.Connection)) -> Response(mist.ResponseData) {
////   case request.path_segments(req) {
////     ["mcp"] ->
////       case mist.read_body(req, 1024 * 1024) {
////         Ok(req) ->
////           request.map(req, fn(body) {
////             bit_array.to_string(body) |> result.unwrap("")
////           })
////           |> streamable_http.handle(server, _)
////           |> response.map(fn(body) {
////             mist.Bytes(bytes_tree.from_string(body))
////           })
////         Error(_) ->
////           response.new(413)
////           |> response.set_body(mist.Bytes(bytes_tree.new()))
////       }
////     _ -> not_found()
////   }
//// }
//// ```
////
//// Body size limits are the adapter's job, as is returning 413 when a
//// body is over its limit.

import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleamcp.{type Server}
import gleamcp/context
import gleamcp/jsonrpc

/// Which `Origin` header values to accept. Browsers set `Origin` on
/// cross-site requests; validating it prevents DNS rebinding attacks
/// against locally-running servers. Non-browser MCP clients typically send
/// no `Origin` at all, which is always accepted.
pub type OriginPolicy {
  AnyOrigin
  AllowOrigins(List(String))
}

pub type Config(ctx) {
  Config(
    origin: OriginPolicy,
    /// Authentication hook: turn the request's credentials (see
    /// `bearer_token`) into the `Context.data` value handlers receive, or
    /// return `Denied` to reject with 401. Receives the request without
    /// its body, so adapters may authenticate before reading one.
    authenticate: fn(Request(Nil)) -> Result(ctx, Denied),
  )
}

/// A rejected request. `www_authenticate`, when given, is sent as the
/// `WWW-Authenticate` header so OAuth-capable clients can discover your
/// authorization server — for example:
/// `Bearer resource_metadata="https://example.com/.well-known/oauth-protected-resource"`
pub type Denied {
  Denied(www_authenticate: Option(String))
}

/// Accept any origin and any caller. For servers whose handlers need no
/// per-request context.
pub fn default_config() -> Config(Nil) {
  Config(origin: AnyOrigin, authenticate: fn(_) { Ok(Nil) })
}

/// A default-shaped config with the given authentication hook.
pub fn authenticated(
  authenticate: fn(Request(Nil)) -> Result(ctx, Denied),
) -> Config(ctx) {
  Config(origin: AnyOrigin, authenticate:)
}

/// The request's `Authorization: Bearer` token, if any.
pub fn bearer_token(req: Request(a)) -> Result(String, Nil) {
  use header <- result.try(request.get_header(req, "authorization"))
  case header {
    "Bearer " <> token -> Ok(token)
    _ -> Error(Nil)
  }
}

/// Handle a request to the MCP endpoint with the default configuration.
pub fn handle(server: Server(Nil), req: Request(String)) -> Response(String) {
  handle_with(server, req, default_config())
}

/// Handle a request to the MCP endpoint.
pub fn handle_with(
  server: Server(ctx),
  req: Request(String),
  config: Config(ctx),
) -> Response(String) {
  case req.method {
    http.Post ->
      case check_origin(req, config.origin) {
        Ok(Nil) -> handle_post(server, req, config)
        Error(Nil) ->
          error_response(
            403,
            None,
            jsonrpc.invalid_request("Origin not allowed"),
          )
      }
    // Legacy transports used GET for SSE streams and DELETE to end
    // sessions; neither exists in this revision.
    _ -> response.new(405) |> response.set_header("allow", "POST")
  }
}

type Rejection =
  #(Int, Option(jsonrpc.Id), jsonrpc.RpcError)

/// A message the server answered, and the era it came from — which decides
/// how the outcome maps onto an HTTP status.
type Handled {
  Handled(outcome: gleamcp.Outcome, legacy: Bool)
}

fn handle_post(
  server: Server(ctx),
  req: Request(String),
  config: Config(ctx),
) -> Response(String) {
  case config.authenticate(request.set_body(req, Nil)) {
    Error(denied) -> unauthorized(denied)
    Ok(data) ->
      case post_outcome(server, req, data) {
        Ok(handled) -> respond(handled)
        Error(#(status, id, error)) -> error_response(status, id, error)
      }
  }
}

fn unauthorized(denied: Denied) -> Response(String) {
  let response =
    error_response(401, None, jsonrpc.invalid_request("Unauthorized"))
  case denied.www_authenticate {
    Some(value) -> response.set_header(response, "www-authenticate", value)
    None -> response
  }
}

fn post_outcome(
  server: Server(ctx),
  req: Request(String),
  data: ctx,
) -> Result(Handled, Rejection) {
  use body <- result.try(
    jsonrpc.decode_body(req.body)
    |> result.map_error(fn(error) { #(400, None, error) }),
  )
  case body {
    jsonrpc.Single(message) -> {
      use Nil <- result.try(case message {
        jsonrpc.Notification(_, _) -> Ok(Nil)
        jsonrpc.Request(id, _, _) ->
          validate_headers(req, message)
          |> result.map_error(fn(error) { #(400, Some(id), error) })
      })
      Ok(Handled(
        outcome: gleamcp.handle(server, message, data, drop_notification),
        legacy: is_legacy(message),
      ))
    }
    // Only the 2025-03-26 revision has batches, and it sends none of the
    // modern headers; the server rejects the batch if it is not one it
    // will answer. There is no single id to hang a rejection on either
    // way, so any error here belongs to the body as a whole.
    jsonrpc.Batch(messages) -> {
      use Nil <- result.try(
        allow_legacy(req) |> result.map_error(fn(error) { #(400, None, error) }),
      )
      Ok(Handled(
        outcome: gleamcp.handle_batch(server, messages, data, drop_notification),
        legacy: True,
      ))
    }
  }
}

/// Whether a message came from a legacy client: a request whose body
/// declares no protocol version. The same test the server itself applies.
fn is_legacy(message: jsonrpc.Message) -> Bool {
  case message {
    jsonrpc.Notification(_, _) -> False
    jsonrpc.Request(_, _, params) ->
      context.meta_from_params(params).protocol_version == None
  }
}

// Progress notifications need an SSE response stream; not opened yet.
fn drop_notification(_json: Json) -> Nil {
  Nil
}

fn respond(handled: Handled) -> Response(String) {
  case handled.outcome {
    gleamcp.Accepted -> response.new(202)
    gleamcp.Reply(json, error_code) ->
      response.new(status_for(error_code, handled.legacy))
      |> response.set_header("content-type", "application/json")
      |> response.set_body(json.to_string(json))
  }
}

fn status_for(error_code: Option(Int), legacy: Bool) -> Int {
  case error_code {
    None -> 200
    Some(code) ->
      case code, legacy {
        // 404 by specification: distinguishes modern servers from legacy
        // HTTP+SSE deployments. That signal means nothing to a legacy
        // client, which reads 404 as a session that no longer exists.
        -32_601, False -> 404
        -32_700, _ | -32_600, _ | -32_020, _ | -32_021, _ | -32_022, _ -> 400
        _, _ -> 200
      }
  }
}

fn check_origin(req: Request(a), policy: OriginPolicy) -> Result(Nil, Nil) {
  case request.get_header(req, "origin"), policy {
    Error(Nil), _ -> Ok(Nil)
    Ok(_), AnyOrigin -> Ok(Nil)
    Ok(origin), AllowOrigins(allowed) ->
      case list.contains(allowed, origin) {
        True -> Ok(Nil)
        False -> Error(Nil)
      }
  }
}

// --- Header/body validation ------------------------------------------------

fn validate_headers(
  req: Request(a),
  message: jsonrpc.Message,
) -> Result(Nil, jsonrpc.RpcError) {
  case message {
    jsonrpc.Notification(_, _) -> Ok(Nil)
    jsonrpc.Request(_, method, params) -> {
      let meta = context.meta_from_params(params)
      case meta.protocol_version {
        // A body declaring no protocol version is a legacy request, from a
        // client that predates these headers and cannot send them.
        None -> allow_legacy(req)
        Some(body_version) -> {
          use Nil <- result.try(validate_protocol_version(req, body_version))
          use Nil <- result.try(validate_exact(
            req,
            "mcp-method",
            method,
            "Mcp-Method",
          ))
          validate_name(req, method, params)
        }
      }
    }
  }
}

/// Let a request whose body declares no protocol version through to the
/// server, which answers it under legacy semantics — unless the caller
/// announced a modern version in the header, in which case it is a modern
/// client with a malformed body, and saying so beats serving it as legacy.
fn allow_legacy(req: Request(a)) -> Result(Nil, jsonrpc.RpcError) {
  case request.get_header(req, "mcp-protocol-version") {
    // No header: an opening `initialize`, before any version is agreed.
    Error(Nil) -> Ok(Nil)
    // Legacy revisions require the header on every request after that.
    Ok(header) ->
      case gleamcp.is_legacy_version(header) {
        True -> Ok(Nil)
        False ->
          Error(jsonrpc.header_mismatch(
            "MCP-Protocol-Version header '"
            <> header
            <> "' does not match the request body",
          ))
      }
  }
}

fn validate_protocol_version(
  req: Request(a),
  body_version: String,
) -> Result(Nil, jsonrpc.RpcError) {
  case request.get_header(req, "mcp-protocol-version") {
    Error(Nil) ->
      Error(jsonrpc.header_mismatch(
        "Missing required MCP-Protocol-Version header",
      ))
    Ok(header) if header == body_version -> Ok(Nil)
    Ok(header) ->
      Error(jsonrpc.header_mismatch(
        "MCP-Protocol-Version header '"
        <> header
        <> "' does not match the request body",
      ))
  }
}

fn validate_exact(
  req: Request(a),
  header: String,
  expected: String,
  display_name: String,
) -> Result(Nil, jsonrpc.RpcError) {
  case request.get_header(req, header) {
    Error(Nil) ->
      Error(jsonrpc.header_mismatch(
        "Missing required " <> display_name <> " header",
      ))
    Ok(value) ->
      case decode_sentinel(value) == expected {
        True -> Ok(Nil)
        False ->
          Error(jsonrpc.header_mismatch(
            display_name
            <> " header value '"
            <> value
            <> "' does not match body value '"
            <> expected
            <> "'",
          ))
      }
  }
}

/// `Mcp-Name` mirrors `params.name` (tools/call, prompts/get) or
/// `params.uri` (resources/read); other methods carry no name header.
fn validate_name(
  req: Request(a),
  method: String,
  params: Dynamic,
) -> Result(Nil, jsonrpc.RpcError) {
  let field = case method {
    "tools/call" | "prompts/get" -> Some("name")
    "resources/read" -> Some("uri")
    _ -> None
  }
  case field {
    None -> Ok(Nil)
    Some(field) -> {
      let decoder = {
        use value <- decode.field(field, decode.string)
        decode.success(value)
      }
      case decode.run(params, decoder) {
        Error(_) -> Ok(Nil)
        Ok(expected) -> validate_exact(req, "mcp-name", expected, "Mcp-Name")
      }
    }
  }
}

/// Decode the `=?base64?{value}?=` sentinel format used when a header value
/// cannot be carried as plain ASCII. Values not using the sentinel are
/// returned unchanged.
fn decode_sentinel(value: String) -> String {
  case string.starts_with(value, "=?base64?") && string.ends_with(value, "?=") {
    False -> value
    True ->
      value
      |> string.drop_start(9)
      |> string.drop_end(2)
      |> bit_array.base64_decode
      |> result.try(bit_array.to_string)
      |> result.unwrap(value)
  }
}

fn error_response(
  status: Int,
  id: Option(jsonrpc.Id),
  error: jsonrpc.RpcError,
) -> Response(String) {
  response.new(status)
  |> response.set_header("content-type", "application/json")
  |> response.set_body(json.to_string(jsonrpc.error_response(id, error)))
}
