//// Build MCP servers targeting protocol revision 2026-07-28.
////
//// ```gleam
//// import gleamcp
//// import gleamcp/args
//// import gleamcp/tool
////
//// let server =
////   gleamcp.new("weather", "1.0.0")
////   |> gleamcp.instructions("Current weather conditions.")
////   |> gleamcp.tool(
////     tool.new("get_weather")
////       |> tool.description("Current weather for a location")
////       |> tool.read_only,
////     {
////       use location <- args.field("location", args.string())
////       use days <- args.optional("days", args.int(), default: 1)
////       args.to(#(location, days))
////     },
////     fn(arguments, context) { tool.text("...") },
////   )
//// ```
////
//// `handle_message` maps one JSON-RPC message string to a response,
//// independent of transport; serve over HTTP with
//// `gleamcp/transport/streamable_http` or a subprocess with
//// `gleamcp/transport/stdio`. The protocol is stateless: each request
//// carries its version and client capabilities in `_meta`.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleamcp/args.{type Args}
import gleamcp/context.{type Context, Context}
import gleamcp/jsonrpc.{type RpcError}
import gleamcp/prompt
import gleamcp/resource
import gleamcp/task
import gleamcp/tool

/// The protocol revision this toolkit implements.
pub const protocol_version = "2026-07-28"

/// All protocol revisions this toolkit can serve.
pub const supported_versions = ["2026-07-28"]

/// Cache scope for list results, mirroring HTTP `Cache-Control` semantics.
/// `Private` (the default) confines caches to one authorization context.
pub type CacheScope {
  Public
  Private
}

type ErasedHandler(ctx) =
  fn(Dynamic, Context(ctx)) -> tool.ToolResult

type ErasedTaskHandler(ctx) =
  fn(Dynamic, Context(ctx), task.Handle) -> tool.ToolResult

/// A resource read handler.
pub type ResourceReader(ctx) =
  fn(Context(ctx)) -> Result(List(resource.Contents), RpcError)

/// A prompt handler. Receives the string arguments from `prompts/get`.
pub type PromptHandler(ctx) =
  fn(Dict(String, String), Context(ctx)) ->
    Result(prompt.PromptResult, RpcError)

type RegisteredTool(ctx) {
  SyncTool(tool: tool.Tool, handler: ErasedHandler(ctx))
  TaskTool(
    tool: tool.Tool,
    config: task.Config,
    handler: ErasedTaskHandler(ctx),
  )
}

type RegisteredResource(ctx) {
  RegisteredResource(resource: resource.Resource, read: ResourceReader(ctx))
}

type RegisteredPrompt(ctx) {
  RegisteredPrompt(prompt: prompt.Prompt, get: PromptHandler(ctx))
}

/// An MCP server definition. Immutable and shareable: dispatching a message
/// does not mutate it, so one value can serve every request.
///
/// `ctx` is your per-request context type (authentication and anything else
/// the transport derives for a request); handlers receive it inside their
/// `Context(ctx)`. Servers that need none use `Server(Nil)`.
pub opaque type Server(ctx) {
  Server(
    info: context.Implementation,
    instructions: Option(String),
    tools: List(RegisteredTool(ctx)),
    resources: List(RegisteredResource(ctx)),
    templates: List(resource.Template),
    prompts: List(RegisteredPrompt(ctx)),
    tasks: Option(task.Manager),
    list_ttl_ms: Int,
    cache_scope: CacheScope,
  )
}

/// A new server with the given implementation name and version.
pub fn new(name: String, version: String) -> Server(ctx) {
  Server(
    info: context.Implementation(name:, version:, title: None),
    instructions: None,
    tools: [],
    resources: [],
    templates: [],
    prompts: [],
    tasks: None,
    list_ttl_ms: 0,
    cache_scope: Private,
  )
}

/// Natural-language guidance for clients, e.g. for inclusion in a system
/// prompt. Returned from `server/discover`.
pub fn instructions(server: Server(ctx), text: String) -> Server(ctx) {
  Server(..server, instructions: Some(text))
}

