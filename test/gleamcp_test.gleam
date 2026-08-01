import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/option.{Some}
import gleam/string
import gleamcp
import gleamcp/args
import gleamcp/content
import gleamcp/elicit
import gleamcp/prompt
import gleamcp/resource
import gleamcp/task
import gleamcp/tool
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

// --- Helpers ---------------------------------------------------------------

const meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}"

const tasks_meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{\"extensions\":{\"io.modelcontextprotocol/tasks\":{}}}}"

fn test_server() -> gleamcp.Server(Nil) {
  gleamcp.new("test-server", "1.2.3")
  |> gleamcp.instructions("A server for tests.")
  |> gleamcp.tool(
    tool.new("echo") |> tool.description("Echoes text back") |> tool.read_only,
    {
      use text <- args.field("text", args.string() |> args.description("Text"))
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

fn request(server: gleamcp.Server(Nil), body: String) -> json.Json {
  let assert gleamcp.Reply(json, option.None) =
    gleamcp.handle_message(server, body, Nil, fn(_) { Nil })
  json
}

/// A request expected to produce a JSON-RPC error; returns its code.
fn request_error(server: gleamcp.Server(Nil), body: String) -> Int {
  let assert gleamcp.Reply(_, option.Some(code)) =
    gleamcp.handle_message(server, body, Nil, fn(_) { Nil })
  code
}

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

// --- Core protocol ---------------------------------------------------------

pub fn discover_test() {
  let response =
    request(
      test_server(),
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\",\"params\":{"
        <> meta
        <> "}}",
    )
  let versions =
    decode_response(
      response,
      decode.at(["result", "supportedVersions"], decode.list(decode.string)),
    )
  assert versions == ["2026-07-28"]
  let result_type =
    decode_response(
      response,
      decode.at(["result", "resultType"], decode.string),
    )
  assert result_type == "complete"
}

pub fn tools_list_test() {
  let response =
    request(
      test_server(),
      "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{"
        <> meta
        <> "}}",
    )
  let names =
    decode_response(
      response,
      decode.at(
        ["result", "tools"],
        decode.list(decode.at(["name"], decode.string)),
      ),
    )
  assert names == ["echo"]
  // Cache metadata is required on list results under 2026-07-28.
  let scope =
    decode_response(
      response,
      decode.at(["result", "cacheScope"], decode.string),
    )
  assert scope == "private"
}

pub fn tools_call_test() {
  let response =
    request(
      test_server(),
      "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":\"hi\"},"
        <> meta
        <> "}}",
    )
  assert first_text(response, ["result", "content"]) == "echo: hi"
}

pub fn tools_call_bad_args_test() {
  let response =
    request(
      test_server(),
      "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{},"
        <> meta
        <> "}}",
    )
  let is_error =
    decode_response(response, decode.at(["result", "isError"], decode.bool))
  assert is_error
}

pub fn unsupported_version_test() {
  let code =
    request_error(
      test_server(),
      "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2025-06-18\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}",
    )
  assert code == -32_022
}

pub fn method_not_found_test() {
  let code =
    request_error(
      test_server(),
      "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"nope/nothing\",\"params\":{"
        <> meta
        <> "}}",
    )
  assert code == -32_601
}

pub fn resources_read_test() {
  let response =
    request(
      test_server(),
      "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"resources/read\",\"params\":{\"uri\":\"test://greeting\","
        <> meta
        <> "}}",
    )
  assert first_text(response, ["result", "contents"]) == "hello"
}

pub fn notification_accepted_test() {
  let outcome =
    gleamcp.handle_message(
      test_server(),
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{}}",
      Nil,
      fn(_) { Nil },
    )
  assert outcome == gleamcp.Accepted
}

pub fn typed_args_test() {
  // The schema in tools/list is derived from the args spec.
  let response =
    request(
      test_server(),
      "{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"tools/list\",\"params\":{"
        <> meta
        <> "}}",
    )
  let required =
    decode_response(
      response,
      decode.at(
        ["result", "tools"],
        decode.list(decode.at(
          ["inputSchema", "required"],
          decode.list(decode.string),
        )),
      ),
    )
  assert required == [["text"]]

  // Optional argument takes its default.
  let response =
    request(
      test_server(),
      "{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":\"ab\",\"times\":2},"
        <> meta
        <> "}}",
    )
  assert first_text(response, ["result", "content"]) == "echo: abab"

  // A wrong type is caught before the handler runs, as a model-visible
  // isError result naming the argument.
  let response =
    request(
      test_server(),
      "{\"jsonrpc\":\"2.0\",\"id\":22,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":5},"
        <> meta
        <> "}}",
    )
  let is_error =
    decode_response(response, decode.at(["result", "isError"], decode.bool))
  assert is_error
  assert string.contains(first_text(response, ["result", "content"]), "text")
}

pub fn request_context_test() {
  // The server is generic over a per-request context — here, a user name
  // the transport would derive from authentication. Handlers read it from
  // Context.data.
  let server =
    gleamcp.new("test-server", "1.2.3")
    |> gleamcp.tool(tool.new("whoami"), args.none(), fn(_args, ctx) {
      tool.text("you are " <> ctx.data)
    })
  let assert gleamcp.Reply(response, option.None) =
    gleamcp.handle_message(
      server,
      "{\"jsonrpc\":\"2.0\",\"id\":40,\"method\":\"tools/call\",\"params\":{\"name\":\"whoami\",\"arguments\":{},"
        <> meta
        <> "}}",
      "ali",
      fn(_) { Nil },
    )
  assert first_text(response, ["result", "content"]) == "you are ali"
}

// --- Task extension --------------------------------------------------------

fn task_server(manager: task.Manager) -> gleamcp.Server(Nil) {
  gleamcp.new("test-server", "1.2.3")
  |> gleamcp.with_tasks(manager)
  |> gleamcp.task_tool(
    tool.new("slow_add") |> tool.description("Adds slowly"),
    args.none(),
    task.Config(ttl_ms: Some(60_000), poll_interval_ms: 10),
    fn(_args, _ctx, handle) {
      task.set_status_message(handle, "adding")
      process.sleep(50)
      tool.text("42")
    },
  )
  |> gleamcp.task_tool(
    tool.new("stuck") |> tool.description("Never finishes"),
    args.none(),
    task.Config(ttl_ms: Some(60_000), poll_interval_ms: 10),
    fn(_args, _ctx, _handle) {
      process.sleep(60_000)
      tool.text("unreachable")
    },
  )
}

pub fn task_lifecycle_test() {
  let assert Ok(manager) = task.start()
  let server = task_server(manager)

  // Calling with the tasks capability returns a task handle immediately.
  let response =
    request(
      server,
      "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"slow_add\",\"arguments\":{},"
        <> tasks_meta
        <> "}}",
    )
  let result_type =
    decode_response(
      response,
      decode.at(["result", "resultType"], decode.string),
    )
  assert result_type == "task"
  let task_id =
    decode_response(response, decode.at(["result", "taskId"], decode.string))
  assert string.starts_with(task_id, "task_")
  let status =
    decode_response(response, decode.at(["result", "status"], decode.string))
  assert status == "working"

  // Poll after the worker has had time to finish.
  process.sleep(200)
  let response =
    request(
      server,
      "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tasks/get\",\"params\":{\"taskId\":\""
        <> task_id
        <> "\","
        <> tasks_meta
        <> "}}",
    )
  let status =
    decode_response(response, decode.at(["result", "status"], decode.string))
  assert status == "completed"
  assert first_text(response, ["result", "result", "content"]) == "42"
}

pub fn task_cancel_test() {
  let assert Ok(manager) = task.start()
  let server = task_server(manager)

  let response =
    request(
      server,
      "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"stuck\",\"arguments\":{},"
        <> tasks_meta
        <> "}}",
    )
  let task_id =
    decode_response(response, decode.at(["result", "taskId"], decode.string))

  let _ =
    request(
      server,
      "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tasks/cancel\",\"params\":{\"taskId\":\""
        <> task_id
        <> "\","
        <> tasks_meta
        <> "}}",
    )
  let response =
    request(
      server,
      "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"tasks/get\",\"params\":{\"taskId\":\""
        <> task_id
        <> "\","
        <> tasks_meta
        <> "}}",
    )
  let status =
    decode_response(response, decode.at(["result", "status"], decode.string))
  assert status == "cancelled"
}

pub fn task_elicitation_test() {
  let assert Ok(manager) = task.start()
  let server =
    gleamcp.new("test-server", "1.2.3")
    |> gleamcp.with_tasks(manager)
    |> gleamcp.task_tool(
      tool.new("confirm_op"),
      args.none(),
      task.Config(ttl_ms: Some(60_000), poll_interval_ms: 10),
      fn(_args, _ctx, handle) {
        let confirmation = {
          use sure <- args.field("sure", args.bool())
          args.to(sure)
        }
        case elicit.form(handle, "Proceed?", confirmation) {
          Ok(elicit.Accepted(True)) -> tool.text("confirmed")
          Ok(elicit.Accepted(False)) -> tool.text("rejected")
          Ok(elicit.Declined) -> tool.text("declined")
          Ok(elicit.Cancelled) -> tool.text("dismissed")
          Error(message) -> tool.fail(message)
        }
      },
    )

  let response =
    request(
      server,
      "{\"jsonrpc\":\"2.0\",\"id\":30,\"method\":\"tools/call\",\"params\":{\"name\":\"confirm_op\",\"arguments\":{},"
        <> tasks_meta
        <> "}}",
    )
  let task_id =
    decode_response(response, decode.at(["result", "taskId"], decode.string))

  // The worker blocks inside elicit.form; the task surfaces the request.
  process.sleep(100)
  let response =
    request(
      server,
      "{\"jsonrpc\":\"2.0\",\"id\":31,\"method\":\"tasks/get\",\"params\":{\"taskId\":\""
        <> task_id
        <> "\","
        <> tasks_meta
        <> "}}",
    )
  let status =
    decode_response(response, decode.at(["result", "status"], decode.string))
  assert status == "input_required"
  let requests =
    decode_response(
      response,
      decode.at(
        ["result", "inputRequests"],
        decode.dict(decode.string, decode.dynamic),
      ),
    )
  let assert [key] = dict.keys(requests)

  // Answer the form: the blocked worker process wakes up and finishes.
  let _ =
    request(
      server,
      "{\"jsonrpc\":\"2.0\",\"id\":32,\"method\":\"tasks/update\",\"params\":{\"taskId\":\""
        <> task_id
        <> "\",\"inputResponses\":{\""
        <> key
        <> "\":{\"action\":\"accept\",\"content\":{\"sure\":true}}},"
        <> tasks_meta
        <> "}}",
    )
  process.sleep(100)
  let response =
    request(
      server,
      "{\"jsonrpc\":\"2.0\",\"id\":33,\"method\":\"tasks/get\",\"params\":{\"taskId\":\""
        <> task_id
        <> "\","
        <> tasks_meta
        <> "}}",
    )
  let status =
    decode_response(response, decode.at(["result", "status"], decode.string))
  assert status == "completed"
  assert first_text(response, ["result", "result", "content"]) == "confirmed"
}

pub fn task_tool_sync_fallback_test() {
  let assert Ok(manager) = task.start()
  let server = task_server(manager)

  // Without the tasks capability the tool must run synchronously: the spec
  // forbids returning a task to a client that didn't declare support.
  let response =
    request(
      server,
      "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"tools/call\",\"params\":{\"name\":\"slow_add\",\"arguments\":{},"
        <> meta
        <> "}}",
    )
  let result_type =
    decode_response(
      response,
      decode.at(["result", "resultType"], decode.string),
    )
  assert result_type == "complete"
  assert first_text(response, ["result", "content"]) == "42"
}
