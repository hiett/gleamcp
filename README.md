# gleamcp

An experimental implementation of the [Model Context Protocol](https://modelcontextprotocol.io)
for building MCP servers in Gleam, targeting the very recent **2026-07-28**
spec revision (stateless protocol, `server/discover`, header-validated
Streamable HTTP).

Servers are **dual-era**: clients that open with the older `initialize`
handshake — which, today, is all of them — are served on the same endpoint
under the revision they negotiate there, while modern clients get the full
2026-07-28 treatment. `gleamcp.modern_only` refuses the older era once your
clients have caught up.

It leans into the BEAM: MCP Tasks are real processes under a real OTP
`simple_one_for_one` supervisor, and tool arguments are modelled once with
`gleamcp/args` to get both the JSON Schema and a typed decoder — handlers
receive your types, never `Dynamic`, and invalid calls are turned into
model-visible errors before your code runs.

```sh
gleam add gleamcp
```

```gleam
import gleamcp
import gleamcp/args
import gleamcp/tool
import gleamcp/transport/streamable_http

pub fn server() -> gleamcp.Server(Nil) {
  gleamcp.new("weather", "1.0.0")
  |> gleamcp.tool(
    tool.new("get_forecast")
      |> tool.description("Weather forecast for a location")
      |> tool.read_only,
    {
      use location <- args.field(
        "location",
        args.string() |> args.description("City name"),
      )
      use days <- args.optional("days", args.int(), default: 1)
      args.to(#(location, days))
    },
    fn(arguments, _context) {
      let #(location, days) = arguments
      tool.text(forecast_for(location, days))
    },
  )
}

// The HTTP transport is plain gleam/http — Request(String) in,
// Response(String) out — so it mounts in any Gleam web server; the
// gleamcp/transport/streamable_http docs show a mist adapter.
// Or serve a subprocess: server() |> stdio.serve(Nil)
```

Long-running tools become MCP tasks — one supervised process each, polled
via `tasks/get`, killed on `tasks/cancel`, crashes surfaced as `failed`.
A task can even pause for user input: the worker process just blocks inside
`elicit.form`, the task reports `input_required`, and `tasks/update` wakes
it back up:

```gleam
|> gleamcp.task_tool(
  tool.new("reindex"), args.none(), task.default_config(),
  fn(_args, _ctx, handle) {
    let confirmation = {
      use sure <- args.field("sure", args.bool())
      args.to(sure)
    }
    case elicit.form(handle, "Rebuild the search index?", confirmation) {
      Ok(elicit.Accepted(True)) -> {
        task.set_status_message(handle, "indexing documents")
        // minutes of work, in its own supervised process
        tool.text("done")
      }
      _ -> tool.text("skipped")
    }
  })
```

Servers are generic over a per-request context — this is where
authentication lives. The HTTP transport turns each request's credentials
into your own type (or rejects with 401 + `WWW-Authenticate`), and handlers
read it from `Context.data`; a server whose tools need a `User` cannot be
served without producing one:

```gleam
let config =
  streamable_http.authenticated(fn(req) {
    use token <- result.try(
      streamable_http.bearer_token(req)
      |> result.replace_error(streamable_http.Denied(Some(resource_metadata))),
    )
    verify(token) |> result.replace_error(streamable_http.Denied(None))
  })
// in your adapter: streamable_http.handle_with(server(), req, config)
// then in any handler: ctx.data is your verified User
```

Documentation: <https://gleamcp.hexdocs.pm/>

```sh
gleam test
```