/// How long clients may cache list results (`tools/list` and friends).
/// Defaults to 0: immediately stale. Negative values are treated as 0,
/// since the spec requires servers to send a `ttlMs` of at least 0.
pub fn list_ttl_ms(server: Server(ctx), ttl_ms: Int) -> Server(ctx) {
  Server(..server, list_ttl_ms: int.max(ttl_ms, 0))
}

/// Mark list results as shareable between users: `cacheScope` becomes
/// `"public"` instead of `"private"`.
///
/// The scope is a label for caches, not something this server enforces. A
/// cache normally keeps a separate entry per caller's credentials (on HTTP,
/// typically the bearer token); `"public"` permits one shared copy served
/// to everyone. Only safe when responses never depend on who is asking —
/// if any handler varies its output by `Context.data`, leave this off.
pub fn publicly_cacheable(server: Server(ctx)) -> Server(ctx) {
  Server(..server, cache_scope: Public)
}

/// Register a tool. The `gleamcp/args` spec supplies the tool's input
/// schema, and arguments are validated and decoded before your handler
/// runs: on mismatch the model receives an `isError` result describing
/// exactly which argument was wrong, and the handler is never called.
/// Tools are listed in registration order, which the spec asks to be
/// deterministic to keep client-side caches warm.
pub fn tool(
  server: Server(ctx),
  tool tool_definition: tool.Tool,
  args spec: Args(a),
  handler handler: fn(a, Context(ctx)) -> tool.ToolResult,
) -> Server(ctx) {
  let registered =
    SyncTool(
      tool.set_input_schema(tool_definition, args.json_schema(spec)),
      fn(arguments, ctx) {
        case args.run(spec, arguments) {
          Ok(value) -> handler(value, ctx)
          Error(message) -> tool.fail(message)
        }
      },
    )
  Server(..server, tools: list.append(server.tools, [registered]))
}

/// `tool` for long-running work, backed by an MCP task. When the calling
/// client declares the tasks extension the handler runs in its own
/// supervised process and the client polls `tasks/get` for the result;
/// otherwise the handler runs synchronously with a detached handle.
/// Requires `with_tasks`.
pub fn task_tool(
  server: Server(ctx),
  tool tool_definition: tool.Tool,
  args spec: Args(a),
  config config: task.Config,
  handler handler: fn(a, Context(ctx), task.Handle) -> tool.ToolResult,
) -> Server(ctx) {
  let registered =
    TaskTool(
      tool.set_input_schema(tool_definition, args.json_schema(spec)),
      config,
      fn(arguments, ctx, handle) {
        case args.run(spec, arguments) {
          Ok(value) -> handler(value, ctx, handle)
          Error(message) -> tool.fail(message)
        }
      },
    )
  Server(..server, tools: list.append(server.tools, [registered]))
}

/// Attach a task manager, enabling the tasks extension and the `tasks/get`,
/// `tasks/cancel`, and `tasks/update` methods.
pub fn with_tasks(server: Server(ctx), manager: task.Manager) -> Server(ctx) {
  Server(..server, tasks: Some(manager))
}

/// Register a readable resource.
pub fn resource(
  server: Server(ctx),
  resource: resource.Resource,
  read: ResourceReader(ctx),
) -> Server(ctx) {
  Server(
    ..server,
    resources: list.append(server.resources, [
      RegisteredResource(resource, read),
    ]),
  )
}

/// Advertise a resource template (RFC 6570). Reads of URIs matching a
/// template must be served by a resource registered with `resource`.
pub fn resource_template(
  server: Server(ctx),
  template: resource.Template,
) -> Server(ctx) {
  Server(..server, templates: list.append(server.templates, [template]))
}

/// Register a prompt.
pub fn prompt(
  server: Server(ctx),
  prompt: prompt.Prompt,
  get: PromptHandler(ctx),
) -> Server(ctx) {
  Server(
    ..server,
    prompts: list.append(server.prompts, [RegisteredPrompt(prompt, get)]),
  )
}

