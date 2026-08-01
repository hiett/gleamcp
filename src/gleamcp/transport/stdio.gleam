//// The stdio transport binding: newline-delimited JSON-RPC over the
//// standard streams of a client-launched subprocess. `serve` blocks until
//// stdin closes. Log to stderr — anything else on stdout corrupts the
//// protocol stream.

import gleam/io
import gleam/json.{type Json}
import gleam/string
import gleamcp.{type Server}

/// Serve the given server over stdin/stdout until end of input.
/// `context` becomes `Context.data` for every request; a stdio server has
/// one client for its whole life, so one value covers the session.
pub fn serve(server: Server(ctx), context: ctx) -> Nil {
  case read_line() {
    Error(Nil) -> Nil
    Ok(line) -> {
      case string.trim(line) {
        "" -> Nil
        message ->
          case gleamcp.handle_message(server, message, context, print_json) {
            gleamcp.Reply(json, _) -> print_json(json)
            gleamcp.Accepted -> Nil
          }
      }
      serve(server, context)
    }
  }
}

fn print_json(json: Json) -> Nil {
  io.println(json.to_string(json))
}

@external(erlang, "gleamcp_ffi", "read_line")
fn read_line() -> Result(String, Nil)
