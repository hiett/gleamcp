//// OTP protocol tests for the task manager: the system message protocol
//// (`sys:*`), supervision, restarts, worker lifecycles, and process
//// hygiene. Erlang-side introspection lives in `gleamcp_test_ffi.erl`.

import gleam/dynamic
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result
import gleamcp/task
import gleamcp/tool

// --- FFI -------------------------------------------------------------------

@external(erlang, "gleamcp_test_ffi", "sys_get_status")
fn sys_get_status(pid: Pid) -> Bool

@external(erlang, "gleamcp_test_ffi", "sys_suspend")
fn sys_suspend(pid: Pid) -> Bool

@external(erlang, "gleamcp_test_ffi", "sys_resume")
fn sys_resume(pid: Pid) -> Bool

@external(erlang, "gleamcp_test_ffi", "count_children")
fn count_supervisor_workers(pid: Pid) -> Int

@external(erlang, "gleamcp_test_ffi", "process_info_message_queue")
fn message_queue_len(pid: Pid) -> Int

// --- Helpers ---------------------------------------------------------------

fn cfg() -> task.Config {
  task.Config(ttl_ms: None, poll_interval_ms: 10)
}

/// The integers `from` up to and including `to`, in ascending order.
fn range(from: Int, to: Int) -> List(Int) {
  int.range(from, to + 1, [], fn(acc, i) { [i, ..acc] })
  |> list.reverse
}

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

/// A task manager running as a named child of a real static supervisor.
/// Returns the supervisor pid, the manager's name, the manager's pid, and
/// the manager itself (via `task.named`).
fn start_supervised() {
  let name = process.new_name("gleamcp_tasks")
  let assert Ok(started) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(task.supervised(name))
    |> static_supervisor.start
  let assert Ok(manager_pid) = process.named(name)
  #(started.pid, name, manager_pid, task.named(name))
}

/// A parked worker's controls. The worker's pid is derived from the gate
/// subject it owns, via `worker_pid`.
type Ctl {
  Ctl(handle: task.Handle, gate: Subject(String))
}

fn worker_pid(ctl: Ctl) -> Pid {
  let assert Ok(pid) = process.subject_owner(ctl.gate)
  pid
}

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

// --- System message protocol -----------------------------------------------

pub fn manager_answers_sys_get_status_test() {
  // The manager is a proper OTP special process: sys:get_status works.
  let #(_sup, _name, manager_pid, _manager) = start_supervised()
  assert sys_get_status(manager_pid)
}

pub fn plain_process_is_not_a_special_process_test() {
  // Control for the helper: a plain process does not answer sys messages.
  let pid = process.spawn_unlinked(fn() { process.sleep(2000) })
  assert !sys_get_status(pid)
}

pub fn sys_suspend_defers_calls_until_resume_test() {
  let #(_sup, _name, manager_pid, manager) = start_supervised()
  let assert True = sys_suspend(manager_pid)
  // A call from another process does not return while suspended; the
  // request sits in the manager's mailbox instead.
  let results = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(
      results,
      task.get(manager, "task_00000000000000000000000000000000"),
    )
  })
  assert process.receive(results, 100) == Error(Nil)
  assert message_queue_len(manager_pid) >= 1
  // Resuming drains the queue and the call completes.
  let assert True = sys_resume(manager_pid)
  let assert Ok(Error(Nil)) = process.receive(results, 1000)
}

pub fn sys_suspend_queues_casts_test() {
  let #(_sup, _name, manager_pid, manager) = start_supervised()
  let #(snapshot, ctl) = run_gated(manager, cfg())
  let assert True = sys_suspend(manager_pid)
  list.each(range(1, 5), fn(i) {
    task.set_status_message(ctl.handle, "s" <> int.to_string(i))
  })
  assert message_queue_len(manager_pid) >= 5
  let assert True = sys_resume(manager_pid)
  let assert True =
    wait_until(fn() { has_status_message(manager, snapshot.id, "s5") }, 100, 10)
  process.send(ctl.gate, "done")
}

pub fn sys_resume_applies_backlog_test() {
  let #(_sup, _name, manager_pid, manager) = start_supervised()
  let #(snapshot, ctl) = run_gated(manager, cfg())
  let assert True = sys_suspend(manager_pid)
  task.set_status_message(ctl.handle, "queued while suspended")
  process.sleep(30)
  // Not applied yet: the manager is suspended.
  let assert True = sys_resume(manager_pid)
  let assert True =
    wait_until(
      fn() {
        has_status_message(manager, snapshot.id, "queued while suspended")
      },
      100,
      10,
    )
  process.send(ctl.gate, "done")
}

