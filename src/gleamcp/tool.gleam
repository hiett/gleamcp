//// Tool definitions and tool results.
////
//// A tool's input schema is not set here: it comes from the `gleamcp/args`
//// spec you register the tool with, which also validates and decodes the
//// arguments before your handler runs.

import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleamcp/args.{type Args}
import gleamcp/content.{type Content}

/// Behavioural hints about a tool. All hints default to the most
/// conservative interpretation: not read-only, possibly destructive, not
/// idempotent, open world.
pub type Annotations {
  Annotations(
    read_only: Bool,
    destructive: Bool,
    idempotent: Bool,
    open_world: Bool,
  )
}

/// A tool definition: what appears in `tools/list`.
pub type Tool {
  Tool(
    name: String,
    title: Option(String),
    description: Option(String),
    input_schema: Json,
    output_schema: Option(Json),
    annotations: Option(Annotations),
  )
}

pub fn new(name: String) -> Tool {
  Tool(
    name:,
    title: None,
    description: None,
    input_schema: json.object([#("type", json.string("object"))]),
    output_schema: None,
    annotations: None,
  )
}

pub fn title(tool: Tool, title: String) -> Tool {
  Tool(..tool, title: Some(title))
}

pub fn description(tool: Tool, description: String) -> Tool {
  Tool(..tool, description: Some(description))
}

/// Declare the shape of the tool's `structuredContent`, modelled with the
/// same `gleamcp/args` combinators used for inputs. Only the schema is
/// used; nothing is decoded on the way out.
pub fn output(tool: Tool, spec: Args(a)) -> Tool {
  Tool(..tool, output_schema: Some(args.json_schema(spec)))
}

@internal
pub fn set_input_schema(tool: Tool, input_schema: Json) -> Tool {
  Tool(..tool, input_schema:)
}

fn default_annotations() -> Annotations {
  Annotations(
    read_only: False,
    destructive: True,
    idempotent: False,
    open_world: True,
  )
}

fn update_annotations(
  tool: Tool,
  update: fn(Annotations) -> Annotations,
) -> Tool {
  let current = option.unwrap(tool.annotations, default_annotations())
  Tool(..tool, annotations: Some(update(current)))
}

/// Hint that the tool does not modify its environment.
pub fn read_only(tool: Tool) -> Tool {
  update_annotations(tool, fn(a) { Annotations(..a, read_only: True) })
}

/// Hint that the tool only performs additive updates.
pub fn non_destructive(tool: Tool) -> Tool {
  update_annotations(tool, fn(a) { Annotations(..a, destructive: False) })
}

/// Hint that repeated calls with the same arguments have no further effect.
pub fn idempotent(tool: Tool) -> Tool {
  update_annotations(tool, fn(a) { Annotations(..a, idempotent: True) })
}

/// Hint that the tool's domain of interaction is closed (no external world).
pub fn closed_world(tool: Tool) -> Tool {
  update_annotations(tool, fn(a) { Annotations(..a, open_world: False) })
}

@internal
pub fn encode(tool: Tool) -> Json {
  [
    Some(#("name", json.string(tool.name))),
    option.map(tool.title, fn(t) { #("title", json.string(t)) }),
    option.map(tool.description, fn(d) { #("description", json.string(d)) }),
    Some(#("inputSchema", tool.input_schema)),
    option.map(tool.output_schema, fn(s) { #("outputSchema", s) }),
    option.map(tool.annotations, fn(a) {
      #("annotations", encode_annotations(a))
    }),
  ]
  |> option.values
  |> json.object
}

fn encode_annotations(annotations: Annotations) -> Json {
  json.object([
    #("readOnlyHint", json.bool(annotations.read_only)),
    #("destructiveHint", json.bool(annotations.destructive)),
    #("idempotentHint", json.bool(annotations.idempotent)),
    #("openWorldHint", json.bool(annotations.open_world)),
  ])
}

/// The outcome of running a tool.
///
/// Tool failures should be reported with `fail` (which sets `isError`) so
/// the model can see what went wrong and self-correct — not as protocol
/// errors.
pub type ToolResult {
  ToolResult(content: List(Content), structured: Option(Json), is_error: Bool)
}

/// A successful result with the given content blocks.
pub fn ok(content: List(Content)) -> ToolResult {
  ToolResult(content:, structured: None, is_error: False)
}

/// A successful result with a single text block.
pub fn text(text: String) -> ToolResult {
  ok([content.text(text)])
}

/// A failed result the model can see and react to.
pub fn fail(message: String) -> ToolResult {
  ToolResult(content: [content.text(message)], structured: None, is_error: True)
}

/// Attach structured content conforming to the tool's output schema. If the
/// result has no unstructured content yet, a serialised copy is added as a
/// text block for clients that ignore `structuredContent`.
pub fn structured(result: ToolResult, value: Json) -> ToolResult {
  let content = case result.content {
    [] -> [content.text(json.to_string(value))]
    other -> other
  }
  ToolResult(content:, structured: Some(value), is_error: result.is_error)
}

@internal
pub fn result_fields(result: ToolResult) -> List(#(String, Json)) {
  let fields = [#("content", json.array(result.content, content.encode))]
  let fields = case result.structured {
    Some(value) -> list.append(fields, [#("structuredContent", value)])
    None -> fields
  }
  case result.is_error {
    True -> list.append(fields, [#("isError", json.bool(True))])
    False -> fields
  }
}
