//// Ask the user a question from inside a running task.
////
//// Calling `form` pauses the task's process until the user answers: the
//// task reports `input_required` to the polling client, the client shows
//// the form to the user, and the answer sent back via `tasks/update`
//// resumes the process. Form fields are described with `gleamcp/args`,
//// the same way tool arguments are.
////
//// ```gleam
//// fn delete_all(_args, _ctx, handle) {
////   let confirmation = {
////     use sure <- args.field("sure", args.bool())
////     args.to(sure)
////   }
////   case elicit.form(handle, "Really delete everything?", confirmation) {
////     Ok(elicit.Accepted(True)) -> do_delete(handle)
////     Ok(elicit.Accepted(False)) | Ok(elicit.Declined) | Ok(elicit.Cancelled) ->
////       tool.text("Nothing deleted")
////     Error(message) -> tool.fail(message)
////   }
//// }
//// ```

import gleam/bit_array
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/result
import gleam/string
import gleamcp/args.{type Args}
import gleamcp/task.{type Handle}

/// The user's answer to an elicitation.
pub type Outcome(a) {
  /// The user submitted the form; the value decoded with your spec.
  Accepted(a)
  /// The user explicitly declined.
  Declined
  /// The user dismissed the request without answering.
  Cancelled
}

/// Ask the user to fill in a form, blocking the calling task worker until
/// they answer. Errors if this task cannot elicit (detached handle, task
/// already finished) or if the response is malformed.
pub fn form(
  handle: Handle,
  message message: String,
  expecting spec: Args(a),
) -> Result(Outcome(a), String) {
  let request =
    json.object([
      #("method", json.string("elicitation/create")),
      #(
        "params",
        json.object([
          #("mode", json.string("form")),
          #("message", json.string(message)),
          #("requestedSchema", args.json_schema(spec)),
        ]),
      ),
    ])
  use response <- result.try(
    task.request_input(handle, key: new_key(), request: request)
    |> result.replace_error("Elicitation is not available for this task"),
  )
  decode_response(response, spec)
}

fn decode_response(
  response: Dynamic,
  spec: Args(a),
) -> Result(Outcome(a), String) {
  let decoder = {
    use action <- decode.field("action", decode.string)
    use content <- decode.optional_field(
      "content",
      dynamic.nil(),
      decode.dynamic,
    )
    decode.success(#(action, content))
  }
  use #(action, content) <- result.try(
    decode.run(response, decoder)
    |> result.replace_error("Malformed elicitation response"),
  )
  case action {
    "accept" -> args.run(spec, content) |> result.map(Accepted)
    "decline" -> Ok(Declined)
    "cancel" -> Ok(Cancelled)
    other -> Error("Unknown elicitation action: " <> other)
  }
}

fn new_key() -> String {
  crypto.strong_random_bytes(8)
  |> bit_array.base16_encode
  |> string.lowercase
}