// --- Supervised startup ----------------------------------------------------

pub fn supervised_manager_registers_name_test() {
  let #(_sup, name, manager_pid, _manager) = start_supervised()
  let assert Ok(pid) = process.named(name)
  assert pid == manager_pid
  assert process.is_alive(manager_pid)
}

pub fn supervised_spec_restart_is_permanent_test() {
  let name = process.new_name("gleamcp_tasks_spec")
  let spec = task.supervised(name)
  assert spec.restart == supervision.Permanent
}

pub fn supervised_spec_is_worker_test() {
  let name = process.new_name("gleamcp_tasks_spec")
  let spec = task.supervised(name)
  assert spec.child_type == supervision.Worker(5000)
}

pub fn supervised_spec_start_returns_usable_manager_test() {
  let name = process.new_name("gleamcp_tasks_direct")
  let spec = task.supervised(name)
  let assert Ok(started) = spec.start()
  let manager = started.data
  let assert Ok(pid) = process.named(name)
  assert pid == started.pid
  let snapshot = task.spawn(manager, cfg(), fn(_) { tool.text("direct") })
  let completed = wait_for(manager, snapshot.id, task.Completed)
  assert completed.result == Some(tool.text("direct"))
}

pub fn static_supervisor_counts_one_worker_test() {
  let #(sup_pid, _name, _manager_pid, _manager) = start_supervised()
  assert count_supervisor_workers(sup_pid) == 1
}

pub fn named_manager_runs_tasks_test() {
  let #(_sup, _name, _pid, manager) = start_supervised()
  let snapshot = task.spawn(manager, cfg(), fn(_) { tool.text("supervised") })
  let completed = wait_for(manager, snapshot.id, task.Completed)
  assert completed.result == Some(tool.text("supervised"))
}

pub fn named_manager_get_test() {
  let #(_sup, _name, _pid, manager) = start_supervised()
  let #(snapshot, ctl) = run_gated(manager, cfg())
  let assert Ok(current) = task.get(manager, snapshot.id)
  assert current.status == task.Working
  process.send(ctl.gate, "done")
}

pub fn named_manager_cancel_test() {
  let #(_sup, _name, _pid, manager) = start_supervised()
  let #(snapshot, _ctl) = run_gated(manager, cfg())
  let assert Ok(cancelled) = task.cancel(manager, snapshot.id)
  assert cancelled.status == task.Cancelled
}

// --- Restart ---------------------------------------------------------------

/// Kill the manager and wait for the supervisor to register a replacement.
fn kill_and_await_restart(name, old_pid: Pid) -> Pid {
  process.kill(old_pid)
  let assert True =
    wait_until(
      fn() {
        case process.named(name) {
          Ok(pid) -> pid != old_pid
          Error(Nil) -> False
        }
      },
      200,
      10,
    )
  let assert Ok(new_pid) = process.named(name)
  new_pid
}

pub fn killed_manager_is_restarted_test() {
  let #(_sup, name, manager_pid, _manager) = start_supervised()
  let new_pid = kill_and_await_restart(name, manager_pid)
  assert new_pid != manager_pid
  assert process.is_alive(new_pid)
}

pub fn restarted_manager_serves_new_tasks_test() {
  let #(_sup, name, manager_pid, manager) = start_supervised()
  let _ = kill_and_await_restart(name, manager_pid)
  let snapshot = task.spawn(manager, cfg(), fn(_) { tool.text("reborn") })
  let completed = wait_for(manager, snapshot.id, task.Completed)
  assert completed.result == Some(tool.text("reborn"))
}

pub fn restarted_manager_forgets_old_tasks_test() {
  // Task state lives in the manager's memory and is not persisted: a
  // restart wipes it, so old task IDs become unknown.
  let #(_sup, name, manager_pid, manager) = start_supervised()
  let snapshot = task.spawn(manager, cfg(), fn(_) { tool.text("ephemeral") })
  let _ = wait_for(manager, snapshot.id, task.Completed)
  let _ = kill_and_await_restart(name, manager_pid)
  assert task.get(manager, snapshot.id) == Error(Nil)
}

pub fn restarted_manager_is_still_special_process_test() {
  let #(_sup, name, manager_pid, _manager) = start_supervised()
  let new_pid = kill_and_await_restart(name, manager_pid)
  assert sys_get_status(new_pid)
}

pub fn supervisor_reports_one_worker_after_restart_test() {
  let #(sup_pid, name, manager_pid, _manager) = start_supervised()
  let _ = kill_and_await_restart(name, manager_pid)
  assert count_supervisor_workers(sup_pid) == 1
}

