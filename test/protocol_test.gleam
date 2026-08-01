//// Spec-conformance tests for MCP protocol revision 2026-07-28.
////
//// Everything here drives `gleamcp.handle_message` with raw JSON-RPC
//// strings and re-parses the response JSON with decoders — no raw string
//// comparison of whole responses.

import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleamcp
import gleamcp/args
import gleamcp/content
import gleamcp/context
import gleamcp/jsonrpc
import gleamcp/prompt
import gleamcp/resource
import gleamcp/task
import gleamcp/tool

// --- Helpers ---------------------------------------------------------------

const meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}"

/// A request body for `method` with a valid 2026-07-28 `_meta`. `extra` is
/// spliced in before the meta and must end with a comma when non-empty.
fn req(method: String, extra: String) -> String {
  "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\""
  <> method
  <> "\",\"params\":{"
  <> extra
  <> meta
  <> "}}"
}

/// A request body whose params carry no `_meta` at all — which is what a
/// legacy client, having agreed its version during `initialize`, sends.
fn req_no_meta(method: String) -> String {
  legacy_req(method, "")
}

/// A legacy request body: no `_meta`, and `params` given as a complete
/// list of JSON fields (no trailing comma).
fn legacy_req(method: String, params: String) -> String {
  legacy_req_id(1, method, params)
}

/// `legacy_req` with an explicit id, for batches.
fn legacy_req_id(id: Int, method: String, params: String) -> String {
  "{\"jsonrpc\":\"2.0\",\"id\":"
  <> int.to_string(id)
  <> ",\"method\":\""
  <> method
  <> "\",\"params\":{"
  <> params
  <> "}}"
}

/// The legacy opening handshake, asking for `version`.
fn initialize_req(version: String) -> String {
  legacy_req(
    "initialize",
    "\"protocolVersion\":\""
      <> version
      <> "\",\"capabilities\":{},\"clientInfo\":{\"name\":\"c\",\"version\":\"1\"}",
  )
}

/// A request body carrying an arbitrary protocol version in `_meta`.
fn req_version(method: String, version: String) -> String {
  "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\""
  <> method
  <> "\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\""
  <> version
  <> "\",\"io.modelcontextprotocol/clientCapabilities\":{}}}}"
}

fn request(server: gleamcp.Server(Nil), body: String) -> json.Json {
  let assert gleamcp.Reply(json, None) =
    gleamcp.handle_message(server, body, Nil, fn(_) { Nil })
  json
}

/// A request expected to produce a JSON-RPC error; returns its code.
fn request_error(server: gleamcp.Server(Nil), body: String) -> Int {
  let assert gleamcp.Reply(_, Some(code)) =
    gleamcp.handle_message(server, body, Nil, fn(_) { Nil })
  code
}