/// The outcome of handling one incoming message.
pub type Outcome {
  /// A response to send. `error_code` is set when the response is a
  /// JSON-RPC error, letting HTTP transports choose a status code.
  Reply(json: Json, error_code: Option(Int))
  /// The message was a notification; acknowledge with no body (HTTP 202).
  Accepted
}

/// Handle one raw JSON-RPC message. `notify` receives request-scoped
/// server-to-client notifications (progress); transports that cannot
/// stream may pass `fn(_) { Nil }`.
pub fn handle_message(
  server: Server(ctx),
  message: String,
  data data: ctx,
  notify notify: fn(Json) -> Nil,
) -> Outcome {
  case jsonrpc.decode_message(message) {
    Error(error) -> Reply(jsonrpc.error_response(None, error), Some(error.code))
    Ok(message) -> handle(server, message, data, notify)
  }
}

/// Handle an already-decoded JSON-RPC message. Transports that inspect the
/// message themselves (for header validation) use this to avoid decoding
/// twice.
pub fn handle(
  server: Server(ctx),
  message: jsonrpc.Message,
  data data: ctx,
  notify notify: fn(Json) -> Nil,
) -> Outcome {
  case message {
    jsonrpc.Notification(_, _) -> Accepted
    jsonrpc.Request(id, method, params) ->
      handle_request(server, id, method, params, data, notify)
  }
}

fn handle_request(
  server: Server(ctx),
  id: jsonrpc.Id,
  method: String,
  params: Dynamic,
  data: ctx,
  notify: fn(Json) -> Nil,
) -> Outcome {
  let meta = context.meta_from_params(params)
  // server/discover is exempt from the version check so clients can probe.
  use <- bool.lazy_guard(method == "server/discover", fn() {
    reply_ok(id, discover_result(server))
  })
  use version <- require(negotiate_version(meta.protocol_version), id)
  let ctx =
    Context(
      data:,
      protocol_version: version,
      client_info: meta.client_info,
      capabilities: meta.capabilities,
      progress_token: meta.progress_token,
      notify:,
    )
  dispatch(server, id, method, params, ctx)
}

fn negotiate_version(requested: Option(String)) -> Result(String, RpcError) {
  let supported = fn(version) { list.contains(supported_versions, version) }
  case option.map(requested, supported) {
    Some(True) -> {
      let assert Some(version) = requested
      Ok(version)
    }
    _ ->
      Error(jsonrpc.unsupported_protocol_version(requested, supported_versions))
  }
}

fn dispatch(
  server: Server(ctx),
  id: jsonrpc.Id,
  method: String,
  params: Dynamic,
  ctx: Context(ctx),
) -> Outcome {
  case method {
    "tools/list" -> tools_list(server, id)
    "tools/call" -> tools_call(server, id, params, ctx)
    "resources/list" -> resources_list(server, id)
    "resources/templates/list" -> templates_list(server, id)
    "resources/read" -> resources_read(server, id, params, ctx)
    "prompts/list" -> prompts_list(server, id)
    "prompts/get" -> prompts_get(server, id, params, ctx)
    "tasks/get" -> tasks_get(server, id, params)
    "tasks/cancel" -> tasks_cancel(server, id, params)
    "tasks/update" -> tasks_update(server, id, params)
    _ -> reply_error(id, jsonrpc.method_not_found(method))
  }
}

/// Early-return helper: unwrap a value or reply with the JSON-RPC error.
fn require(
  result: Result(a, RpcError),
  id: jsonrpc.Id,
  then: fn(a) -> Outcome,
) -> Outcome {
  case result {
    Ok(value) -> then(value)
    Error(error) -> reply_error(id, error)
  }
}

fn decode_params(
  params: Dynamic,
  decoder: decode.Decoder(a),
  or_message: String,
) -> Result(a, RpcError) {
  decode.run(params, decoder)
  |> result.replace_error(jsonrpc.invalid_params(or_message))
}