// --- Worker processes ------------------------------------------------------

pub fn worker_runs_in_its_own_process_test() {
  let #(_sup, _name, manager_pid, manager) = start_supervised()
  let #(_snapshot, ctl) = run_gated(manager, cfg())
  assert worker_pid(ctl) != manager_pid
  assert worker_pid(ctl) != process.self()
  process.send(ctl.gate, "done")
}

pub fn worker_pids_are_distinct_test() {
  let #(_sup, _name, _pid, manager) = start_supervised()
  let workers = list.map(range(1, 5), fn(_) { run_gated(manager, cfg()) })
  let pids = list.map(workers, fn(pair) { worker_pid(pair.1) })
  assert list.length(list.unique(pids)) == 5
  list.each(workers, fn(pair) { process.send({ pair.1 }.gate, "done") })
}

pub fn crashing_workers_never_kill_manager_test() {
  let #(_sup, name, manager_pid, manager) = start_supervised()
  list.each(range(1, 10), fn(_) {
    let snapshot = task.spawn(manager, cfg(), fn(_) { panic as "boom" })
    let _ = wait_for(manager, snapshot.id, task.Failed)
    Nil
  })
  // Same pid, still registered, still serving.
  let assert Ok(pid_now) = process.named(name)
  assert pid_now == manager_pid
  assert process.is_alive(manager_pid)
}

pub fn crashed_worker_is_not_restarted_test() {
  // Workers are Temporary children: a crashed task's side effects must
  // fire exactly once, never again via a supervisor restart.
  let #(_sup, _name, _pid, manager) = start_supervised()
  let ran = process.new_subject()
  let snapshot =
    task.spawn(manager, cfg(), fn(_) {
      process.send(ran, Nil)
      panic as "boom"
    })
  let _ = wait_for(manager, snapshot.id, task.Failed)
  let assert Ok(Nil) = process.receive(ran, 1000)
  process.sleep(100)
  assert process.receive(ran, 50) == Error(Nil)
}

pub fn killed_worker_marks_task_failed_test() {
  // Killing the worker out-of-band (not via cancel) is a crash: the task
  // fails and the manager itself is unaffected.
  let #(_sup, _name, manager_pid, manager) = start_supervised()
  let #(snapshot, ctl) = run_gated(manager, cfg())
  process.kill(worker_pid(ctl))
  let failed = wait_for(manager, snapshot.id, task.Failed)
  assert failed.status == task.Failed
  let assert Some(error) = failed.error
  assert error.code == -32_603
  assert process.is_alive(manager_pid)
}

pub fn cancellation_kills_the_worker_process_test() {
  let #(_sup, _name, _pid, manager) = start_supervised()
  let #(snapshot, ctl) = run_gated(manager, cfg())
  assert process.is_alive(worker_pid(ctl))
  let assert Ok(_) = task.cancel(manager, snapshot.id)
  let assert True =
    wait_until(fn() { !process.is_alive(worker_pid(ctl)) }, 100, 10)
}

pub fn completed_worker_exits_normally_test() {
  let #(_sup, _name, manager_pid, manager) = start_supervised()
  let #(snapshot, ctl) = run_gated(manager, cfg())
  process.send(ctl.gate, "bye")
  let _ = wait_for(manager, snapshot.id, task.Completed)
  let assert True =
    wait_until(fn() { !process.is_alive(worker_pid(ctl)) }, 100, 10)
  assert process.is_alive(manager_pid)
  assert sys_get_status(manager_pid)
}

// --- Mailbox hygiene -------------------------------------------------------

pub fn manager_queue_empty_when_idle_test() {
  let #(_sup, _name, manager_pid, _manager) = start_supervised()
  let assert True =
    wait_until(fn() { message_queue_len(manager_pid) == 0 }, 100, 10)
}

pub fn queue_drains_after_many_completions_test() {
  // Monitors are demonitored as workers finish; nothing may pile up in the
  // manager's mailbox after a burst of tasks.
  let #(_sup, _name, manager_pid, manager) = start_supervised()
  let snapshots =
    list.map(range(1, 30), fn(i) {
      task.spawn(manager, cfg(), fn(_) { tool.text(int.to_string(i)) })
    })
  list.each(snapshots, fn(snapshot) {
    let _ = wait_for(manager, snapshot.id, task.Completed)
    Nil
  })
  let assert True =
    wait_until(fn() { message_queue_len(manager_pid) == 0 }, 100, 10)
}