/// A request expected to produce a JSON-RPC error; returns the response.
fn request_error_response(
  server: gleamcp.Server(Nil),
  body: String,
) -> json.Json {
  let assert gleamcp.Reply(json, Some(_)) =
    gleamcp.handle_message(server, body, Nil, fn(_) { Nil })
  json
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

/// Assert the 2026-07-28 result envelope: resultType "complete" plus the
/// serverInfo meta matching the values the test servers pass to gleamcp.new.
fn assert_envelope(response: json.Json) {
  let result_type =
    decode_response(
      response,
      decode.at(["result", "resultType"], decode.string),
    )
  assert result_type == "complete"
  let info = ["result", "_meta", "io.modelcontextprotocol/serverInfo"]
  let name =
    decode_response(
      response,
      decode.at(list.append(info, ["name"]), decode.string),
    )
  assert name == "test-server"
  let version =
    decode_response(
      response,
      decode.at(list.append(info, ["version"]), decode.string),
    )
  assert version == "1.2.3"
}

fn ttl_of(response: json.Json) -> Int {
  decode_response(response, decode.at(["result", "ttlMs"], decode.int))
}

fn scope_of(response: json.Json) -> String {
  decode_response(response, decode.at(["result", "cacheScope"], decode.string))
}

/// resultType of the result, or "absent" when the field is absent.
fn result_type_or_absent(response: json.Json) -> String {
  decode_response(
    response,
    decode.at(["result"], {
      use value <- decode.optional_field("resultType", "absent", decode.string)
      decode.success(value)
    }),
  )
}

/// Whether the result carries a `_meta` object at all.
fn has_result_meta(response: json.Json) -> Bool {
  decode_response(
    response,
    decode.at(["result"], {
      use present <- decode.optional_field(
        "_meta",
        False,
        decode.dynamic |> decode.map(fn(_) { True }),
      )
      decode.success(present)
    }),
  )
}

/// ttlMs of the result, or -1 when the field is absent.
fn ttl_or_absent(response: json.Json) -> Int {
  decode_response(
    response,
    decode.at(["result"], {
      use ttl <- decode.optional_field("ttlMs", -1, decode.int)
      decode.success(ttl)
    }),
  )
}

/// cacheScope of the result, or "absent" when the field is absent.
fn scope_or_absent(response: json.Json) -> String {
  decode_response(
    response,
    decode.at(["result"], {
      use scope <- decode.optional_field("cacheScope", "absent", decode.string)
      decode.success(scope)
    }),
  )
}

fn capability_keys(response: json.Json) -> List(String) {
  decode_response(
    response,
    decode.at(
      ["result", "capabilities"],
      decode.dict(decode.string, decode.dynamic),
    ),
  )
  |> dict.keys
  |> list.sort(string.compare)
}

// --- Test servers ----------------------------------------------------------

fn base_server() -> gleamcp.Server(Nil) {
  gleamcp.new("test-server", "1.2.3")
}

fn echo_args() -> args.Args(#(String, Int)) {
  use text <- args.field("text", args.string() |> args.description("Text"))
  use times <- args.optional("times", args.int(), default: 1)
  args.to(#(text, times))
}

fn full_server() -> gleamcp.Server(Nil) {
  base_server()
  |> gleamcp.instructions("A server for tests.")
  |> gleamcp.tool(
    tool.new("echo")
      |> tool.title("Echo")
      |> tool.description("Echoes text back")
      |> tool.read_only,
    echo_args(),
    fn(arguments, _ctx) {
      let #(text, times) = arguments
      tool.text("echo: " <> string.repeat(text, times))
    },
  )
  |> gleamcp.resource(
    resource.new(uri: "test://greeting", name: "greeting")
      |> resource.mime_type("text/plain"),
    fn(_ctx) { Ok([resource.text("test://greeting", "hello")]) },
  )
  |> gleamcp.resource_template(resource.new_template(
    uri_template: "test://note/{id}",
    name: "note",
  ))
  |> gleamcp.prompt(
    prompt.new("review")
      |> prompt.argument("file", "The file to review")
      |> prompt.optional_argument("style", "Review style"),
    fn(arguments, _ctx) {
      let file = case dict.get(arguments, "file") {
        Ok(file) -> file
        Error(Nil) -> "nothing"
      }
      Ok(prompt.result([prompt.user(content.text("review " <> file))]))
    },
  )
}

/// The same server, refusing clients that open with `initialize`.
fn modern_only_server() -> gleamcp.Server(Nil) {
  full_server() |> gleamcp.modern_only
}

// --- server/discover -------------------------------------------------------

pub fn discover_supported_versions_test() {
  let response = request(full_server(), req("server/discover", ""))
  let versions =
    decode_response(
      response,
      decode.at(["result", "supportedVersions"], decode.list(decode.string)),
    )
  assert versions == ["2026-07-28"]
}

pub fn discover_result_type_complete_test() {
  let response = request(full_server(), req("server/discover", ""))
  let result_type =
    decode_response(
      response,
      decode.at(["result", "resultType"], decode.string),
    )
  assert result_type == "complete"
}

pub fn discover_is_cacheable_test() {
  let response = request(full_server(), req("server/discover", ""))
  assert ttl_of(response) == 0
  assert scope_of(response) == "private"
}

pub fn discover_server_info_test() {
  let response = request(full_server(), req("server/discover", ""))
  assert_envelope(response)
}

pub fn discover_instructions_present_test() {
  let response = request(full_server(), req("server/discover", ""))
  let instructions =
    decode_response(
      response,
      decode.at(["result", "instructions"], decode.string),
    )
  assert instructions == "A server for tests."
}

pub fn discover_instructions_absent_when_unset_test() {
  let response = request(base_server(), req("server/discover", ""))
  let instructions =
    decode_response(
      response,
      decode.at(["result"], {
        use text <- decode.optional_field(
          "instructions",
          "absent",
          decode.string,
        )
        decode.success(text)
      }),
    )
  assert instructions == "absent"
}

pub fn discover_without_meta_test() {
  // server/discover is exempt from the version check so clients can probe.
  let response = request(full_server(), req_no_meta("server/discover"))
  let versions =
    decode_response(
      response,
      decode.at(["result", "supportedVersions"], decode.list(decode.string)),
    )
  assert versions == ["2026-07-28"]
}

pub fn discover_without_params_test() {
  let response =
    request(
      full_server(),
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\"}",
    )
  let result_type =
    decode_response(
      response,
      decode.at(["result", "resultType"], decode.string),
    )
  assert result_type == "complete"
}

pub fn discover_unsupported_version_still_succeeds_test() {
  let response =
    request(full_server(), req_version("server/discover", "2025-06-18"))
  let versions =
    decode_response(
      response,
      decode.at(["result", "supportedVersions"], decode.list(decode.string)),
    )
  assert versions == ["2026-07-28"]
}

// --- Capabilities matrix ---------------------------------------------------

pub fn capabilities_empty_server_test() {
  let response = request(base_server(), req("server/discover", ""))
  assert capability_keys(response) == []
}

pub fn capabilities_tools_only_test() {
  let server =
    base_server()
    |> gleamcp.tool(tool.new("t"), args.none(), fn(_, _) { tool.text("ok") })
  let response = request(server, req("server/discover", ""))
  assert capability_keys(response) == ["tools"]
}

pub fn capabilities_resources_only_test() {
  let server =
    base_server()
    |> gleamcp.resource(resource.new(uri: "test://r", name: "r"), fn(_ctx) {
      Ok([resource.text("test://r", "x")])
    })
  let response = request(server, req("server/discover", ""))
  assert capability_keys(response) == ["resources"]
}

pub fn capabilities_resources_via_template_only_test() {
  // A template alone also advertises the resources capability.
  let server =
    base_server()
    |> gleamcp.resource_template(resource.new_template(
      uri_template: "test://x/{id}",
      name: "x",
    ))
  let response = request(server, req("server/discover", ""))
  assert capability_keys(response) == ["resources"]
}

pub fn capabilities_prompts_only_test() {
  let server =
    base_server()
    |> gleamcp.prompt(prompt.new("p"), fn(_, _) {
      Ok(prompt.result([prompt.user(content.text("hi"))]))
    })
  let response = request(server, req("server/discover", ""))
  assert capability_keys(response) == ["prompts"]
}

pub fn capabilities_tasks_extension_test() {
  let assert Ok(manager) = task.start()
  let server = base_server() |> gleamcp.with_tasks(manager)
  let response = request(server, req("server/discover", ""))
  let tasks =
    decode_response(
      response,
      decode.at(
        [
          "result",
          "capabilities",
          "extensions",
          "io.modelcontextprotocol/tasks",
        ],
        decode.dict(decode.string, decode.dynamic),
      ),
    )
  assert tasks == dict.new()
}

pub fn capabilities_no_extensions_without_tasks_test() {
  let response = request(full_server(), req("server/discover", ""))
  assert !list.contains(capability_keys(response), "extensions")
}

// --- Version negotiation ---------------------------------------------------
//
// A request with no `_meta` protocol version is a legacy request, which a
// dual-era server serves rather than rejects; the checks below therefore
// run against a `modern_only` server, which refuses that whole era.

pub fn version_missing_meta_test() {
  assert request_error(modern_only_server(), req_no_meta("tools/list"))
    == -32_022
}

pub fn version_meta_without_version_test() {
  let body =
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/clientCapabilities\":{}}}}"
  assert request_error(modern_only_server(), body) == -32_022
}

pub fn version_2025_06_18_rejected_test() {
  let code =
    request_error(full_server(), req_version("tools/list", "2025-06-18"))
  assert code == -32_022
}

pub fn version_2025_11_25_rejected_test() {
  let code =
    request_error(full_server(), req_version("tools/list", "2025-11-25"))
  assert code == -32_022
}

pub fn version_garbage_rejected_test() {
  let code = request_error(full_server(), req_version("tools/list", "garbage"))
  assert code == -32_022
}

pub fn version_error_data_supported_test() {
  let response =
    request_error_response(full_server(), req_version("tools/list", "garbage"))
  let supported =
    decode_response(
      response,
      decode.at(["error", "data", "supported"], decode.list(decode.string)),
    )
  assert supported == ["2026-07-28"]
}

pub fn version_error_data_requested_echoed_test() {
  let response =
    request_error_response(full_server(), req_version("tools/list", "garbage"))
  let requested =
    decode_response(
      response,
      decode.at(["error", "data", "requested"], decode.string),
    )
  assert requested == "garbage"
}

pub fn version_error_data_requested_null_when_missing_test() {
  let response =
    request_error_response(modern_only_server(), req_no_meta("tools/list"))
  let requested =
    decode_response(
      response,
      decode.at(["error", "data", "requested"], decode.optional(decode.string)),
    )
  assert requested == None
  let supported =
    decode_response(
      response,
      decode.at(["error", "data", "supported"], decode.list(decode.string)),
    )
  assert supported == ["2026-07-28"]
}

pub fn version_correct_succeeds_test() {
  let response = request(full_server(), req("tools/list", ""))
  assert_envelope(response)
}

pub fn version_check_tools_call_test() {
  assert request_error(modern_only_server(), req_no_meta("tools/call"))
    == -32_022
}

pub fn version_check_resources_list_test() {
  assert request_error(modern_only_server(), req_no_meta("resources/list"))
    == -32_022
}

pub fn version_check_prompts_list_test() {
  assert request_error(modern_only_server(), req_no_meta("prompts/list"))
    == -32_022
}

pub fn version_check_tasks_get_test() {
  // The version check runs before dispatch, so even without a task manager
  // an unversioned tasks/get is -32022, not -32601.
  assert request_error(modern_only_server(), req_no_meta("tasks/get"))
    == -32_022
}

// --- Legacy clients (dual-era) ---------------------------------------------
//
// Every client shipping today still opens with `initialize` and sends no
// per-request `_meta`. A server is dual-era by default: the absence of a
// `_meta` protocol version alone identifies the era, exactly as the spec's
// compatibility matrix requires of a "Legacy client / Dual-era server".

fn negotiated_version(response: json.Json) -> String {
  decode_response(
    response,
    decode.at(["result", "protocolVersion"], decode.string),
  )
}

pub fn legacy_initialize_echoes_requested_version_test() {
  let response = request(full_server(), initialize_req("2025-06-18"))
  assert negotiated_version(response) == "2025-06-18"
}

pub fn legacy_initialize_echoes_every_served_version_test() {
  list.each(gleamcp.legacy_versions, fn(version) {
    let response = request(full_server(), initialize_req(version))
    assert negotiated_version(response) == version
  })
}

pub fn legacy_initialize_offers_newest_for_unknown_version_test() {
  // Legacy negotiation: a version we do not serve is answered with our
  // latest, and the client decides whether it can speak it.
  let response = request(full_server(), initialize_req("1999-01-01"))
  assert negotiated_version(response) == "2025-11-25"
}

pub fn legacy_initialize_without_requested_version_test() {
  let response = request(full_server(), legacy_req("initialize", ""))
  assert negotiated_version(response) == "2025-11-25"
}

pub fn legacy_initialize_never_offers_modern_version_test() {
  // The modern revision has no `initialize`, so offering it back would
  // send the client somewhere it cannot go.
  let response = request(full_server(), initialize_req("2026-07-28"))
  assert negotiated_version(response) != "2026-07-28"
}

pub fn legacy_initialize_capabilities_test() {
  let response = request(full_server(), initialize_req("2025-06-18"))
  assert capability_keys(response) == ["prompts", "resources", "tools"]
}

pub fn legacy_initialize_omits_extensions_test() {
  // Extensions are a modern concept, and a legacy client declares none of
  // its own, so nothing there is negotiable with one.
  let assert Ok(manager) = task.start()
  let server = full_server() |> gleamcp.with_tasks(manager)
  let response = request(server, initialize_req("2025-06-18"))
  assert !list.contains(capability_keys(response), "extensions")
}

pub fn legacy_initialize_server_info_test() {
  let response = request(full_server(), initialize_req("2025-06-18"))
  let info =
    decode_response(response, {
      use name <- decode.subfield(
        ["result", "serverInfo", "name"],
        decode.string,
      )
      use version <- decode.subfield(
        ["result", "serverInfo", "version"],
        decode.string,
      )
      decode.success(#(name, version))
    })
  assert info == #("test-server", "1.2.3")
}

pub fn legacy_initialize_instructions_test() {
  let response = request(full_server(), initialize_req("2025-06-18"))
  let instructions =
    decode_response(
      response,
      decode.at(["result", "instructions"], decode.string),
    )
  assert instructions == "A server for tests."
}

pub fn legacy_initialize_instructions_absent_when_unset_test() {
  let response = request(base_server(), initialize_req("2025-06-18"))
  let instructions =
    decode_response(
      response,
      decode.at(["result"], {
        use text <- decode.optional_field(
          "instructions",
          "absent",
          decode.string,
        )
        decode.success(text)
      }),
    )
  assert instructions == "absent"
}

pub fn legacy_initialize_result_is_bare_test() {
  // The legacy InitializeResult carries none of the 2026-07-28 envelope.
  let response = request(full_server(), initialize_req("2025-06-18"))
  assert result_type_or_absent(response) == "absent"
  assert !has_result_meta(response)
}

pub fn legacy_initialized_notification_accepted_test() {
  let outcome =
    gleamcp.handle_message(
      full_server(),
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
      Nil,
      fn(_) { Nil },
    )
  assert outcome == gleamcp.Accepted
}

pub fn legacy_ping_is_empty_result_test() {
  // The legacy keepalive, answered with {}. 2026-07-28 dropped it.
  let response = request(full_server(), legacy_req("ping", ""))
  let fields =
    decode_response(
      response,
      decode.at(["result"], decode.dict(decode.string, decode.dynamic)),
    )
  assert fields == dict.new()
}

pub fn legacy_tools_list_test() {
  let response = request(full_server(), req_no_meta("tools/list"))
  assert listed_tool_names(response) == ["echo"]
}

pub fn legacy_tools_call_test() {
  let response =
    request(
      full_server(),
      legacy_req(
        "tools/call",
        "\"name\":\"echo\",\"arguments\":{\"text\":\"hi\"}",
      ),
    )
  assert first_text(response, ["result", "content"]) == "echo: hi"
}

pub fn legacy_resources_read_test() {
  let response =
    request(
      full_server(),
      legacy_req("resources/read", "\"uri\":\"test://greeting\""),
    )
  assert first_text(response, ["result", "contents"]) == "hello"
}

pub fn legacy_prompts_get_test() {
  let response =
    request(full_server(), legacy_req("prompts/get", "\"name\":\"review\""))
  assert first_message_text(response) == "review nothing"
}

pub fn legacy_results_omit_modern_envelope_test() {
  // resultType and the serverInfo `_meta` key arrived with 2026-07-28; a
  // legacy client is answered with the bare result of its own revision.
  list.each(["tools/list", "resources/list", "prompts/list"], fn(method) {
    let response = request(full_server(), req_no_meta(method))
    assert result_type_or_absent(response) == "absent"
    assert !has_result_meta(response)
  })
}

pub fn legacy_list_results_omit_cache_metadata_test() {
  let server = full_server() |> gleamcp.list_ttl_ms(30_000)
  let response = request(server, req_no_meta("tools/list"))
  assert ttl_or_absent(response) == -1
  assert scope_or_absent(response) == "absent"
}

pub fn legacy_task_tool_runs_synchronously_test() {
  // A legacy client declares no capabilities, so it can never be handed a
  // task: the handler runs inline and its result comes straight back.
  let assert Ok(manager) = task.start()
  let server =
    base_server()
    |> gleamcp.with_tasks(manager)
    |> gleamcp.task_tool(
      tool.new("reindex"),
      args.none(),
      task.Config(ttl_ms: Some(60_000), poll_interval_ms: 10),
      fn(_args, _ctx, _handle) { tool.text("done") },
    )
  let response =
    request(server, legacy_req("tools/call", "\"name\":\"reindex\""))
  assert first_text(response, ["result", "content"]) == "done"
}

pub fn legacy_unknown_method_is_method_not_found_test() {
  assert request_error(full_server(), req_no_meta("bogus/method")) == -32_601
}

pub fn legacy_progress_token_still_honoured_test() {
  // Legacy clients put progressToken in `params._meta` too, so progress
  // reporting survives the era gap.
  let server =
    base_server()
    |> gleamcp.tool(tool.new("work"), args.none(), fn(_args, ctx) {
      context.progress(ctx, progress: 1.0, total: None, message: None)
      tool.text("ok")
    })
  let notified = process.new_subject()
  let assert gleamcp.Reply(_, None) =
    gleamcp.handle_message(
      server,
      legacy_req(
        "tools/call",
        "\"name\":\"work\",\"_meta\":{\"progressToken\":\"tok-1\"}",
      ),
      Nil,
      fn(json) { process.send(notified, json) },
    )
  let assert Ok(notification) = process.receive(notified, 1000)
  let token =
    decode_response(
      notification,
      decode.at(["params", "progressToken"], decode.string),
    )
  assert token == "tok-1"
}

// --- JSON-RPC batching (2025-03-26) ----------------------------------------
//
// Exactly one revision requires it: 2025-03-26 says implementations "MUST
// support receiving JSON-RPC batches". 2025-06-18 removed batching, and no
// revision before 2025-03-26 asked for it — so a batch is legacy traffic
// by construction, and is refused anywhere else.

fn batch(members: List(String)) -> String {
  "[" <> string.join(members, ",") <> "]"
}

/// The ids of the responses in a batch reply, in order.
fn batch_ids(response: json.Json) -> List(Int) {
  decode_response(response, decode.list(decode.at(["id"], decode.int)))
}

pub fn batch_answers_every_request_test() {
  let response =
    request(
      full_server(),
      batch([
        legacy_req_id(1, "tools/list", ""),
        legacy_req_id(2, "prompts/list", ""),
      ]),
    )
  assert batch_ids(response) == [1, 2]
}

pub fn batch_preserves_order_test() {
  // Responses come back positionally, so a client matching by index
  // rather than by id still lines them up.
  let response =
    request(
      full_server(),
      batch([
        legacy_req_id(9, "prompts/list", ""),
        legacy_req_id(4, "tools/list", ""),
      ]),
    )
  assert batch_ids(response) == [9, 4]
}

pub fn batch_single_member_test() {
  // A one-element array is still a batch, and still answered with one.
  let response =
    request(full_server(), batch([legacy_req_id(1, "tools/list", "")]))
  assert batch_ids(response) == [1]
}

pub fn batch_omits_notification_responses_test() {
  // A notification is answered with nothing, so it takes no slot in the
  // array: the reply is shorter than the request.
  let response =
    request(
      full_server(),
      batch([
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
        legacy_req_id(7, "tools/list", ""),
      ]),
    )
  assert batch_ids(response) == [7]
}

pub fn batch_of_only_notifications_is_accepted_test() {
  // Nothing in the batch calls for a response, so there is no body to
  // send — which the HTTP transport turns into a 202.
  let outcome =
    gleamcp.handle_message(
      full_server(),
      batch([
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{}}",
      ]),
      Nil,
      fn(_) { Nil },
    )
  assert outcome == gleamcp.Accepted
}

pub fn batch_members_are_served_as_legacy_test() {
  // Everything in a batch is 2025-03-26 traffic, so no member is given
  // the 2026-07-28 result envelope.
  let response =
    request(full_server(), batch([legacy_req_id(1, "tools/list", "")]))
  let types =
    decode_response(
      response,
      decode.list(
        decode.at(["result"], {
          use value <- decode.optional_field(
            "resultType",
            "absent",
            decode.string,
          )
          decode.success(value)
        }),
      ),
    )
  assert types == ["absent"]
}

pub fn batch_tool_calls_test() {
  let response =
    request(
      full_server(),
      batch([
        legacy_req_id(
          1,
          "tools/call",
          "\"name\":\"echo\",\"arguments\":{\"text\":\"a\"}",
        ),
        legacy_req_id(
          2,
          "tools/call",
          "\"name\":\"echo\",\"arguments\":{\"text\":\"b\"}",
        ),
      ]),
    )
  let texts =
    decode_response(
      response,
      decode.list(decode.at(
        ["result", "content"],
        decode.list(decode.at(["text"], decode.string)),
      )),
    )
  assert texts == [["echo: a"], ["echo: b"]]
}

pub fn batch_mixes_errors_and_results_test() {
  // A failing member does not fail the batch: its error rides in the
  // array alongside the others' results.
  let response =
    request(
      full_server(),
      batch([
        legacy_req_id(1, "tools/list", ""),
        legacy_req_id(2, "nope/nothing", ""),
      ]),
    )
  let codes =
    decode_response(
      response,
      decode.list({
        use code <- decode.optional_field(
          "error",
          0,
          decode.at(["code"], decode.int),
        )
        decode.success(code)
      }),
    )
  assert codes == [0, -32_601]
}

pub fn batch_initialize_test() {
  // A client may open inside a batch; the handshake is answered normally.
  let response =
    request(
      full_server(),
      batch([
        legacy_req_id(1, "initialize", "\"protocolVersion\":\"2025-03-26\""),
      ]),
    )
  let versions =
    decode_response(
      response,
      decode.list(decode.at(["result", "protocolVersion"], decode.string)),
    )
  assert versions == ["2025-03-26"]
}

pub fn empty_batch_is_invalid_request_test() {
  // JSON-RPC gives an empty array no meaning, and there is no id to
  // answer it against.
  assert request_error(full_server(), "[]") == -32_600
}

pub fn batch_malformed_member_is_invalid_request_test() {
  let body = "[{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"tools/list\"}]"
  assert request_error(full_server(), body) == -32_600
}

pub fn batch_with_modern_member_is_rejected_test() {
  assert request_error(full_server(), batch([req("tools/list", "")])) == -32_600
}

pub fn batch_with_one_modern_member_rejects_all_test() {
  // One modern member puts the whole array outside any revision that
  // allows a batch, so none of it is served.
  let body =
    batch([legacy_req_id(1, "tools/list", ""), req("prompts/list", "")])
  assert request_error(full_server(), body) == -32_600
}

pub fn modern_only_rejects_batch_test() {
  let body = batch([legacy_req_id(1, "tools/list", "")])
  assert request_error(modern_only_server(), body) == -32_600
}

// --- modern_only: refusing the legacy era ----------------------------------

pub fn modern_only_rejects_initialize_test() {
  assert request_error(modern_only_server(), initialize_req("2025-06-18"))
    == -32_022
}

pub fn modern_only_error_names_supported_versions_test() {
  // Legacy clients have no fall-forward mechanism, so the message itself
  // must name the revisions on offer: it is the only diagnostic a human
  // gets. "Missing required header" would send them debugging headers.
  let response =
    request_error_response(modern_only_server(), initialize_req("2025-06-18"))
  let message =
    decode_response(response, decode.at(["error", "message"], decode.string))
  assert string.contains(message, "2026-07-28")
}

pub fn modern_only_error_data_supported_test() {
  let response =
    request_error_response(modern_only_server(), initialize_req("2025-06-18"))
  let supported =
    decode_response(
      response,
      decode.at(["error", "data", "supported"], decode.list(decode.string)),
    )
  assert supported == ["2026-07-28"]
}

pub fn modern_only_still_serves_modern_test() {
  assert_envelope(request(modern_only_server(), req("tools/list", "")))
}

pub fn modern_only_still_serves_discover_test() {
  let response = request(modern_only_server(), req("server/discover", ""))
  let versions =
    decode_response(
      response,
      decode.at(["result", "supportedVersions"], decode.list(decode.string)),
    )
  assert versions == ["2026-07-28"]
}

// --- Result envelope on every success --------------------------------------

pub fn envelope_tools_list_test() {
  assert_envelope(request(full_server(), req("tools/list", "")))
}

pub fn envelope_tools_call_test() {
  assert_envelope(request(
    full_server(),
    req("tools/call", "\"name\":\"echo\",\"arguments\":{\"text\":\"hi\"},"),
  ))
}

pub fn envelope_resources_list_test() {
  assert_envelope(request(full_server(), req("resources/list", "")))
}

pub fn envelope_resources_read_test() {
  assert_envelope(request(
    full_server(),
    req("resources/read", "\"uri\":\"test://greeting\","),
  ))
}

pub fn envelope_resources_templates_list_test() {
  assert_envelope(request(full_server(), req("resources/templates/list", "")))
}

pub fn envelope_prompts_list_test() {
  assert_envelope(request(full_server(), req("prompts/list", "")))
}

pub fn envelope_prompts_get_test() {
  assert_envelope(request(
    full_server(),
    req(
      "prompts/get",
      "\"name\":\"review\",\"arguments\":{\"file\":\"a.gleam\"},",
    ),
  ))
}

pub fn envelope_server_info_matches_new_test() {
  // serverInfo reflects exactly what was passed to gleamcp.new.
  let server = gleamcp.new("other-server", "9.9.9")
  let response = request(server, req("server/discover", ""))
  let info = ["result", "_meta", "io.modelcontextprotocol/serverInfo"]
  let name =
    decode_response(
      response,
      decode.at(list.append(info, ["name"]), decode.string),
    )
  let version =
    decode_response(
      response,
      decode.at(list.append(info, ["version"]), decode.string),
    )
  assert name == "other-server"
  assert version == "9.9.9"
}

// --- Cache metadata --------------------------------------------------------

pub fn ttl_defaults_to_zero_test() {
  assert ttl_of(request(full_server(), req("tools/list", ""))) == 0
  assert ttl_of(request(
      full_server(),
      req("resources/read", "\"uri\":\"test://greeting\","),
    ))
    == 0
}

pub fn ttl_reflected_on_discover_test() {
  let server = full_server() |> gleamcp.list_ttl_ms(30_000)
  assert ttl_of(request(server, req("server/discover", ""))) == 30_000
}

pub fn ttl_reflected_on_tools_list_test() {
  let server = full_server() |> gleamcp.list_ttl_ms(30_000)
  assert ttl_of(request(server, req("tools/list", ""))) == 30_000
}

pub fn ttl_reflected_on_resources_list_test() {
  let server = full_server() |> gleamcp.list_ttl_ms(30_000)
  assert ttl_of(request(server, req("resources/list", ""))) == 30_000
}

pub fn ttl_reflected_on_templates_list_test() {
  let server = full_server() |> gleamcp.list_ttl_ms(30_000)
  assert ttl_of(request(server, req("resources/templates/list", ""))) == 30_000
}

pub fn ttl_reflected_on_prompts_list_test() {
  let server = full_server() |> gleamcp.list_ttl_ms(30_000)
  assert ttl_of(request(server, req("prompts/list", ""))) == 30_000
}

pub fn ttl_reflected_on_resources_read_test() {
  let server = full_server() |> gleamcp.list_ttl_ms(30_000)
  let response =
    request(server, req("resources/read", "\"uri\":\"test://greeting\","))
  assert ttl_of(response) == 30_000
}

pub fn cache_scope_private_by_default_test() {
  assert scope_of(request(full_server(), req("tools/list", ""))) == "private"
  assert scope_of(request(full_server(), req("prompts/list", ""))) == "private"
}

pub fn cache_scope_public_test() {
  let server = full_server() |> gleamcp.publicly_cacheable()
  assert scope_of(request(server, req("server/discover", ""))) == "public"
  assert scope_of(request(server, req("tools/list", ""))) == "public"
  assert scope_of(request(
      server,
      req("resources/read", "\"uri\":\"test://greeting\","),
    ))
    == "public"
}

pub fn tools_call_has_no_cache_metadata_test() {
  let response =
    request(
      full_server(),
      req("tools/call", "\"name\":\"echo\",\"arguments\":{\"text\":\"hi\"},"),
    )
  assert ttl_or_absent(response) == -1
  assert scope_or_absent(response) == "absent"
}

pub fn prompts_get_has_no_cache_metadata_test() {
  let response =
    request(
      full_server(),
      req("prompts/get", "\"name\":\"review\",\"arguments\":{\"file\":\"a\"},"),
    )
  assert ttl_or_absent(response) == -1
  assert scope_or_absent(response) == "absent"
}

// --- tools/list ------------------------------------------------------------

fn listed_tool_names(response: json.Json) -> List(String) {
  decode_response(
    response,
    decode.at(
      ["result", "tools"],
      decode.list(decode.at(["name"], decode.string)),
    ),
  )
}

pub fn tools_list_empty_test() {
  let response = request(base_server(), req("tools/list", ""))
  assert listed_tool_names(response) == []
}

pub fn tools_list_registration_order_test() {
  // Deterministic ordering is a spec SHOULD, to keep client caches warm.
  let handler = fn(_, _) { tool.text("ok") }
  let server =
    base_server()
    |> gleamcp.tool(tool.new("charlie"), args.none(), handler)
    |> gleamcp.tool(tool.new("alpha"), args.none(), handler)
    |> gleamcp.tool(tool.new("bravo"), args.none(), handler)
  let response = request(server, req("tools/list", ""))
  assert listed_tool_names(response) == ["charlie", "alpha", "bravo"]
}

pub fn tools_list_declared_fields_test() {
  let response = request(full_server(), req("tools/list", ""))
  let decoder =
    decode.at(["result", "tools"], {
      decode.list({
        use name <- decode.field("name", decode.string)
        use title <- decode.field("title", decode.string)
        use description <- decode.field("description", decode.string)
        decode.success(#(name, title, description))
      })
    })
  let tools = decode_response(response, decoder)
  assert tools == [#("echo", "Echo", "Echoes text back")]
}

pub fn tools_list_annotations_test() {
  let response = request(full_server(), req("tools/list", ""))
  let hints =
    decode_response(
      response,
      decode.at(
        ["result", "tools"],
        decode.list(
          decode.at(["annotations"], {
            use read_only <- decode.field("readOnlyHint", decode.bool)
            use destructive <- decode.field("destructiveHint", decode.bool)
            use idempotent <- decode.field("idempotentHint", decode.bool)
            use open_world <- decode.field("openWorldHint", decode.bool)
            decode.success(#(read_only, destructive, idempotent, open_world))
          }),
        ),
      ),
    )
  // read_only was set; the rest keep their conservative defaults.
  assert hints == [#(True, True, False, True)]
}

pub fn tools_list_annotations_absent_when_unset_test() {
  let server =
    base_server()
    |> gleamcp.tool(tool.new("plain"), args.none(), fn(_, _) { tool.text("x") })
  let response = request(server, req("tools/list", ""))
  let annotated =
    decode_response(
      response,
      decode.at(
        ["result", "tools"],
        decode.list({
          use present <- decode.optional_field(
            "annotations",
            False,
            decode.dynamic |> decode.map(fn(_) { True }),
          )
          decode.success(present)
        }),
      ),
    )
  assert annotated == [False]
}

pub fn tools_list_input_schema_test() {
  let response = request(full_server(), req("tools/list", ""))
  let schema_types =
    decode_response(
      response,
      decode.at(
        ["result", "tools"],
        decode.list(decode.at(["inputSchema", "type"], decode.string)),
      ),
    )
  assert schema_types == ["object"]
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
}

pub fn tools_list_includes_task_tools_test() {
  // Task tools are listed identically to sync tools, in registration order.
  let server =
    base_server()
    |> gleamcp.tool(tool.new("sync_one"), args.none(), fn(_, _) {
      tool.text("ok")
    })
    |> gleamcp.task_tool(
      tool.new("task_one") |> tool.description("Long-running"),
      args.none(),
      task.Config(ttl_ms: Some(60_000), poll_interval_ms: 10),
      fn(_, _, _handle) { tool.text("done") },
    )
  let response = request(server, req("tools/list", ""))
  assert listed_tool_names(response) == ["sync_one", "task_one"]
  let schema_types =
    decode_response(
      response,
      decode.at(
        ["result", "tools"],
        decode.list(decode.at(["inputSchema", "type"], decode.string)),
      ),
    )
  assert schema_types == ["object", "object"]
}

// --- tools/call ------------------------------------------------------------

pub fn tools_call_unknown_tool_test() {
  let code =
    request_error(
      full_server(),
      req("tools/call", "\"name\":\"nope\",\"arguments\":{},"),
    )
  assert code == -32_602
}

pub fn tools_call_missing_name_test() {
  assert request_error(full_server(), req("tools/call", "")) == -32_602
}

pub fn tools_call_arguments_omitted_all_optional_test() {
  // "arguments" is optional in tools/call: omitting the key behaves
  // exactly like sending "arguments":{}, so all defaults apply.
  let server =
    base_server()
    |> gleamcp.tool(
      tool.new("greet"),
      {
        use name <- args.optional("name", args.string(), default: "world")
        args.to(name)
      },
      fn(name, _ctx) { tool.text("hello " <> name) },
    )
  let response = request(server, req("tools/call", "\"name\":\"greet\","))
  assert first_text(response, ["result", "content"]) == "hello world"
}

pub fn tools_call_empty_arguments_all_optional_test() {
  // An explicit empty arguments object applies every default.
  let server =
    base_server()
    |> gleamcp.tool(
      tool.new("greet"),
      {
        use name <- args.optional("name", args.string(), default: "world")
        args.to(name)
      },
      fn(name, _ctx) { tool.text("hello " <> name) },
    )
  let response =
    request(server, req("tools/call", "\"name\":\"greet\",\"arguments\":{},"))
  assert first_text(response, ["result", "content"]) == "hello world"
}

pub fn tools_call_arguments_omitted_required_is_error_test() {
  // Missing required arguments is a model-visible isError result, not a
  // protocol error.
  let response = request(full_server(), req("tools/call", "\"name\":\"echo\","))
  let is_error =
    decode_response(response, decode.at(["result", "isError"], decode.bool))
  assert is_error
  let message = first_text(response, ["result", "content"])
  assert string.contains(message, "Invalid arguments")
}

pub fn tools_call_missing_required_field_named_test() {
  // With an arguments object present, the validation error names the
  // missing required field so the model can self-correct.
  let response =
    request(
      full_server(),
      req("tools/call", "\"name\":\"echo\",\"arguments\":{},"),
    )
  let is_error =
    decode_response(response, decode.at(["result", "isError"], decode.bool))
  assert is_error
  assert string.contains(first_text(response, ["result", "content"]), "text")
}

pub fn tools_call_fail_sets_is_error_test() {
  let server =
    base_server()
    |> gleamcp.tool(tool.new("boom"), args.none(), fn(_, _ctx) {
      tool.fail("it broke")
    })
  let response = request(server, req("tools/call", "\"name\":\"boom\","))
  let is_error =
    decode_response(response, decode.at(["result", "isError"], decode.bool))
  assert is_error
  assert first_text(response, ["result", "content"]) == "it broke"
}

pub fn tools_call_success_omits_is_error_test() {
  let response =
    request(
      full_server(),
      req("tools/call", "\"name\":\"echo\",\"arguments\":{\"text\":\"hi\"},"),
    )
  let is_error =
    decode_response(
      response,
      decode.at(["result"], {
        use is_error <- decode.optional_field("isError", False, decode.bool)
        decode.success(is_error)
      }),
    )
  assert !is_error
}

pub fn tools_call_structured_content_test() {
  let server =
    base_server()
    |> gleamcp.tool(tool.new("calc"), args.none(), fn(_, _ctx) {
      tool.text("42")
      |> tool.structured(json.object([#("answer", json.int(42))]))
    })
  let response = request(server, req("tools/call", "\"name\":\"calc\","))
  let answer =
    decode_response(
      response,
      decode.at(["result", "structuredContent", "answer"], decode.int),
    )
  assert answer == 42
  assert first_text(response, ["result", "content"]) == "42"
}

pub fn tools_call_structured_backfills_text_test() {
  // With no unstructured content, a serialised copy is added for clients
  // that ignore structuredContent.
  let server =
    base_server()
    |> gleamcp.tool(tool.new("calc"), args.none(), fn(_, _ctx) {
      tool.ok([]) |> tool.structured(json.object([#("a", json.int(1))]))
    })
  let response = request(server, req("tools/call", "\"name\":\"calc\","))
  let text = first_text(response, ["result", "content"])
  let assert Ok(1) = json.parse(text, decode.at(["a"], decode.int))
}

pub fn tools_call_multi_content_test() {
  let server =
    base_server()
    |> gleamcp.tool(tool.new("multi"), args.none(), fn(_, _ctx) {
      tool.ok([content.text("first"), content.text("second")])
    })
  let response = request(server, req("tools/call", "\"name\":\"multi\","))
  let texts =
    decode_response(
      response,
      decode.at(
        ["result", "content"],
        decode.list(decode.at(["text"], decode.string)),
      ),
    )
  assert texts == ["first", "second"]
}

pub fn tools_call_context_data_test() {
  // The transport-supplied per-request data reaches the handler.
  let server =
    gleamcp.new("test-server", "1.2.3")
    |> gleamcp.tool(tool.new("whoami"), args.none(), fn(_, ctx) {
      tool.text("user: " <> ctx.data)
    })
  let assert gleamcp.Reply(response, None) =
    gleamcp.handle_message(
      server,
      req("tools/call", "\"name\":\"whoami\","),
      "ali",
      fn(_) { Nil },
    )
  assert first_text(response, ["result", "content"]) == "user: ali"
}

// --- Resources -------------------------------------------------------------

pub fn resources_list_shape_test() {
  let response = request(full_server(), req("resources/list", ""))
  let resources =
    decode_response(
      response,
      decode.at(
        ["result", "resources"],
        decode.list({
          use uri <- decode.field("uri", decode.string)
          use name <- decode.field("name", decode.string)
          use mime <- decode.field("mimeType", decode.string)
          decode.success(#(uri, name, mime))
        }),
      ),
    )
  assert resources == [#("test://greeting", "greeting", "text/plain")]
}

pub fn resources_list_empty_test() {
  let response = request(base_server(), req("resources/list", ""))
  let resources =
    decode_response(
      response,
      decode.at(["result", "resources"], decode.list(decode.dynamic)),
    )
  assert resources == []
}

pub fn resources_read_happy_path_test() {
  let response =
    request(
      full_server(),
      req("resources/read", "\"uri\":\"test://greeting\","),
    )
  let contents =
    decode_response(
      response,
      decode.at(
        ["result", "contents"],
        decode.list({
          use uri <- decode.field("uri", decode.string)
          use text <- decode.field("text", decode.string)
          decode.success(#(uri, text))
        }),
      ),
    )
  assert contents == [#("test://greeting", "hello")]
}

pub fn resources_read_unknown_uri_test() {
  // Resource-not-found became invalid params (-32602) in 2026-07-28.
  let code =
    request_error(
      full_server(),
      req("resources/read", "\"uri\":\"test://nope\","),
    )
  assert code == -32_602
}

pub fn resources_read_missing_uri_test() {
  assert request_error(full_server(), req("resources/read", "")) == -32_602
}

pub fn resources_read_blob_test() {
  let server =
    base_server()
    |> gleamcp.resource(
      resource.new(uri: "test://logo", name: "logo"),
      fn(_ctx) { Ok([resource.blob("test://logo", "aGVsbG8=", "image/png")]) },
    )
  let response =
    request(server, req("resources/read", "\"uri\":\"test://logo\","))
  let contents =
    decode_response(
      response,
      decode.at(
        ["result", "contents"],
        decode.list({
          use uri <- decode.field("uri", decode.string)
          use blob <- decode.field("blob", decode.string)
          use mime <- decode.field("mimeType", decode.string)
          decode.success(#(uri, blob, mime))
        }),
      ),
    )
  assert contents == [#("test://logo", "aGVsbG8=", "image/png")]
}

pub fn resources_read_handler_error_surfaces_test() {
  // A reader returning Error(rpc_error) surfaces that exact code.
  let server =
    base_server()
    |> gleamcp.resource(
      resource.new(uri: "test://locked", name: "locked"),
      fn(_ctx) { Error(jsonrpc.internal_error("storage offline")) },
    )
  let code =
    request_error(server, req("resources/read", "\"uri\":\"test://locked\","))
  assert code == -32_603
}

pub fn resources_templates_list_shape_test() {
  let response = request(full_server(), req("resources/templates/list", ""))
  let templates =
    decode_response(
      response,
      decode.at(
        ["result", "resourceTemplates"],
        decode.list({
          use uri_template <- decode.field("uriTemplate", decode.string)
          use name <- decode.field("name", decode.string)
          decode.success(#(uri_template, name))
        }),
      ),
    )
  assert templates == [#("test://note/{id}", "note")]
}

pub fn resources_templates_list_empty_test() {
  let response = request(base_server(), req("resources/templates/list", ""))
  let templates =
    decode_response(
      response,
      decode.at(["result", "resourceTemplates"], decode.list(decode.dynamic)),
    )
  assert templates == []
}

// --- Prompts ---------------------------------------------------------------

pub fn prompts_list_shape_test() {
  let response = request(full_server(), req("prompts/list", ""))
  let prompts =
    decode_response(
      response,
      decode.at(
        ["result", "prompts"],
        decode.list(decode.at(["name"], decode.string)),
      ),
    )
  assert prompts == ["review"]
}

pub fn prompts_list_argument_required_flags_test() {
  let response = request(full_server(), req("prompts/list", ""))
  let arguments =
    decode_response(
      response,
      decode.at(
        ["result", "prompts"],
        decode.list(decode.at(
          ["arguments"],
          decode.list({
            use name <- decode.field("name", decode.string)
            use required <- decode.field("required", decode.bool)
            decode.success(#(name, required))
          }),
        )),
      ),
    )
  assert arguments == [[#("file", True), #("style", False)]]
}

pub fn prompts_list_empty_test() {
  let response = request(base_server(), req("prompts/list", ""))
  let prompts =
    decode_response(
      response,
      decode.at(["result", "prompts"], decode.list(decode.dynamic)),
    )
  assert prompts == []
}

pub fn prompts_get_happy_path_test() {
  let response =
    request(
      full_server(),
      req(
        "prompts/get",
        "\"name\":\"review\",\"arguments\":{\"file\":\"a.gleam\"},",
      ),
    )
  let messages =
    decode_response(
      response,
      decode.at(
        ["result", "messages"],
        decode.list({
          use role <- decode.field("role", decode.string)
          use text <- decode.subfield(["content", "text"], decode.string)
          decode.success(#(role, text))
        }),
      ),
    )
  assert messages == [#("user", "review a.gleam")]
}

fn first_message_text(response: json.Json) -> String {
  let texts =
    decode_response(
      response,
      decode.at(
        ["result", "messages"],
        decode.list(decode.at(["content", "text"], decode.string)),
      ),
    )
  let assert [first, ..] = texts
  first
}

pub fn prompts_get_arguments_reach_handler_test() {
  // The handler observes the arguments dict from the request.
  let response =
    request(
      full_server(),
      req(
        "prompts/get",
        "\"name\":\"review\",\"arguments\":{\"file\":\"main.rs\"},",
      ),
    )
  assert first_message_text(response) == "review main.rs"
}

pub fn prompts_get_arguments_omitted_test() {
  // Omitting arguments passes an empty dict to the handler.
  let response =
    request(full_server(), req("prompts/get", "\"name\":\"review\","))
  assert first_message_text(response) == "review nothing"
}

pub fn prompts_get_description_present_test() {
  let server =
    base_server()
    |> gleamcp.prompt(prompt.new("described"), fn(_, _ctx) {
      Ok(
        prompt.result([prompt.assistant(content.text("hi"))])
        |> prompt.result_description("What this does"),
      )
    })
  let response = request(server, req("prompts/get", "\"name\":\"described\","))
  let description =
    decode_response(
      response,
      decode.at(["result", "description"], decode.string),
    )
  assert description == "What this does"
  let roles =
    decode_response(
      response,
      decode.at(
        ["result", "messages"],
        decode.list(decode.at(["role"], decode.string)),
      ),
    )
  assert roles == ["assistant"]
}

pub fn prompts_get_description_absent_test() {
  let response =
    request(
      full_server(),
      req("prompts/get", "\"name\":\"review\",\"arguments\":{\"file\":\"a\"},"),
    )
  let description =
    decode_response(
      response,
      decode.at(["result"], {
        use text <- decode.optional_field(
          "description",
          "absent",
          decode.string,
        )
        decode.success(text)
      }),
    )
  assert description == "absent"
}

pub fn prompts_get_unknown_prompt_test() {
  let code =
    request_error(full_server(), req("prompts/get", "\"name\":\"nope\","))
  assert code == -32_602
}

pub fn prompts_get_missing_name_test() {
  assert request_error(full_server(), req("prompts/get", "")) == -32_602
}

pub fn prompts_get_handler_error_passthrough_test() {
  let server =
    base_server()
    |> gleamcp.prompt(prompt.new("broken"), fn(_, _ctx) {
      Error(jsonrpc.RpcError(-32_099, "prompt store unavailable", None))
    })
  let code = request_error(server, req("prompts/get", "\"name\":\"broken\","))
  assert code == -32_099
}

// --- Tasks methods without a manager ---------------------------------------

pub fn tasks_get_without_manager_test() {
  let code =
    request_error(full_server(), req("tasks/get", "\"taskId\":\"task_x\","))
  assert code == -32_601
}

pub fn tasks_cancel_without_manager_test() {
  let code =
    request_error(full_server(), req("tasks/cancel", "\"taskId\":\"task_x\","))
  assert code == -32_601
}

pub fn tasks_update_without_manager_test() {
  let code =
    request_error(
      full_server(),
      req("tasks/update", "\"taskId\":\"task_x\",\"inputResponses\":{},"),
    )
  assert code == -32_601
}

// --- Notifications ---------------------------------------------------------

pub fn notification_cancelled_accepted_test() {
  let outcome =
    gleamcp.handle_message(
      full_server(),
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{}}",
      Nil,
      fn(_) { Nil },
    )
  assert outcome == gleamcp.Accepted
}

pub fn notification_unknown_method_accepted_test() {
  // Anything without an id is a notification, even an unknown method:
  // there is no id to attach an error to.
  let outcome =
    gleamcp.handle_message(
      full_server(),
      "{\"jsonrpc\":\"2.0\",\"method\":\"totally/unknown\",\"params\":{}}",
      Nil,
      fn(_) { Nil },
    )
  assert outcome == gleamcp.Accepted
}

// --- Outcome error_code plumbing -------------------------------------------

pub fn outcome_unknown_method_code_test() {
  let assert gleamcp.Reply(_, Some(-32_601)) =
    gleamcp.handle_message(full_server(), req("no/such", ""), Nil, fn(_) { Nil })
}

pub fn outcome_version_error_code_test() {
  let assert gleamcp.Reply(_, Some(-32_022)) =
    gleamcp.handle_message(
      modern_only_server(),
      req_no_meta("tools/list"),
      Nil,
      fn(_) { Nil },
    )
}

pub fn outcome_success_has_no_code_test() {
  let assert gleamcp.Reply(_, None) =
    gleamcp.handle_message(full_server(), req("tools/list", ""), Nil, fn(_) {
      Nil
    })
}

pub fn unknown_method_is_method_not_found_test() {
  assert request_error(full_server(), req("bogus/method", "")) == -32_601
}

// --- Malformed bodies ------------------------------------------------------

pub fn invalid_json_parse_error_test() {
  let assert gleamcp.Reply(response, Some(-32_700)) =
    gleamcp.handle_message(full_server(), "{not json", Nil, fn(_) { Nil })
  // The id could not be determined, so it must be null.
  let id =
    decode_response(response, decode.at(["id"], decode.optional(decode.string)))
  assert id == None
}

pub fn array_body_invalid_request_test() {
  // 2026-07-28 has no batching, so an array of modern requests is not a
  // valid body. Legacy batches are a different matter — see below.
  let assert gleamcp.Reply(_, Some(-32_600)) =
    gleamcp.handle_message(
      full_server(),
      "[" <> req("tools/list", "") <> "]",
      Nil,
      fn(_) { Nil },
    )
}

pub fn number_body_invalid_request_test() {
  let assert gleamcp.Reply(_, Some(-32_600)) =
    gleamcp.handle_message(full_server(), "42", Nil, fn(_) { Nil })
}

pub fn string_body_invalid_request_test() {
  let assert gleamcp.Reply(_, Some(-32_600)) =
    gleamcp.handle_message(full_server(), "\"hello\"", Nil, fn(_) { Nil })
}

pub fn missing_jsonrpc_field_invalid_request_test() {
  let assert gleamcp.Reply(_, Some(-32_600)) =
    gleamcp.handle_message(
      full_server(),
      "{\"id\":1,\"method\":\"tools/list\"}",
      Nil,
      fn(_) { Nil },
    )
}

pub fn wrong_jsonrpc_version_invalid_request_test() {
  let assert gleamcp.Reply(_, Some(-32_600)) =
    gleamcp.handle_message(
      full_server(),
      "{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"tools/list\"}",
      Nil,
      fn(_) { Nil },
    )
}

pub fn string_request_id_echoed_test() {
  let response =
    request(
      full_server(),
      "{\"jsonrpc\":\"2.0\",\"id\":\"abc-123\",\"method\":\"tools/list\",\"params\":{"
        <> meta
        <> "}}",
    )
  let id = decode_response(response, decode.at(["id"], decode.string))
  assert id == "abc-123"
}

pub fn int_request_id_echoed_test() {
  let response =
    request(
      full_server(),
      "{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"tools/list\",\"params\":{"
        <> meta
        <> "}}",
    )
  let id = decode_response(response, decode.at(["id"], decode.int))
  assert id == 77
}

pub fn error_response_echoes_id_test() {
  let response =
    request_error_response(
      full_server(),
      "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"no/such\",\"params\":{"
        <> meta
        <> "}}",
    )
  let id = decode_response(response, decode.at(["id"], decode.int))
  assert id == 9
}