// --- Discovery -------------------------------------------------------------

fn capabilities_json(server: Server(ctx)) -> Json {
  let entry = fn(present, name) {
    case present {
      True -> [#(name, json.object([]))]
      False -> []
    }
  }
  let extensions = case server.tasks {
    Some(_) -> [
      #(
        "extensions",
        json.object([#(context.tasks_extension, json.object([]))]),
      ),
    ]
    None -> []
  }
  json.object(
    list.flatten([
      entry(server.tools != [], "tools"),
      entry(server.resources != [] || server.templates != [], "resources"),
      entry(server.prompts != [], "prompts"),
      extensions,
    ]),
  )
}

fn discover_result(server: Server(ctx)) -> Json {
  cacheable_result(
    server,
    list.flatten([
      [
        #("supportedVersions", json.array(supported_versions, json.string)),
        #("capabilities", capabilities_json(server)),
      ],
      case server.instructions {
        Some(text) -> [#("instructions", json.string(text))]
        None -> []
      },
    ]),
  )
}

// --- Tools -----------------------------------------------------------------

fn tools_list(server: Server(ctx), id: jsonrpc.Id) -> Outcome {
  let tools =
    list.map(server.tools, fn(registered) {
      case registered {
        SyncTool(t, _) -> t
        TaskTool(t, _, _) -> t
      }
    })
  reply_ok(
    id,
    cacheable_result(server, [#("tools", json.array(tools, tool.encode))]),
  )
}

fn tools_call(
  server: Server(ctx),
  id: jsonrpc.Id,
  params: Dynamic,
  ctx: Context(ctx),
) -> Outcome {
  let decoder = {
    use name <- decode.field("name", decode.string)
    use arguments <- decode.optional_field(
      "arguments",
      // Omitting the optional arguments key means `"arguments": {}`.
      dynamic.properties([]),
      decode.dynamic,
    )
    decode.success(#(name, arguments))
  }
  use #(name, arguments) <- require(
    decode_params(params, decoder, "tools/call requires a tool name"),
    id,
  )
  use registered <- require(find_tool(server, name), id)
  case registered {
    SyncTool(_, handler) ->
      reply_ok(
        id,
        complete_result(server, tool.result_fields(handler(arguments, ctx))),
      )
    TaskTool(_, config, handler) ->
      run_task_tool(server, id, config, handler, arguments, ctx)
  }
}

fn find_tool(
  server: Server(ctx),
  name: String,
) -> Result(RegisteredTool(ctx), RpcError) {
  list.find(server.tools, fn(registered) {
    case registered {
      SyncTool(t, _) -> t.name == name
      TaskTool(t, _, _) -> t.name == name
    }
  })
  |> result.replace_error(jsonrpc.invalid_params("Unknown tool: " <> name))
}

fn run_task_tool(
  server: Server(ctx),
  id: jsonrpc.Id,
  config: task.Config,
  handler: ErasedTaskHandler(ctx),
  arguments: Dynamic,
  ctx: Context(ctx),
) -> Outcome {
  case server.tasks, context.supports_tasks(ctx.capabilities) {
    Some(manager), True -> {
      let snapshot =
        task.spawn(manager, config, fn(handle) {
          handler(arguments, ctx, handle)
        })
      reply_ok(id, task_result(server, snapshot, result_type: "task"))
    }
    // The spec forbids returning a task to a client that did not declare
    // support: run synchronously instead.
    _, _ ->
      reply_ok(
        id,
        complete_result(
          server,
          tool.result_fields(handler(arguments, ctx, task.detached())),
        ),
      )
  }
}

// --- Resources -------------------------------------------------------------

fn resources_list(server: Server(ctx), id: jsonrpc.Id) -> Outcome {
  let resources = list.map(server.resources, fn(r) { r.resource })
  reply_ok(
    id,
    cacheable_result(server, [
      #("resources", json.array(resources, resource.encode)),
    ]),
  )
}

fn templates_list(server: Server(ctx), id: jsonrpc.Id) -> Outcome {
  reply_ok(
    id,
    cacheable_result(server, [
      #(
        "resourceTemplates",
        json.array(server.templates, resource.encode_template),
      ),
    ]),
  )
}

fn resources_read(
  server: Server(ctx),
  id: jsonrpc.Id,
  params: Dynamic,
  ctx: Context(ctx),
) -> Outcome {
  let decoder = {
    use uri <- decode.field("uri", decode.string)
    decode.success(uri)
  }
  use uri <- require(
    decode_params(params, decoder, "resources/read requires a uri"),
    id,
  )
  // Resource-not-found is -32602 (invalid params) as of 2026-07-28.
  use RegisteredResource(_, read) <- require(
    list.find(server.resources, fn(r) { r.resource.uri == uri })
      |> result.replace_error(jsonrpc.invalid_params(
        "Resource not found: " <> uri,
      )),
    id,
  )
  use contents <- require(read(ctx), id)
  reply_ok(
    id,
    cacheable_result(server, [
      #("contents", json.array(contents, resource.encode_contents)),
    ]),
  )
}

// --- Prompts ---------------------------------------------------------------

fn prompts_list(server: Server(ctx), id: jsonrpc.Id) -> Outcome {
  let prompts = list.map(server.prompts, fn(p) { p.prompt })
  reply_ok(
    id,
    cacheable_result(server, [#("prompts", json.array(prompts, prompt.encode))]),
  )
}

fn prompts_get(
  server: Server(ctx),
  id: jsonrpc.Id,
  params: Dynamic,
  ctx: Context(ctx),
) -> Outcome {
  let decoder = {
    use name <- decode.field("name", decode.string)
    use arguments <- decode.optional_field(
      "arguments",
      dict.new(),
      decode.dict(decode.string, decode.string),
    )
    decode.success(#(name, arguments))
  }
  use #(name, arguments) <- require(
    decode_params(params, decoder, "prompts/get requires a prompt name"),
    id,
  )
  use RegisteredPrompt(_, get) <- require(
    list.find(server.prompts, fn(p) { p.prompt.name == name })
      |> result.replace_error(jsonrpc.invalid_params("Unknown prompt: " <> name)),
    id,
  )
  use prompt_result <- require(get(arguments, ctx), id)
  reply_ok(id, complete_result(server, prompt.result_fields(prompt_result)))
}

// --- Tasks -----------------------------------------------------------------

fn task_id_params(params: Dynamic) -> Result(String, RpcError) {
  let decoder = {
    use task_id <- decode.field("taskId", decode.string)
    decode.success(task_id)
  }
  decode_params(params, decoder, "A taskId is required")
}

fn tasks_get(server: Server(ctx), id: jsonrpc.Id, params: Dynamic) -> Outcome {
  use manager <- require_tasks(server, id)
  use task_id <- require(task_id_params(params), id)
  use snapshot <- require(
    task.get(manager, task_id)
      |> result.replace_error(jsonrpc.invalid_params(
        "Unknown task: " <> task_id,
      )),
    id,
  )
  reply_ok(id, task_result(server, snapshot, result_type: "complete"))
}

fn tasks_cancel(
  server: Server(ctx),
  id: jsonrpc.Id,
  params: Dynamic,
) -> Outcome {
  use manager <- require_tasks(server, id)
  use task_id <- require(task_id_params(params), id)
  use _snapshot <- require(
    task.cancel(manager, task_id)
      |> result.replace_error(jsonrpc.invalid_params(
        "Unknown task: " <> task_id,
      )),
    id,
  )
  reply_ok(id, complete_result(server, []))
}

fn tasks_update(
  server: Server(ctx),
  id: jsonrpc.Id,
  params: Dynamic,
) -> Outcome {
  use manager <- require_tasks(server, id)
  let decoder = {
    use task_id <- decode.field("taskId", decode.string)
    use responses <- decode.field(
      "inputResponses",
      decode.dict(decode.string, decode.dynamic),
    )
    decode.success(#(task_id, dict.to_list(responses)))
  }
  use #(task_id, responses) <- require(
    decode_params(
      params,
      decoder,
      "tasks/update requires a taskId and inputResponses",
    ),
    id,
  )
  use Nil <- require(
    task.provide_input(manager, task_id, responses)
      |> result.replace_error(jsonrpc.invalid_params(
        "Unknown task: " <> task_id,
      )),
    id,
  )
  reply_ok(id, complete_result(server, []))
}

fn require_tasks(
  server: Server(ctx),
  id: jsonrpc.Id,
  then: fn(task.Manager) -> Outcome,
) -> Outcome {
  case server.tasks {
    Some(manager) -> then(manager)
    None -> reply_error(id, jsonrpc.method_not_found("tasks/*"))
  }
}

fn task_result(
  server: Server(ctx),
  snapshot: task.Snapshot,
  result_type result_type: String,
) -> Json {
  let status = case snapshot.status {
    task.Working -> "working"
    task.InputRequired -> "input_required"
    task.Completed -> "completed"
    task.Failed -> "failed"
    task.Cancelled -> "cancelled"
  }
  let base = [
    #("taskId", json.string(snapshot.id)),
    #("status", json.string(status)),
    #("createdAt", json.string(snapshot.created_at)),
    #("lastUpdatedAt", json.string(snapshot.last_updated_at)),
    #("ttlMs", case snapshot.ttl_ms {
      Some(ttl) -> json.int(ttl)
      None -> json.null()
    }),
    #("pollIntervalMs", json.int(snapshot.poll_interval_ms)),
  ]
  let status_message = case snapshot.status_message {
    Some(message) -> [#("statusMessage", json.string(message))]
    None -> []
  }
  let input_requests = case snapshot.status {
    task.InputRequired -> [
      #("inputRequests", json.object(snapshot.input_requests)),
    ]
    _ -> []
  }
  // completed carries the original tools/call result; failed the error.
  let payload = case snapshot.status, snapshot.result, snapshot.error {
    task.Completed, Some(result), _ -> [
      #(
        "result",
        json.object(envelope_fields(
          server,
          tool.result_fields(result),
          "complete",
        )),
      ),
    ]
    task.Failed, _, Some(error) -> [#("error", jsonrpc.encode_error(error))]
    _, _, _ -> []
  }
  json.object(envelope_fields(
    server,
    list.flatten([base, status_message, input_requests, payload]),
    result_type,
  ))
}

// --- Result envelopes ------------------------------------------------------

fn server_info_meta(server: Server(ctx)) -> #(String, Json) {
  let info = [
    #("name", json.string(server.info.name)),
    #("version", json.string(server.info.version)),
  ]
  #(
    "_meta",
    json.object([#("io.modelcontextprotocol/serverInfo", json.object(info))]),
  )
}

fn envelope_fields(
  server: Server(ctx),
  fields: List(#(String, Json)),
  result_type: String,
) -> List(#(String, Json)) {
  list.flatten([
    fields,
    [#("resultType", json.string(result_type)), server_info_meta(server)],
  ])
}

fn complete_result(server: Server(ctx), fields: List(#(String, Json))) -> Json {
  json.object(envelope_fields(server, fields, "complete"))
}

fn cacheable_result(
  server: Server(ctx),
  fields: List(#(String, Json)),
) -> Json {
  let scope = case server.cache_scope {
    Public -> "public"
    Private -> "private"
  }
  complete_result(
    server,
    list.flatten([
      fields,
      [
        #("ttlMs", json.int(server.list_ttl_ms)),
        #("cacheScope", json.string(scope)),
      ],
    ]),
  )
}

fn reply_ok(id: jsonrpc.Id, result: Json) -> Outcome {
  Reply(jsonrpc.response(id, result), None)
}

fn reply_error(id: jsonrpc.Id, error: RpcError) -> Outcome {
  Reply(jsonrpc.error_response(Some(id), error), Some(error.code))
}