pub fn queue_drains_after_cancels_test() {
  let #(_sup, _name, manager_pid, manager) = start_supervised()
  let tasks = list.map(range(1, 10), fn(_) { run_gated(manager, cfg()) })
  list.each(tasks, fn(pair) {
    let assert Ok(_) = task.cancel(manager, { pair.0 }.id)
    Nil
  })
  let assert True =
    wait_until(fn() { message_queue_len(manager_pid) == 0 }, 100, 10)
}

// --- Independent managers --------------------------------------------------

pub fn two_named_managers_do_not_share_tasks_test() {
  let #(_sup_a, _name_a, _pid_a, manager_a) = start_supervised()
  let #(_sup_b, _name_b, _pid_b, manager_b) = start_supervised()
  let snapshot = task.spawn(manager_a, cfg(), fn(_) { tool.text("mine") })
  let _ = wait_for(manager_a, snapshot.id, task.Completed)
  assert task.get(manager_b, snapshot.id) == Error(Nil)
}

pub fn unnamed_manager_coexists_with_named_test() {
  let assert Ok(unnamed) = task.start()
  let #(_sup, _name, _pid, named) = start_supervised()
  let a = task.spawn(unnamed, cfg(), fn(_) { tool.text("unnamed") })
  let b = task.spawn(named, cfg(), fn(_) { tool.text("named") })
  let done_a = wait_for(unnamed, a.id, task.Completed)
  let done_b = wait_for(named, b.id, task.Completed)
  assert done_a.result == Some(tool.text("unnamed"))
  assert done_b.result == Some(tool.text("named"))
  assert task.get(named, a.id) == Error(Nil)
  assert task.get(unnamed, b.id) == Error(Nil)
}

pub fn cancel_on_wrong_manager_is_unknown_test() {
  let #(_sup_a, _name_a, _pid_a, manager_a) = start_supervised()
  let #(_sup_b, _name_b, _pid_b, manager_b) = start_supervised()
  let #(snapshot, ctl) = run_gated(manager_a, cfg())
  assert task.cancel(manager_b, snapshot.id) == Error(Nil)
  // The task on A is untouched.
  let assert Ok(current) = task.get(manager_a, snapshot.id)
  assert current.status == task.Working
  process.send(ctl.gate, "done")
}

pub fn provide_input_on_wrong_manager_is_unknown_test() {
  let #(_sup_a, _name_a, _pid_a, manager_a) = start_supervised()
  let #(_sup_b, _name_b, _pid_b, manager_b) = start_supervised()
  let #(snapshot, ctl) = run_gated(manager_a, cfg())
  assert task.provide_input(manager_b, snapshot.id, [
      #("k", dynamic.string("v")),
    ])
    == Error(Nil)
  process.send(ctl.gate, "done")
}

pub fn both_managers_complete_tasks_test() {
  let #(_sup_a, _name_a, _pid_a, manager_a) = start_supervised()
  let #(_sup_b, _name_b, _pid_b, manager_b) = start_supervised()
  let a = task.spawn(manager_a, cfg(), fn(_) { tool.text("from a") })
  let b = task.spawn(manager_b, cfg(), fn(_) { tool.text("from b") })
  let done_a = wait_for(manager_a, a.id, task.Completed)
  let done_b = wait_for(manager_b, b.id, task.Completed)
  assert done_a.result == Some(tool.text("from a"))
  assert done_b.result == Some(tool.text("from b"))
}

// --- Churn -----------------------------------------------------------------

pub fn manager_survives_task_churn_test() {
  let #(_sup, name, manager_pid, manager) = start_supervised()
  list.each(range(1, 5), fn(i) {
    let ok = task.spawn(manager, cfg(), fn(_) { tool.text(int.to_string(i)) })
    let crash = task.spawn(manager, cfg(), fn(_) { panic as "churn" })
    let completed = wait_for(manager, ok.id, task.Completed)
    assert completed.result == Some(tool.text(int.to_string(i)))
    let failed = wait_for(manager, crash.id, task.Failed)
    assert failed.status == task.Failed
  })
  let assert Ok(pid_now) = process.named(name)
  assert pid_now == manager_pid
}

pub fn named_lookup_stable_while_tasks_run_test() {
  let #(_sup, name, manager_pid, manager) = start_supervised()
  list.each(range(1, 5), fn(_) {
    let snapshot = task.spawn(manager, cfg(), fn(_) { tool.text("steady") })
    let _ = wait_for(manager, snapshot.id, task.Completed)
    let assert Ok(pid_now) = process.named(name)
    assert pid_now == manager_pid
  })
}
