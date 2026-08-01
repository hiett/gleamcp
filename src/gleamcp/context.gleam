//// Information about the request currently being handled.
////
//// MCP has no connection setup: every request repeats who the client is,
//// which protocol version it speaks, and what it supports, inside its
//// `_meta` object. This module decodes those fields into the `Context`
//// value that every tool, resource, and prompt handler receives.

import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/option.{type Option, None, Some}
import gleamcp/jsonrpc

/// The extension identifier for MCP Tasks.
pub const tasks_extension = "io.modelcontextprotocol/tasks"

/// Identifies a client or server implementation.
pub type Implementation {
  Implementation(name: String, version: String, title: Option(String))
}

/// The capabilities a client declared on this request. An empty set means
/// the client supports no optional capabilities.
pub type ClientCapabilities {
  ClientCapabilities(
    /// Extension identifiers the client supports, mapped to their settings.
    extensions: Dict(String, Dynamic),
    /// Whether the client supports form-mode elicitation.
    elicitation: Bool,
  )
}

pub fn no_capabilities() -> ClientCapabilities {
  ClientCapabilities(extensions: dict.new(), elicitation: False)
}

pub fn supports_extension(
  capabilities: ClientCapabilities,
  extension: String,
) -> Bool {
  dict.has_key(capabilities.extensions, extension)
}

pub fn supports_tasks(capabilities: ClientCapabilities) -> Bool {
  supports_extension(capabilities, tasks_extension)
}

/// A progress token supplied by the client to request progress
/// notifications for a request.
pub type ProgressToken {
  IntToken(Int)
  StringToken(String)
}

/// The `_meta` fields of an incoming request. `protocol_version` is `None`
/// when the client failed to include one, which the server treats as an
/// unsupported version.
pub type RequestMeta {
  RequestMeta(
    protocol_version: Option(String),
    client_info: Option(Implementation),
    capabilities: ClientCapabilities,
    progress_token: Option(ProgressToken),
  )
}

pub fn empty_meta() -> RequestMeta {
  RequestMeta(
    protocol_version: None,
    client_info: None,
    capabilities: no_capabilities(),
    progress_token: None,
  )
}

/// The context passed to every tool, resource, and prompt handler.
/// `data` is your own per-request value, produced by the transport —
/// authentication lives here.
pub type Context(data) {
  Context(
    data: data,
    protocol_version: String,
    client_info: Option(Implementation),
    capabilities: ClientCapabilities,
    progress_token: Option(ProgressToken),
    /// Transport-provided sink for request-scoped notifications; may drop
    /// them when the transport cannot stream.
    notify: fn(Json) -> Nil,
  )
}

/// Report progress on the current request. Does nothing unless the client
/// asked for progress by including a progress token.
pub fn progress(
  context: Context(data),
  progress progress: Float,
  total total: Option(Float),
  message message: Option(String),
) -> Nil {
  case context.progress_token {
    None -> Nil
    Some(token) -> {
      let token_json = case token {
        IntToken(n) -> json.int(n)
        StringToken(s) -> json.string(s)
      }
      let fields =
        [
          Some(#("progressToken", token_json)),
          Some(#("progress", json.float(progress))),
          option.map(total, fn(t) { #("total", json.float(t)) }),
          option.map(message, fn(m) { #("message", json.string(m)) }),
        ]
        |> option.values
      context.notify(jsonrpc.notification(
        "notifications/progress",
        json.object(fields),
      ))
    }
  }
}

fn implementation_decoder() -> decode.Decoder(Implementation) {
  use name <- decode.field("name", decode.string)
  use version <- decode.field("version", decode.string)
  use title <- decode.optional_field(
    "title",
    None,
    decode.optional(decode.string),
  )
  decode.success(Implementation(name:, version:, title:))
}

fn capabilities_decoder() -> decode.Decoder(ClientCapabilities) {
  use extensions <- decode.optional_field(
    "extensions",
    dict.new(),
    decode.dict(decode.string, decode.dynamic),
  )
  use elicitation <- decode.optional_field(
    "elicitation",
    None,
    decode.optional(decode.dynamic),
  )
  decode.success(ClientCapabilities(
    extensions:,
    elicitation: option.is_some(elicitation),
  ))
}

fn progress_token_decoder() -> decode.Decoder(ProgressToken) {
  decode.one_of(decode.int |> decode.map(IntToken), or: [
    decode.string |> decode.map(StringToken),
  ])
}

fn meta_decoder() -> decode.Decoder(RequestMeta) {
  use protocol_version <- decode.optional_field(
    "io.modelcontextprotocol/protocolVersion",
    None,
    decode.optional(decode.string),
  )
  use client_info <- decode.optional_field(
    "io.modelcontextprotocol/clientInfo",
    None,
    decode.optional(implementation_decoder()),
  )
  use capabilities <- decode.optional_field(
    "io.modelcontextprotocol/clientCapabilities",
    no_capabilities(),
    capabilities_decoder(),
  )
  use progress_token <- decode.optional_field(
    "progressToken",
    None,
    decode.optional(progress_token_decoder()),
  )
  decode.success(RequestMeta(
    protocol_version:,
    client_info:,
    capabilities:,
    progress_token:,
  ))
}

/// Extract the request `_meta` from a request's raw params.
@internal
pub fn meta_from_params(params: Dynamic) -> RequestMeta {
  let decoder = {
    use meta <- decode.optional_field("_meta", empty_meta(), meta_decoder())
    decode.success(meta)
  }
  case decode.run(params, decoder) {
    Ok(meta) -> meta
    Error(_) -> empty_meta()
  }
}
