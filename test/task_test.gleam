//// Tests for the task manager (`gleamcp/task`), driven directly through
//// its Gleam API, plus wire-level coverage of `gleamcp/elicit`.

import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleamcp
import gleamcp/args
import gleamcp/elicit
import gleamcp/jsonrpc
import gleamcp/task
import gleamcp/tool

// --- Helpers ---------------------------------------------------------------

fn cfg() -> task.Config {
  task.Config(ttl_ms: None, poll_interval_ms: 10)
}

/// The integers `from` up to and including `to`, in ascending order.
fn range(from: Int, to: Int) -> List(Int) {
  int.range(from, to + 1, [], fn(acc, i) { [i, ..acc] })
  |> list.reverse
}

fn new_manager() -> task.Manager {
  let assert Ok(manager) = task.start()
  manager
}

/// Poll `cond` every `interval_ms` until it holds or `attempts` runs out.
fn wait_until(cond: fn() -> Bool, attempts: Int, interval_ms: Int) -> Bool {
  case cond() {
    True -> True
    False ->
      case attempts <= 0 {
        True -> False
        False -> {
          process.sleep(interval_ms)
          wait_until(cond, attempts - 1, interval_ms)
        }
      }
  }
}

/// Whether the task currently has the given status.
fn has_status(manager: task.Manager, id: String, status: task.Status) -> Bool {
  task.get(manager, id)
  |> result.map(fn(snapshot) { snapshot.status == status })
  |> result.unwrap(False)
}

/// Whether the task currently carries the given status message.
fn has_status_message(
  manager: task.Manager,
  id: String,
  message: String,
) -> Bool {
  task.get(manager, id)
  |> result.map(fn(snapshot) { snapshot.status_message == Some(message) })
  |> result.unwrap(False)
}

/// The number of outstanding input requests on the task.
fn request_count(manager: task.Manager, id: String) -> Int {
  task.get(manager, id)
  |> result.map(fn(snapshot) { list.length(snapshot.input_requests) })
  |> result.unwrap(0)
}

/// Poll until the task reaches `status`, then return the snapshot.
fn wait_for(
  manager: task.Manager,
  id: String,
  status: task.Status,
) -> task.Snapshot {
  let assert True =
    wait_until(fn() { has_status(manager, id, status) }, 200, 10)
  let assert Ok(snapshot) = task.get(manager, id)
  snapshot
}

/// Everything a test needs to control a parked worker. The worker's pid is
/// derived from the gate subject it owns, via `worker_pid`.
type Ctl {
  Ctl(handle: task.Handle, gate: Subject(String))
}

/// Start a task whose worker parks on a gate subject it owns. Send a string
/// to the gate to release the worker; it completes with that string as its
/// text result.
fn run_gated(
  manager: task.Manager,
  config: task.Config,
) -> #(task.Snapshot, Ctl) {
  let inbox = process.new_subject()
  let snapshot =
    task.spawn(manager, config, fn(handle) {
      let gate = process.new_subject()
      process.send(inbox, Ctl(handle, gate))
      tool.text(process.receive_forever(gate))
    })
  let assert Ok(ctl) = process.receive(inbox, 1000)
  #(snapshot, ctl)
}

/// Start a task whose worker blocks in `request_input` under key "k1" and
/// completes with the decoded string it was given.
fn run_input_task(manager: task.Manager) -> #(task.Snapshot, task.Handle) {
  let inbox = process.new_subject()
  let snapshot =
    task.spawn(manager, cfg(), fn(handle) {
      process.send(inbox, handle)
      case task.request_input(handle, key: "k1", request: json.string("q")) {
        Ok(value) ->
          case decode.run(value, decode.string) {
            Ok(text) -> tool.text("got: " <> text)
            Error(_) -> tool.fail("undecodable input")
          }
        Error(Nil) -> tool.fail("input unavailable")
      }
    })
  let assert Ok(handle) = process.receive(inbox, 1000)
  #(snapshot, handle)
}

fn drain(subject: Subject(a)) -> Nil {
  case process.receive(subject, 0) {
    Ok(_) -> drain(subject)
    Error(Nil) -> Nil
  }
}

// --- Initial snapshot ------------------------------------------------------

pub fn run_returns_working_snapshot_test() {
  let manager = new_manager()
  let #(snapshot, ctl) = run_gated(manager, cfg())
  assert snapshot.status == task.Working
  assert snapshot.status_message == None
  assert snapshot.input_requests == []
  process.send(ctl.gate, "done")
}

