//// Tests for the generic per-request context: `Server(ctx)` instantiated at
//// different types, `Context` metadata decoding, and progress notification
//// behaviour. These prove the type-level guarantees by compiling and running.

import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/option.{None, Some}
import gleamcp
import gleamcp/args
import gleamcp/content
import gleamcp/context
import gleamcp/prompt
import gleamcp/resource
import gleamcp/tool

// --- Helpers ---------------------------------------------------------------

const version_meta = "\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\""

const meta = "\"_meta\":{"
  <> version_meta
  <> ",\"io.modelcontextprotocol/clientCapabilities\":{}}"

const tasks_meta = "\"_meta\":{"
  <> version_meta
  <> ",\"io.modelcontextprotocol/clientCapabilities\":{\"extensions\":{\"io.modelcontextprotocol/tasks\":{}}}}"

const client_info_meta = "\"_meta\":{"
  <> version_meta
  <> ",\"io.modelcontextprotocol/clientInfo\":{\"name\":\"testclient\",\"version\":\"9.9.9\",\"title\":\"Test Client\"},\"io.modelcontextprotocol/clientCapabilities\":{}}"

const untitled_client_info_meta = "\"_meta\":{"
  <> version_meta
  <> ",\"io.modelcontextprotocol/clientInfo\":{\"name\":\"bare\",\"version\":\"0.1.0\"},\"io.modelcontextprotocol/clientCapabilities\":{}}"

const extension_meta = "\"_meta\":{"
  <> version_meta
  <> ",\"io.modelcontextprotocol/clientCapabilities\":{\"extensions\":{\"com.example/turbo\":{\"level\":2}}}}"

const elicitation_meta = "\"_meta\":{"
  <> version_meta
  <> ",\"io.modelcontextprotocol/clientCapabilities\":{\"elicitation\":{}}}"

const int_token_meta = "\"_meta\":{"
  <> version_meta
  <> ",\"io.modelcontextprotocol/clientCapabilities\":{},\"progressToken\":7}"

const string_token_meta = "\"_meta\":{"
  <> version_meta
  <> ",\"io.modelcontextprotocol/clientCapabilities\":{},\"progressToken\":\"job-1\"}"

fn decode_response(response: json.Json, decoder: decode.Decoder(a)) -> a {
  let assert Ok(value) = json.parse(json.to_string(response), decoder)
  value
}

fn first_text(response: json.Json, path: List(String)) -> String {
  let texts =
    decode_response(
      response,
      decode.at(path, decode.list(decode.at(["text"], decode.string))),
    )
  let assert [first, ..] = texts
  first
}

/// A server whose one tool reports whatever the probe extracts from its
/// `Context(ctx)` — the workhorse for inspecting context inside a handler.
fn probe(extract: fn(context.Context(ctx)) -> String) -> gleamcp.Server(ctx) {
  gleamcp.new("probe", "0.0.0")
  |> gleamcp.tool(tool.new("probe"), args.none(), fn(_args, ctx) {
    tool.text(extract(ctx))
  })
}

fn call_tool_with(
  server: gleamcp.Server(ctx),
  name: String,
  data: ctx,
  meta_fields: String,
  notify: fn(json.Json) -> Nil,
) -> String {
  let body =
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\""
    <> name
    <> "\",\"arguments\":{},"
    <> meta_fields
    <> "}}"
  let assert gleamcp.Reply(response, None) =
    gleamcp.handle_message(server, body, data, notify)
  first_text(response, ["result", "content"])
}

fn call_tool(server: gleamcp.Server(ctx), name: String, data: ctx) -> String {
  call_tool_with(server, name, data, meta, fn(_) { Nil })
}

/// Run the probe tool and return what it extracted from the context.
fn probed(
  extract: fn(context.Context(ctx)) -> String,
  data: ctx,
  meta_fields: String,
) -> String {
  call_tool_with(probe(extract), "probe", data, meta_fields, fn(_) { Nil })
}

// --- Server(ctx) at different context types ---------------------------------

pub fn string_context_test() {
  assert probed(fn(ctx) { ctx.data }, "ali", meta) == "ali"
}

pub fn int_context_test() {
  assert probed(fn(ctx) { int.to_string(ctx.data * 2) }, 21, meta) == "42"
}

type User {
  User(name: String, admin: Bool)
}

pub fn record_context_test() {
  let extract = fn(ctx: context.Context(User)) { ctx.data.name }
  assert probed(extract, User(name: "kai", admin: False), meta) == "kai"
}

pub fn record_context_field_access_test() {
  let extract = fn(ctx: context.Context(User)) {
    case ctx.data.admin {
      True -> ctx.data.name <> " (admin)"
      False -> ctx.data.name
    }
  }
  assert probed(extract, User(name: "kai", admin: True), meta) == "kai (admin)"
}

pub fn nil_context_test() {
  let extract = fn(ctx: context.Context(Nil)) {
    case ctx.data {
      Nil -> "no context"
    }
  }
  assert probed(extract, Nil, meta) == "no context"
}

// --- All handler kinds share one ctx type -----------------------------------

/// One Server(User) with a tool, a resource, and a prompt: every handler
/// kind receives the same Context(User). This compiling at all is the
/// type-level guarantee; the calls check each handler reads the same data.
fn user_server() -> gleamcp.Server(User) {
  gleamcp.new("users", "1.0.0")
  |> gleamcp.tool(
    tool.new("whoami"),
    args.none(),
    fn(_args, ctx: context.Context(User)) {
      tool.text("tool sees " <> ctx.data.name)
    },
  )
  |> gleamcp.tool(
    tool.new("role"),
    args.none(),
    fn(_args, ctx: context.Context(User)) {
      case ctx.data.admin {
        True -> tool.text("tool sees admin")
        False -> tool.text("tool sees member")
      }
    },
  )
  |> gleamcp.resource(
    resource.new(uri: "app://me", name: "me"),
    fn(ctx: context.Context(User)) {
      Ok([resource.text("app://me", "resource sees " <> ctx.data.name)])
    },
  )
  |> gleamcp.prompt(prompt.new("greet"), fn(_args, ctx: context.Context(User)) {
    Ok(
      prompt.result([
        prompt.user(content.text("prompt sees " <> ctx.data.name)),
      ]),
    )
  })
}

pub fn two_tools_same_ctx_test() {
  let user = User(name: "sam", admin: True)
  assert call_tool(user_server(), "whoami", user) == "tool sees sam"
  assert call_tool(user_server(), "role", user) == "tool sees admin"
}

pub fn resource_reader_receives_ctx_test() {
  let body =
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"resources/read\",\"params\":{\"uri\":\"app://me\","
    <> meta
    <> "}}"
  let assert gleamcp.Reply(response, None) =
    gleamcp.handle_message(
      user_server(),
      body,
      User(name: "sam", admin: False),
      fn(_) { Nil },
    )
  assert first_text(response, ["result", "contents"]) == "resource sees sam"
}

pub fn prompt_handler_receives_ctx_test() {
  let body =
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"prompts/get\",\"params\":{\"name\":\"greet\","
    <> meta
    <> "}}"
  let assert gleamcp.Reply(response, None) =
    gleamcp.handle_message(
      user_server(),
      body,
      User(name: "sam", admin: False),
      fn(_) { Nil },
    )
  let texts =
    decode_response(
      response,
      decode.at(
        ["result", "messages"],
        decode.list(decode.at(["content", "text"], decode.string)),
      ),
    )
  assert texts == ["prompt sees sam"]
}

// --- Context metadata fields ------------------------------------------------

pub fn protocol_version_test() {
  assert probed(fn(ctx) { ctx.protocol_version }, Nil, meta) == "2026-07-28"
}

pub fn client_info_present_test() {
  let extract = fn(ctx: context.Context(Nil)) {
    case ctx.client_info {
      Some(info) -> info.name <> "/" <> info.version
      None -> "absent"
    }
  }
  assert probed(extract, Nil, client_info_meta) == "testclient/9.9.9"
}

pub fn client_info_title_test() {
  let extract = fn(ctx: context.Context(Nil)) {
    case ctx.client_info {
      Some(context.Implementation(_, _, Some(title))) -> title
      _ -> "no title"
    }
  }
  assert probed(extract, Nil, client_info_meta) == "Test Client"
}

pub fn client_info_without_title_test() {
  let extract = fn(ctx: context.Context(Nil)) {
    case ctx.client_info {
      Some(context.Implementation(name, _, None)) -> name <> " untitled"
      _ -> "unexpected"
    }
  }
  assert probed(extract, Nil, untitled_client_info_meta) == "bare untitled"
}

pub fn client_info_absent_test() {
  let extract = fn(ctx: context.Context(Nil)) {
    case ctx.client_info {
      Some(_) -> "present"
      None -> "absent"
    }
  }
  assert probed(extract, Nil, meta) == "absent"
}

fn yes_no(condition: Bool) -> String {
  case condition {
    True -> "yes"
    False -> "no"
  }
}