pub fn run_starts_with_no_result_or_error_test() {
  let manager = new_manager()
  let #(snapshot, ctl) = run_gated(manager, cfg())
  assert snapshot.result == None
  assert snapshot.error == None
  process.send(ctl.gate, "done")
}

pub fn run_id_shape_test() {
  let manager = new_manager()
  let snapshot = task.spawn(manager, cfg(), fn(_) { tool.text("ok") })
  assert string.starts_with(snapshot.id, "task_")
  assert string.length(snapshot.id) == 37
  let hex = string.drop_start(snapshot.id, 5)
  assert string.to_graphemes(hex)
    |> list.all(fn(c) { string.contains("0123456789abcdef", c) })
}

pub fn run_created_equals_last_updated_test() {
  let manager = new_manager()
  let #(snapshot, ctl) = run_gated(manager, cfg())
  assert snapshot.created_at == snapshot.last_updated_at
  process.send(ctl.gate, "done")
}

pub fn run_echoes_ttl_test() {
  let manager = new_manager()
  let snapshot =
    task.spawn(
      manager,
      task.Config(ttl_ms: Some(60_000), poll_interval_ms: 10),
      fn(_) { tool.text("ok") },
    )
  assert snapshot.ttl_ms == Some(60_000)
}

pub fn run_echoes_ttl_none_test() {
  let manager = new_manager()
  let snapshot = task.spawn(manager, cfg(), fn(_) { tool.text("ok") })
  assert snapshot.ttl_ms == None
}

pub fn run_echoes_poll_interval_test() {
  let manager = new_manager()
  let snapshot =
    task.spawn(manager, task.Config(ttl_ms: None, poll_interval_ms: 123), fn(_) {
      tool.text("ok")
    })
  assert snapshot.poll_interval_ms == 123
}

pub fn ids_unique_across_many_tasks_test() {
  let manager = new_manager()
  let ids =
    list.map(range(1, 50), fn(_) {
      task.spawn(manager, cfg(), fn(_) { tool.text("x") }).id
    })
  assert list.length(list.unique(ids)) == 50
}

// --- Completion ------------------------------------------------------------

pub fn completes_with_text_result_test() {
  let manager = new_manager()
  let snapshot = task.spawn(manager, cfg(), fn(_) { tool.text("done") })
  let completed = wait_for(manager, snapshot.id, task.Completed)
  assert completed.result == Some(tool.text("done"))
  assert completed.error == None
}

pub fn completion_updates_last_updated_test() {
  let manager = new_manager()
  let #(snapshot, ctl) = run_gated(manager, cfg())
  process.sleep(20)
  process.send(ctl.gate, "done")
  let completed = wait_for(manager, snapshot.id, task.Completed)
  assert completed.created_at == snapshot.created_at
  assert completed.last_updated_at != snapshot.last_updated_at
}