pub fn supports_tasks_true_test() {
  let extract = fn(ctx: context.Context(Nil)) {
    yes_no(context.supports_tasks(ctx.capabilities))
  }
  assert probed(extract, Nil, tasks_meta) == "yes"
}

pub fn supports_tasks_false_test() {
  let extract = fn(ctx: context.Context(Nil)) {
    yes_no(context.supports_tasks(ctx.capabilities))
  }
  assert probed(extract, Nil, meta) == "no"
}

pub fn supports_custom_extension_test() {
  let extract = fn(ctx: context.Context(Nil)) {
    yes_no(context.supports_extension(ctx.capabilities, "com.example/turbo"))
  }
  assert probed(extract, Nil, extension_meta) == "yes"
}

pub fn unsupported_extension_test() {
  let extract = fn(ctx: context.Context(Nil)) {
    yes_no(context.supports_extension(ctx.capabilities, "com.example/turbo"))
  }
  assert probed(extract, Nil, tasks_meta) == "no"
}

pub fn elicitation_capability_true_test() {
  let extract = fn(ctx: context.Context(Nil)) {
    yes_no(ctx.capabilities.elicitation)
  }
  assert probed(extract, Nil, elicitation_meta) == "yes"
}

pub fn elicitation_capability_false_test() {
  let extract = fn(ctx: context.Context(Nil)) {
    yes_no(ctx.capabilities.elicitation)
  }
  assert probed(extract, Nil, meta) == "no"
}

// --- Progress tokens and notifications --------------------------------------

fn token_description(ctx: context.Context(Nil)) -> String {
  case ctx.progress_token {
    Some(context.IntToken(n)) -> "int:" <> int.to_string(n)
    Some(context.StringToken(s)) -> "string:" <> s
    None -> "none"
  }
}

pub fn progress_token_int_test() {
  assert probed(token_description, Nil, int_token_meta) == "int:7"
}

pub fn progress_token_string_test() {
  assert probed(token_description, Nil, string_token_meta) == "string:job-1"
}

pub fn progress_token_absent_test() {
  assert probed(token_description, Nil, meta) == "none"
}

/// A server whose tool reports progress once, then completes.
fn reporting_server() -> gleamcp.Server(Nil) {
  probe(fn(ctx) {
    context.progress(
      ctx,
      progress: 0.5,
      total: Some(2.0),
      message: Some("half"),
    )
    "done"
  })
}

pub fn progress_notification_sent_with_int_token_test() {
  let inbox = process.new_subject()
  let notify = fn(notification) { process.send(inbox, notification) }
  let text =
    call_tool_with(reporting_server(), "probe", Nil, int_token_meta, notify)
  assert text == "done"
  let assert Ok(notification) = process.receive(inbox, 100)
  let method =
    decode_response(notification, decode.at(["method"], decode.string))
  assert method == "notifications/progress"
  let token =
    decode_response(
      notification,
      decode.at(["params", "progressToken"], decode.int),
    )
  assert token == 7
  let progress =
    decode_response(
      notification,
      decode.at(["params", "progress"], decode.float),
    )
  assert progress == 0.5
}

pub fn progress_notification_carries_total_and_message_test() {
  let inbox = process.new_subject()
  let notify = fn(notification) { process.send(inbox, notification) }
  let _ =
    call_tool_with(reporting_server(), "probe", Nil, int_token_meta, notify)
  let assert Ok(notification) = process.receive(inbox, 100)
  let total =
    decode_response(notification, decode.at(["params", "total"], decode.float))
  assert total == 2.0
  let message =
    decode_response(
      notification,
      decode.at(["params", "message"], decode.string),
    )
  assert message == "half"
}

pub fn progress_notification_string_token_test() {
  let inbox = process.new_subject()
  let notify = fn(notification) { process.send(inbox, notification) }
  let _ =
    call_tool_with(reporting_server(), "probe", Nil, string_token_meta, notify)
  let assert Ok(notification) = process.receive(inbox, 100)
  let token =
    decode_response(
      notification,
      decode.at(["params", "progressToken"], decode.string),
    )
  assert token == "job-1"
}

pub fn progress_silent_without_token_test() {
  // No progressToken on the request: context.progress must not notify.
  let inbox = process.new_subject()
  let notify = fn(notification) { process.send(inbox, notification) }
  let text = call_tool_with(reporting_server(), "probe", Nil, meta, notify)
  assert text == "done"
  let assert Error(Nil) = process.receive(inbox, 20)
}