pub fn completes_with_structured_result_test() {
  let manager = new_manager()
  let payload = json.object([#("answer", json.int(42))])
  let snapshot =
    task.spawn(manager, cfg(), fn(_) {
      tool.text("42") |> tool.structured(payload)
    })
  let completed = wait_for(manager, snapshot.id, task.Completed)
  let assert Some(result) = completed.result
  assert result.structured == Some(payload)
}

pub fn completes_with_is_error_result_test() {
  // A tool-level failure is still a *completed* task: the handler returned
  // a result, it just happens to carry isError for the model to see.
  let manager = new_manager()
  let snapshot = task.spawn(manager, cfg(), fn(_) { tool.fail("nope") })
  let completed = wait_for(manager, snapshot.id, task.Completed)
  assert completed.status == task.Completed
  let assert Some(result) = completed.result
  assert result.is_error
  assert completed.error == None
}

pub fn get_after_completion_stable_test() {
  let manager = new_manager()
  let snapshot = task.spawn(manager, cfg(), fn(_) { tool.text("stable") })
  let _ = wait_for(manager, snapshot.id, task.Completed)
  let assert Ok(first) = task.get(manager, snapshot.id)
  let assert Ok(second) = task.get(manager, snapshot.id)
  assert first == second
  assert first.status == task.Completed
}

pub fn get_two_tasks_independent_test() {
  let manager = new_manager()
  let a = task.spawn(manager, cfg(), fn(_) { tool.text("a") })
  let b = task.spawn(manager, cfg(), fn(_) { tool.text("b") })
  let done_a = wait_for(manager, a.id, task.Completed)
  let done_b = wait_for(manager, b.id, task.Completed)
  assert done_a.result == Some(tool.text("a"))
  assert done_b.result == Some(tool.text("b"))
}

// --- get -------------------------------------------------------------------

pub fn get_unknown_id_test() {
  let manager = new_manager()
  assert task.get(manager, "task_00000000000000000000000000000000")
    == Error(Nil)
}

// --- cancel ----------------------------------------------------------------

pub fn cancel_working_task_test() {
  let manager = new_manager()
  let #(snapshot, _ctl) = run_gated(manager, cfg())
  let assert Ok(cancelled) = task.cancel(manager, snapshot.id)
  assert cancelled.status == task.Cancelled
}

pub fn cancel_sets_status_message_test() {
  let manager = new_manager()
  let #(snapshot, _ctl) = run_gated(manager, cfg())
  let assert Ok(cancelled) = task.cancel(manager, snapshot.id)
  assert cancelled.status_message == Some("Cancelled by client")
}

pub fn cancel_then_get_shows_cancelled_test() {
  let manager = new_manager()
  let #(snapshot, _ctl) = run_gated(manager, cfg())
  let assert Ok(_) = task.cancel(manager, snapshot.id)
  let assert Ok(current) = task.get(manager, snapshot.id)
  assert current.status == task.Cancelled
  assert current.status_message == Some("Cancelled by client")
}

pub fn cancel_unknown_id_test() {
  let manager = new_manager()
  assert task.cancel(manager, "task_00000000000000000000000000000000")
    == Error(Nil)
}

pub fn cancel_completed_task_keeps_completed_test() {
  // Terminal states never transition: cancelling a finished task is
  // acknowledged but changes nothing.
  let manager = new_manager()
  let snapshot = task.spawn(manager, cfg(), fn(_) { tool.text("done") })
  let _ = wait_for(manager, snapshot.id, task.Completed)
  let assert Ok(after_cancel) = task.cancel(manager, snapshot.id)
  assert after_cancel.status == task.Completed
  assert after_cancel.result == Some(tool.text("done"))
  let assert Ok(current) = task.get(manager, snapshot.id)
  assert current.status == task.Completed
}

pub fn cancel_twice_is_noop_test() {
  let manager = new_manager()
  let #(snapshot, _ctl) = run_gated(manager, cfg())
  let assert Ok(first) = task.cancel(manager, snapshot.id)
  assert first.status == task.Cancelled
  let assert Ok(second) = task.cancel(manager, snapshot.id)
  assert second.status == task.Cancelled
  assert second.last_updated_at == first.last_updated_at
}

pub fn cancelled_task_keeps_no_result_test() {
  let manager = new_manager()
  let #(snapshot, _ctl) = run_gated(manager, cfg())
  let assert Ok(_) = task.cancel(manager, snapshot.id)
  let assert Ok(current) = task.get(manager, snapshot.id)
  assert current.result == None
  assert current.error == None
}

pub fn cancel_kills_looping_worker_test() {
  // After cancellation the worker must be genuinely dead: a worker that
  // loops sending ticks stops producing them.
  let manager = new_manager()
  let ticks = process.new_subject()
  let snapshot = task.spawn(manager, cfg(), fn(_) { tick_forever(ticks) })
  let assert Ok(Nil) = process.receive(ticks, 1000)
  let assert Ok(_) = task.cancel(manager, snapshot.id)
  // Let any in-flight ticks land, then require silence.
  process.sleep(30)
  drain(ticks)
  process.sleep(60)
  assert process.receive(ticks, 10) == Error(Nil)
}

fn tick_forever(out: Subject(Nil)) -> tool.ToolResult {
  process.send(out, Nil)
  process.sleep(5)
  tick_forever(out)
}

// --- Crash handling --------------------------------------------------------

pub fn crashed_worker_marks_task_failed_test() {
  let manager = new_manager()
  let snapshot = task.spawn(manager, cfg(), fn(_) { panic as "boom" })
  let failed = wait_for(manager, snapshot.id, task.Failed)
  assert failed.status == task.Failed
  assert failed.result == None
}

pub fn crash_error_is_internal_error_test() {
  let manager = new_manager()
  let snapshot = task.spawn(manager, cfg(), fn(_) { panic as "boom" })
  let failed = wait_for(manager, snapshot.id, task.Failed)
  let assert Some(jsonrpc.RpcError(code, message, _)) = failed.error
  assert code == -32_603
  assert string.contains(message, "Task process exited")
  assert failed.status_message == Some("Task process exited")
}

pub fn manager_survives_worker_crash_test() {
  let manager = new_manager()
  let crashed = task.spawn(manager, cfg(), fn(_) { panic as "boom" })
  let _ = wait_for(manager, crashed.id, task.Failed)
  // The manager still serves new tasks afterwards.
  let snapshot = task.spawn(manager, cfg(), fn(_) { tool.text("still here") })
  let completed = wait_for(manager, snapshot.id, task.Completed)
  assert completed.result == Some(tool.text("still here"))
}

pub fn crash_leaves_other_tasks_running_test() {
  let manager = new_manager()
  let #(kept, ctl) = run_gated(manager, cfg())
  let crashed = task.spawn(manager, cfg(), fn(_) { panic as "boom" })
  let _ = wait_for(manager, crashed.id, task.Failed)
  let assert Ok(current) = task.get(manager, kept.id)
  assert current.status == task.Working
  process.send(ctl.gate, "survived")
  let completed = wait_for(manager, kept.id, task.Completed)
  assert completed.result == Some(tool.text("survived"))
}

// --- set_status ------------------------------------------------------------

pub fn set_status_reflected_in_snapshot_test() {
  let manager = new_manager()
  let #(snapshot, ctl) = run_gated(manager, cfg())
  task.set_status_message(ctl.handle, "step 1")
  let assert True =
    wait_until(
      fn() { has_status_message(manager, snapshot.id, "step 1") },
      100,
      10,
    )
  let assert Ok(current) = task.get(manager, snapshot.id)
  assert current.status == task.Working
  process.send(ctl.gate, "done")
}

pub fn set_status_updates_last_updated_test() {
  let manager = new_manager()
  let #(snapshot, ctl) = run_gated(manager, cfg())
  process.sleep(15)
  task.set_status_message(ctl.handle, "moved")
  let assert True =
    wait_until(
      fn() { has_status_message(manager, snapshot.id, "moved") },
      100,
      10,
    )
  let assert Ok(current) = task.get(manager, snapshot.id)
  assert current.last_updated_at != snapshot.last_updated_at
  process.send(ctl.gate, "done")
}

pub fn set_status_latest_wins_test() {
  let manager = new_manager()
  let #(snapshot, ctl) = run_gated(manager, cfg())
  task.set_status_message(ctl.handle, "one")
  task.set_status_message(ctl.handle, "two")
  let assert True =
    wait_until(
      fn() { has_status_message(manager, snapshot.id, "two") },
      100,
      10,
    )
  process.send(ctl.gate, "done")
}

pub fn set_status_detached_is_noop_test() {
  assert task.set_status_message(task.detached(), "ignored") == Nil
}

// --- is_cancelled ----------------------------------------------------------

pub fn is_cancelled_false_while_working_test() {
  let manager = new_manager()
  let #(_snapshot, ctl) = run_gated(manager, cfg())
  assert !task.is_cancelled(ctl.handle)
  process.send(ctl.gate, "done")
}

pub fn is_cancelled_true_after_cancel_test() {
  let manager = new_manager()
  let #(snapshot, ctl) = run_gated(manager, cfg())
  let assert Ok(_) = task.cancel(manager, snapshot.id)
  assert task.is_cancelled(ctl.handle)
}

pub fn is_cancelled_true_for_expired_task_test() {
  // Once a task has been discarded its handle reports cancelled, so a
  // straggling checkpointing worker stops doing work.
  let manager = new_manager()
  let inbox = process.new_subject()
  let snapshot =
    task.spawn(
      manager,
      task.Config(ttl_ms: Some(50), poll_interval_ms: 10),
      fn(handle) {
        process.send(inbox, handle)
        tool.text("quick")
      },
    )
  let assert Ok(handle) = process.receive(inbox, 1000)
  let _ = wait_for(manager, snapshot.id, task.Completed)
  let assert True =
    wait_until(fn() { task.get(manager, snapshot.id) == Error(Nil) }, 50, 10)
  assert task.is_cancelled(handle)
}

pub fn is_cancelled_false_for_detached_test() {
  assert !task.is_cancelled(task.detached())
}

// --- TTL expiry ------------------------------------------------------------

pub fn ttl_discards_expired_terminal_task_test() {
  let manager = new_manager()
  let snapshot =
    task.spawn(
      manager,
      task.Config(ttl_ms: Some(50), poll_interval_ms: 10),
      fn(_) { tool.text("quick") },
    )
  let _ = wait_for(manager, snapshot.id, task.Completed)
  process.sleep(150)
  let assert True =
    wait_until(fn() { task.get(manager, snapshot.id) == Error(Nil) }, 30, 10)
}

pub fn ttl_keeps_running_task_past_ttl_test() {
  // A task still running past its TTL is not discarded; only tasks that
  // are both expired and terminal are dropped.
  let manager = new_manager()
  let #(snapshot, ctl) =
    run_gated(manager, task.Config(ttl_ms: Some(50), poll_interval_ms: 10))
  process.sleep(150)
  let assert Ok(current) = task.get(manager, snapshot.id)
  assert current.status == task.Working
  process.send(ctl.gate, "done")
}

pub fn ttl_none_task_persists_test() {
  let manager = new_manager()
  let snapshot = task.spawn(manager, cfg(), fn(_) { tool.text("keeper") })
  let _ = wait_for(manager, snapshot.id, task.Completed)
  process.sleep(100)
  let assert Ok(current) = task.get(manager, snapshot.id)
  assert current.status == task.Completed
}

pub fn expired_task_cancel_is_unknown_test() {
  let manager = new_manager()
  let snapshot =
    task.spawn(
      manager,
      task.Config(ttl_ms: Some(50), poll_interval_ms: 10),
      fn(_) { tool.text("quick") },
    )
  let _ = wait_for(manager, snapshot.id, task.Completed)
  let assert True =
    wait_until(fn() { task.get(manager, snapshot.id) == Error(Nil) }, 50, 10)
  assert task.cancel(manager, snapshot.id) == Error(Nil)
}

// --- request_input / provide_input -----------------------------------------

pub fn request_input_moves_to_input_required_test() {
  let manager = new_manager()
  let #(snapshot, _handle) = run_input_task(manager)
  let waiting = wait_for(manager, snapshot.id, task.InputRequired)
  assert waiting.status == task.InputRequired
  // Cleanup: answer so the worker exits.
  let assert Ok(Nil) =
    task.provide_input(manager, snapshot.id, [#("k1", dynamic.string("bye"))])
}

pub fn request_input_surfaces_request_json_test() {
  let manager = new_manager()
  let #(snapshot, _handle) = run_input_task(manager)
  let waiting = wait_for(manager, snapshot.id, task.InputRequired)
  let assert [#(key, request)] = waiting.input_requests
  assert key == "k1"
  assert json.to_string(request) == json.to_string(json.string("q"))
  let assert Ok(Nil) =
    task.provide_input(manager, snapshot.id, [#("k1", dynamic.string("bye"))])
}

pub fn provide_input_wakes_worker_test() {
  let manager = new_manager()
  let #(snapshot, _handle) = run_input_task(manager)
  let _ = wait_for(manager, snapshot.id, task.InputRequired)
  let assert Ok(Nil) =
    task.provide_input(manager, snapshot.id, [#("k1", dynamic.string("hello"))])
  let completed = wait_for(manager, snapshot.id, task.Completed)
  assert completed.result == Some(tool.text("got: hello"))
}

pub fn provide_input_value_reaches_worker_test() {
  // The undecoded Dynamic handed back by the client round-trips to the
  // blocked worker unchanged; here it echoes it through a subject.
  let manager = new_manager()
  let inbox = process.new_subject()
  let echoed = process.new_subject()
  let snapshot =
    task.spawn(manager, cfg(), fn(handle) {
      process.send(inbox, handle)
      let assert Ok(value) =
        task.request_input(handle, key: "n", request: json.string("number?"))
      process.send(echoed, value)
      tool.text("ok")
    })
  let assert Ok(_handle) = process.receive(inbox, 1000)
  let _ = wait_for(manager, snapshot.id, task.InputRequired)
  let assert Ok(Nil) =
    task.provide_input(manager, snapshot.id, [#("n", dynamic.int(42))])
  let assert Ok(value) = process.receive(echoed, 1000)
  assert decode.run(value, decode.int) == Ok(42)
  let _ = wait_for(manager, snapshot.id, task.Completed)
}

pub fn provide_input_unknown_key_ignored_test() {
  let manager = new_manager()
  let #(snapshot, _handle) = run_input_task(manager)
  let _ = wait_for(manager, snapshot.id, task.InputRequired)
  // Unknown keys are acknowledged but ignored, as the extension requires.
  let assert Ok(Nil) =
    task.provide_input(manager, snapshot.id, [#("wrong", dynamic.string("v"))])
  process.sleep(30)
  let assert Ok(current) = task.get(manager, snapshot.id)
  assert current.status == task.InputRequired
  assert list.length(current.input_requests) == 1
  let assert Ok(Nil) =
    task.provide_input(manager, snapshot.id, [#("k1", dynamic.string("bye"))])
  let _ = wait_for(manager, snapshot.id, task.Completed)
}

pub fn partial_input_answers_leave_remaining_test() {
  let manager = new_manager()
  let #(snapshot, handle) = run_input_task(manager)
  let _ = wait_for(manager, snapshot.id, task.InputRequired)
  // A second requester adds a second pending key on the same task.
  let helper_out = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(
      helper_out,
      task.request_input(handle, key: "k2", request: json.string("q2")),
    )
  })
  let assert True =
    wait_until(fn() { request_count(manager, snapshot.id) == 2 }, 100, 10)
  // Answer only k2: the task stays InputRequired with k1 outstanding.
  let assert Ok(Nil) =
    task.provide_input(manager, snapshot.id, [#("k2", dynamic.string("two"))])
  let assert Ok(Ok(value)) = process.receive(helper_out, 1000)
  assert decode.run(value, decode.string) == Ok("two")
  let assert Ok(current) = task.get(manager, snapshot.id)
  assert current.status == task.InputRequired
  let assert [#("k1", _)] = current.input_requests
  // Answering the rest completes the task.
  let assert Ok(Nil) =
    task.provide_input(manager, snapshot.id, [#("k1", dynamic.string("one"))])
  let completed = wait_for(manager, snapshot.id, task.Completed)
  assert completed.result == Some(tool.text("got: one"))
}

pub fn answering_all_inputs_returns_to_working_test() {
  let manager = new_manager()
  let inbox = process.new_subject()
  let snapshot =
    task.spawn(manager, cfg(), fn(handle) {
      let gate = process.new_subject()
      process.send(inbox, gate)
      let assert Ok(_) =
        task.request_input(handle, key: "k", request: json.null())
      tool.text(process.receive_forever(gate))
    })
  let assert Ok(gate) = process.receive(inbox, 1000)
  let _ = wait_for(manager, snapshot.id, task.InputRequired)
  let assert Ok(Nil) =
    task.provide_input(manager, snapshot.id, [#("k", dynamic.bool(True))])
  // All requests answered: back to Working (the worker is parked on the
  // gate, so the status is observable), with no requests left.
  let working = wait_for(manager, snapshot.id, task.Working)
  assert working.input_requests == []
  process.send(gate, "after input")
  let completed = wait_for(manager, snapshot.id, task.Completed)
  assert completed.result == Some(tool.text("after input"))
}

pub fn provide_two_keys_at_once_test() {
  let manager = new_manager()
  let #(snapshot, handle) = run_input_task(manager)
  let _ = wait_for(manager, snapshot.id, task.InputRequired)
  let helper_out = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(
      helper_out,
      task.request_input(handle, key: "k2", request: json.string("q2")),
    )
  })
  let assert True =
    wait_until(fn() { request_count(manager, snapshot.id) == 2 }, 100, 10)
  let assert Ok(Nil) =
    task.provide_input(manager, snapshot.id, [
      #("k1", dynamic.string("one")),
      #("k2", dynamic.string("two")),
    ])
  let completed = wait_for(manager, snapshot.id, task.Completed)
  assert completed.result == Some(tool.text("got: one"))
  let assert Ok(Ok(value)) = process.receive(helper_out, 1000)
  assert decode.run(value, decode.string) == Ok("two")
}

pub fn provide_input_unknown_task_test() {
  let manager = new_manager()
  assert task.provide_input(manager, "task_00000000000000000000000000000000", [
      #("k", dynamic.string("v")),
    ])
    == Error(Nil)
}

pub fn request_input_detached_test() {
  // A detached handle cannot elicit: the client never sees the task, so
  // the request fails immediately rather than blocking forever.
  assert task.request_input(task.detached(), key: "k", request: json.null())
    == Error(Nil)
}

pub fn cancel_kills_worker_blocked_on_input_test() {
  let manager = new_manager()
  let inbox = process.new_subject()
  let snapshot =
    task.spawn(manager, cfg(), fn(handle) {
      let gate = process.new_subject()
      process.send(inbox, gate)
      let assert Ok(_) =
        task.request_input(handle, key: "k", request: json.null())
      tool.text(process.receive_forever(gate))
    })
  let assert Ok(gate) = process.receive(inbox, 1000)
  let assert Ok(pid) = process.subject_owner(gate)
  let _ = wait_for(manager, snapshot.id, task.InputRequired)
  let assert Ok(cancelled) = task.cancel(manager, snapshot.id)
  assert cancelled.status == task.Cancelled
  let assert True = wait_until(fn() { !process.is_alive(pid) }, 100, 10)
  let assert Ok(current) = task.get(manager, snapshot.id)
  assert current.status == task.Cancelled
}

// --- Concurrency -----------------------------------------------------------

pub fn twenty_concurrent_tasks_complete_test() {
  let manager = new_manager()
  let snapshots =
    list.map(range(1, 20), fn(i) {
      #(
        i,
        task.spawn(manager, cfg(), fn(_) { tool.text("r" <> int.to_string(i)) }),
      )
    })
  list.each(snapshots, fn(pair) {
    let #(i, snapshot) = pair
    let completed = wait_for(manager, snapshot.id, task.Completed)
    assert completed.result == Some(tool.text("r" <> int.to_string(i)))
  })
}

pub fn interleaved_cancels_and_gets_test() {
  let manager = new_manager()
  let tasks = list.map(range(1, 10), fn(i) { #(i, run_gated(manager, cfg())) })
  // Cancel the even ones while the odd ones keep working.
  list.each(tasks, fn(entry) {
    let #(i, #(snapshot, _ctl)) = entry
    case i % 2 == 0 {
      True -> {
        let assert Ok(cancelled) = task.cancel(manager, snapshot.id)
        assert cancelled.status == task.Cancelled
      }
      False -> Nil
    }
  })
  list.each(tasks, fn(entry) {
    let #(i, #(snapshot, _ctl)) = entry
    let assert Ok(current) = task.get(manager, snapshot.id)
    case i % 2 == 0 {
      True -> {
        assert current.status == task.Cancelled
      }
      False -> {
        assert current.status == task.Working
      }
    }
  })
  // Release the odd ones and check they all complete with their own value.
  list.each(tasks, fn(entry) {
    let #(i, #(_snapshot, ctl)) = entry
    case i % 2 == 0 {
      True -> Nil
      False -> process.send(ctl.gate, "v" <> int.to_string(i))
    }
  })
  list.each(tasks, fn(entry) {
    let #(i, #(snapshot, _ctl)) = entry
    case i % 2 == 0 {
      True -> Nil
      False -> {
        let completed = wait_for(manager, snapshot.id, task.Completed)
        assert completed.result == Some(tool.text("v" <> int.to_string(i)))
      }
    }
  })
}

// --- Elicitation over the wire ---------------------------------------------

const tasks_meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{\"extensions\":{\"io.modelcontextprotocol/tasks\":{}}}}"

fn request(server: gleamcp.Server(Nil), body: String) -> json.Json {
  let assert gleamcp.Reply(json, option.None) =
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

/// A server with one task tool that elicits a boolean confirmation and
/// reports every possible elicitation outcome as its result text.
fn elicit_server() -> gleamcp.Server(Nil) {
  let assert Ok(manager) = task.start()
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
}

fn start_confirm(server: gleamcp.Server(Nil)) -> String {
  let response =
    request(
      server,
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"confirm_op\",\"arguments\":{},"
        <> tasks_meta
        <> "}}",
    )
  decode_response(response, decode.at(["result", "taskId"], decode.string))
}

fn wire_get(server: gleamcp.Server(Nil), task_id: String) -> json.Json {
  request(
    server,
    "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tasks/get\",\"params\":{\"taskId\":\""
      <> task_id
      <> "\","
      <> tasks_meta
      <> "}}",
  )
}

fn wire_status(server: gleamcp.Server(Nil), task_id: String) -> String {
  decode_response(
    wire_get(server, task_id),
    decode.at(["result", "status"], decode.string),
  )
}

fn wire_wait_status(
  server: gleamcp.Server(Nil),
  task_id: String,
  want: String,
) -> Nil {
  let assert True =
    wait_until(fn() { wire_status(server, task_id) == want }, 200, 10)
  Nil
}

fn wire_input_key(server: gleamcp.Server(Nil), task_id: String) -> String {
  let requests =
    decode_response(
      wire_get(server, task_id),
      decode.at(
        ["result", "inputRequests"],
        decode.dict(decode.string, decode.dynamic),
      ),
    )
  let assert [key] = dict.keys(requests)
  key
}

fn wire_answer(
  server: gleamcp.Server(Nil),
  task_id: String,
  key: String,
  response: String,
) -> Nil {
  let _ =
    request(
      server,
      "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tasks/update\",\"params\":{\"taskId\":\""
        <> task_id
        <> "\",\"inputResponses\":{\""
        <> key
        <> "\":"
        <> response
        <> "},"
        <> tasks_meta
        <> "}}",
    )
  Nil
}

/// Drive the confirm_op tool to completion with the given elicitation
/// response and return the completed task's tasks/get response.
fn elicit_round_trip(response: String) -> json.Json {
  let server = elicit_server()
  let task_id = start_confirm(server)
  wire_wait_status(server, task_id, "input_required")
  let key = wire_input_key(server, task_id)
  wire_answer(server, task_id, key, response)
  wire_wait_status(server, task_id, "completed")
  wire_get(server, task_id)
}

pub fn elicit_decline_test() {
  let response = elicit_round_trip("{\"action\":\"decline\"}")
  assert first_text(response, ["result", "result", "content"]) == "declined"
}

pub fn elicit_cancel_action_test() {
  let response = elicit_round_trip("{\"action\":\"cancel\"}")
  assert first_text(response, ["result", "result", "content"]) == "dismissed"
}

pub fn elicit_accept_false_test() {
  let response =
    elicit_round_trip("{\"action\":\"accept\",\"content\":{\"sure\":false}}")
  assert first_text(response, ["result", "result", "content"]) == "rejected"
}

pub fn elicit_accept_bad_content_test() {
  // Accepted content failing the spec decode reaches the handler as an
  // Error it can surface with tool.fail.
  let response =
    elicit_round_trip("{\"action\":\"accept\",\"content\":{\"sure\":\"yes\"}}")
  let is_error =
    decode_response(
      response,
      decode.at(["result", "result", "isError"], decode.bool),
    )
  assert is_error
  let text = first_text(response, ["result", "result", "content"])
  assert string.contains(text, "sure")
}

pub fn elicit_malformed_response_test() {
  let response = elicit_round_trip("{\"foo\":1}")
  assert first_text(response, ["result", "result", "content"])
    == "Malformed elicitation response"
}

pub fn elicit_unknown_action_test() {
  let response = elicit_round_trip("{\"action\":\"maybe\"}")
  assert first_text(response, ["result", "result", "content"])
    == "Unknown elicitation action: maybe"
}

pub fn elicit_request_shape_test() {
  let server = elicit_server()
  let task_id = start_confirm(server)
  wire_wait_status(server, task_id, "input_required")
  let requests =
    decode_response(
      wire_get(server, task_id),
      decode.at(
        ["result", "inputRequests"],
        decode.dict(decode.string, decode.dynamic),
      ),
    )
  let assert [#(_key, elicitation)] = dict.to_list(requests)
  let assert Ok(method) =
    decode.run(elicitation, decode.at(["method"], decode.string))
  assert method == "elicitation/create"
  let assert Ok(mode) =
    decode.run(elicitation, decode.at(["params", "mode"], decode.string))
  assert mode == "form"
  let assert Ok(message) =
    decode.run(elicitation, decode.at(["params", "message"], decode.string))
  assert message == "Proceed?"
  let assert Ok(schema_type) =
    decode.run(
      elicitation,
      decode.at(["params", "requestedSchema", "type"], decode.string),
    )
  assert schema_type == "object"
  let assert Ok(required) =
    decode.run(
      elicitation,
      decode.at(
        ["params", "requestedSchema", "required"],
        decode.list(decode.string),
      ),
    )
  assert required == ["sure"]
  let assert Ok(sure_type) =
    decode.run(
      elicitation,
      decode.at(
        ["params", "requestedSchema", "properties", "sure", "type"],
        decode.string,
      ),
    )
  assert sure_type == "boolean"
  // Cleanup so the worker is not left blocked.
  let key = wire_input_key(server, task_id)
  wire_answer(server, task_id, key, "{\"action\":\"decline\"}")
  wire_wait_status(server, task_id, "completed")
}
