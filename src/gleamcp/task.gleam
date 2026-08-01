//// Long-running tool calls as MCP tasks (the
//// `io.modelcontextprotocol/tasks` extension).
////
//// Instead of blocking on a slow tool call, the client receives a task ID
//// and polls `tasks/get` for the result. Each task runs in its own
//// supervised process: a crash is reported to the client as a `failed`
//// task and never re-run, and cancelling a task kills its process. The
//// manager tracks every task and answers the polls. Add it to your
//// supervision tree with `supervised`:
////
//// ```gleam
//// let name = process.new_name("mcp_tasks")
//// static_supervisor.new(static_supervisor.OneForOne)
//// |> static_supervisor.add(task.supervised(name))
//// |> static_supervisor.start
//// let manager = task.named(name)
//// ```

import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import gleam/time/calendar
import gleam/time/timestamp
import gleamcp/jsonrpc.{type RpcError}
import gleamcp/tool.{type ToolResult}

/// The lifecycle states of a task. `Completed`, `Failed`, and `Cancelled`
/// are terminal: once reached, the task never changes again.
pub type Status {
  Working
  InputRequired
  Completed
  Failed
  Cancelled
}

/// A point-in-time view of a task, as reported to clients.
pub type Snapshot {
  Snapshot(
    id: String,
    status: Status,
    status_message: Option(String),
    created_at: String,
    last_updated_at: String,
    ttl_ms: Option(Int),
    poll_interval_ms: Int,
    /// Outstanding server-to-client input requests, present while the task
    /// is `InputRequired`. Keys match the `inputResponses` sent back via
    /// `tasks/update`.
    input_requests: List(#(String, Json)),
    result: Option(ToolResult),
    error: Option(RpcError),
  )
}

/// Per-task configuration.
pub type Config {
  Config(
    /// How long the task handle stays queryable after creation. The manager
    /// discards the task once it is both expired and terminal. `None` means
    /// unlimited.
    ttl_ms: Option(Int),
    /// Suggested client polling interval.
    poll_interval_ms: Int,
  )
}

/// Thirty-minute TTL, one-second polling.
pub fn default_config() -> Config {
  Config(ttl_ms: Some(1_800_000), poll_interval_ms: 1000)
}

/// A running task manager.
pub opaque type Manager {
  Manager(subject: Subject(Msg))
}

/// A worker's handle on its own task, passed to task-tool handlers.
/// `Detached` is used when a tool registered as a task runs synchronously
/// because the client did not declare tasks support.
pub opaque type Handle {
  Attached(id: String, manager: Subject(Msg))
  Detached
}

pub opaque type Msg {
  Create(
    work: fn(Handle) -> ToolResult,
    config: Config,
    reply: Subject(Snapshot),
  )
  Get(id: String, reply: Subject(Result(Snapshot, Nil)))
  Cancel(id: String, reply: Subject(Result(Snapshot, Nil)))
  SetStatusMessage(id: String, message: String)
  CheckCancelled(id: String, reply: Subject(Bool))
  RequestInput(
    id: String,
    key: String,
    request: Json,
    reply: Subject(Result(Dynamic, Nil)),
  )
  ProvideInput(
    id: String,
    responses: List(#(String, Dynamic)),
    reply: Subject(Result(Nil, Nil)),
  )
  Finished(id: String, result: ToolResult)
  WorkerDown(down: process.Down)
  Expire(id: String)
}

type WorkerSupervisor =
  factory_supervisor.Supervisor(fn() -> Nil, Pid)

type Entry {
  Entry(snapshot: Snapshot, worker: Option(#(Pid, process.Monitor)))
}

type State {
  State(
    self: Subject(Msg),
    supervisor: WorkerSupervisor,
    tasks: Dict(String, Entry),
    workers: Dict(Pid, String),
    // Task ID -> input-request key -> the blocked worker's reply subject.
    pending: Dict(String, Dict(String, Subject(Result(Dynamic, Nil)))),
  )
}

/// Start an unsupervised task manager. Prefer `supervised` in real
/// applications so the manager restarts with the rest of your tree.
pub fn start() -> Result(Manager, actor.StartError) {
  actor.start(builder())
  |> result.map(fn(started) { Manager(started.data) })
}

/// A child specification for running the manager (and its private worker
/// supervisor) under your supervisor. Fetch the running manager afterwards
/// with `named`.
pub fn supervised(
  name: process.Name(Msg),
) -> supervision.ChildSpecification(Manager) {
  supervision.worker(fn() { actor.start(builder() |> actor.named(name)) })
  |> supervision.map_data(Manager)
}

/// The manager registered under `name` by `supervised`.
pub fn named(name: process.Name(Msg)) -> Manager {
  Manager(process.named_subject(name))
}

fn builder() -> actor.Builder(State, Msg, Subject(Msg)) {
  actor.new_with_initialiser(5000, fn(self) {
    // Linked: manager and worker supervisor live and die together.
    let supervisor_result =
      factory_supervisor.worker_child(fn(work: fn() -> Nil) {
        let pid = process.spawn(work)
        Ok(actor.Started(pid, pid))
      })
      |> factory_supervisor.restart_strategy(supervision.Temporary)
      |> factory_supervisor.start
    case supervisor_result {
      Error(error) -> Error(string.inspect(error))
      Ok(started) -> {
        let state =
          State(
            self:,
            supervisor: started.data,
            tasks: dict.new(),
            workers: dict.new(),
            pending: dict.new(),
          )
        let selector =
          process.new_selector()
          |> process.select(self)
          |> process.select_monitors(WorkerDown)
        actor.initialised(state)
        |> actor.selecting(selector)
        |> actor.returning(self)
        |> Ok
      }
    }
  })
  |> actor.on_message(handle_msg)
}

/// Create a task whose work runs in its own supervised process. The task
/// is durably created before this function returns.
pub fn spawn(
  manager: Manager,
  config: Config,
  work: fn(Handle) -> ToolResult,
) -> Snapshot {
  actor.call(manager.subject, 5000, Create(work, config, _))
}

/// Look up a task by ID.
pub fn get(manager: Manager, id: String) -> Result(Snapshot, Nil) {
  actor.call(manager.subject, 5000, Get(id, _))
}

/// Request cancellation of a task. The worker process is killed; the task
/// is marked `Cancelled` unless it had already reached a terminal state.
pub fn cancel(manager: Manager, id: String) -> Result(Snapshot, Nil) {
  actor.call(manager.subject, 5000, Cancel(id, _))
}

@internal
pub fn detached() -> Handle {
  Detached
}

/// Update the task's human-readable status message, visible to polling
/// clients.
pub fn set_status_message(handle: Handle, message: String) -> Nil {
  case handle {
    Attached(id, manager) ->
      process.send(manager, SetStatusMessage(id, message))
    Detached -> Nil
  }
}

/// Whether cancellation has been requested for this task. Workers are
/// killed on cancellation, so only handlers that trap exits need this.
pub fn is_cancelled(handle: Handle) -> Bool {
  case handle {
    Attached(id, manager) -> actor.call(manager, 5000, CheckCancelled(id, _))
    Detached -> False
  }
}

/// Block the calling task worker until the client answers the given input
/// request via `tasks/update`. The task moves to `InputRequired` and the
/// request appears in `tasks/get` under `key`. Most handlers want the
/// typed `gleamcp/elicit` wrapper instead. Errors immediately for detached
/// handles and unknown or finished tasks.
pub fn request_input(
  handle: Handle,
  key key: String,
  request request: Json,
) -> Result(Dynamic, Nil) {
  case handle {
    Detached -> Error(Nil)
    Attached(id, manager) -> {
      let reply = process.new_subject()
      process.send(manager, RequestInput(id, key, request, reply))
      process.receive_forever(reply)
    }
  }
}

@internal
pub fn provide_input(
  manager: Manager,
  id: String,
  responses: List(#(String, Dynamic)),
) -> Result(Nil, Nil) {
  actor.call(manager.subject, 5000, ProvideInput(id, responses, _))
}

fn handle_msg(state: State, msg: Msg) -> actor.Next(State, Msg) {
  case msg {
    Create(work, config, reply) -> handle_create(state, work, config, reply)
    Get(id, reply) -> {
      process.send(reply, lookup(state, id))
      actor.continue(state)
    }
    Cancel(id, reply) -> handle_cancel(state, id, reply)
    SetStatusMessage(id, message) ->
      update_snapshot(state, id, fn(snapshot) {
        Snapshot(..snapshot, status_message: Some(message))
      })
    CheckCancelled(id, reply) -> {
      let cancelled =
        lookup(state, id)
        |> result.map(fn(snapshot) { snapshot.status == Cancelled })
        |> result.unwrap(True)
      process.send(reply, cancelled)
      actor.continue(state)
    }
    RequestInput(id, key, request, reply) ->
      handle_request_input(state, id, key, request, reply)
    ProvideInput(id, responses, reply) ->
      handle_provide_input(state, id, responses, reply)
    Finished(id, result) -> handle_finished(state, id, result)
    WorkerDown(down) -> handle_down(state, down)
    Expire(id) -> handle_expire(state, id)
  }
}

fn handle_create(
  state: State,
  work: fn(Handle) -> ToolResult,
  config: Config,
  reply: Subject(Snapshot),
) -> actor.Next(State, Msg) {
  let id = generate_id()
  let now = now_rfc3339()
  let handle = Attached(id, state.self)
  let manager = state.self
  let snapshot =
    Snapshot(
      id:,
      status: Working,
      status_message: None,
      created_at: now,
      last_updated_at: now,
      ttl_ms: config.ttl_ms,
      poll_interval_ms: config.poll_interval_ms,
      input_requests: [],
      result: None,
      error: None,
    )
  let started =
    factory_supervisor.start_child(state.supervisor, fn() {
      let result = work(handle)
      process.send(manager, Finished(id, result))
    })
  let #(snapshot, entry, workers) = case started {
    Ok(worker) -> {
      let monitor = process.monitor(worker.pid)
      #(
        snapshot,
        Entry(snapshot, Some(#(worker.pid, monitor))),
        dict.insert(state.workers, worker.pid, id),
      )
    }
    Error(_) -> {
      let snapshot =
        Snapshot(
          ..snapshot,
          status: Failed,
          error: Some(jsonrpc.internal_error("Could not start task worker")),
        )
      #(snapshot, Entry(snapshot, None), state.workers)
    }
  }
  let _ =
    option.map(config.ttl_ms, fn(ttl) {
      process.send_after(state.self, ttl, Expire(id))
    })
  process.send(reply, snapshot)
  actor.continue(
    State(..state, tasks: dict.insert(state.tasks, id, entry), workers:),
  )
}

/// Early-return helper for actor handlers: run `then` with the task's
/// entry, or continue unchanged when the ID is unknown.
fn with_entry(
  state: State,
  id: String,
  then: fn(Entry) -> actor.Next(State, Msg),
) -> actor.Next(State, Msg) {
  case dict.get(state.tasks, id) {
    Ok(entry) -> then(entry)
    Error(Nil) -> actor.continue(state)
  }
}

/// Early-return helper for request-reply handlers: run `then` with the
/// task's entry, or reply `Error(Nil)` and continue unchanged when the ID
/// is unknown.
fn with_entry_replying(
  state: State,
  id: String,
  reply: Subject(Result(a, Nil)),
  then: fn(Entry) -> actor.Next(State, Msg),
) -> actor.Next(State, Msg) {
  case dict.get(state.tasks, id) {
    Ok(entry) -> then(entry)
    Error(Nil) -> {
      process.send(reply, Error(Nil))
      actor.continue(state)
    }
  }
}

/// Demonitor a task's worker and forget its pid.
fn release_worker(
  state: State,
  worker: Option(#(Pid, process.Monitor)),
) -> State {
  case worker {
    Some(#(pid, monitor)) -> {
      process.demonitor_process(monitor)
      State(..state, workers: dict.delete(state.workers, pid))
    }
    None -> state
  }
}

fn handle_cancel(
  state: State,
  id: String,
  reply: Subject(Result(Snapshot, Nil)),
) -> actor.Next(State, Msg) {
  use Entry(snapshot, worker) <- with_entry_replying(state, id, reply)
  // Terminal states never transition; cancel is acknowledged unchanged.
  use <- bool.lazy_guard(is_terminal(snapshot.status), fn() {
    process.send(reply, Ok(snapshot))
    actor.continue(state)
  })
  let state = release_worker(state, worker)
  let _ = option.map(worker, fn(w) { process.kill(w.0) })
  let snapshot =
    Snapshot(
      ..snapshot,
      status: Cancelled,
      status_message: Some("Cancelled by client"),
      last_updated_at: now_rfc3339(),
    )
  process.send(reply, Ok(snapshot))
  actor.continue(
    State(
      ..state,
      tasks: dict.insert(state.tasks, id, Entry(snapshot, None)),
      pending: dict.delete(state.pending, id),
    ),
  )
}

fn handle_request_input(
  state: State,
  id: String,
  key: String,
  request: Json,
  reply: Subject(Result(Dynamic, Nil)),
) -> actor.Next(State, Msg) {
  use Entry(snapshot, worker) <- with_entry_replying(state, id, reply)
  use <- bool.lazy_guard(is_terminal(snapshot.status), fn() {
    process.send(reply, Error(Nil))
    actor.continue(state)
  })
  let snapshot =
    Snapshot(
      ..snapshot,
      status: InputRequired,
      input_requests: list.append(snapshot.input_requests, [#(key, request)]),
      last_updated_at: now_rfc3339(),
    )
  let waiting = dict.get(state.pending, id) |> result.unwrap(dict.new())
  actor.continue(
    State(
      ..state,
      tasks: dict.insert(state.tasks, id, Entry(snapshot, worker)),
      pending: dict.insert(state.pending, id, dict.insert(waiting, key, reply)),
    ),
  )
}

fn handle_provide_input(
  state: State,
  id: String,
  responses: List(#(String, Dynamic)),
  reply: Subject(Result(Nil, Nil)),
) -> actor.Next(State, Msg) {
  use Entry(snapshot, worker) <- with_entry_replying(state, id, reply)
  let waiting = dict.get(state.pending, id) |> result.unwrap(dict.new())
  // Unknown or already-satisfied keys are ignored per the extension.
  let answered =
    list.filter_map(responses, fn(response) {
      let #(key, value) = response
      use worker_reply <- result.map(dict.get(waiting, key))
      process.send(worker_reply, Ok(value))
      key
    })
  let waiting = list.fold(answered, waiting, dict.delete)
  let remaining =
    list.filter(snapshot.input_requests, fn(pair) {
      !list.contains(answered, pair.0)
    })
  let snapshot = case remaining, snapshot.status {
    [], InputRequired ->
      Snapshot(
        ..snapshot,
        status: Working,
        input_requests: [],
        last_updated_at: now_rfc3339(),
      )
    _, _ -> Snapshot(..snapshot, input_requests: remaining)
  }
  process.send(reply, Ok(Nil))
  actor.continue(
    State(
      ..state,
      tasks: dict.insert(state.tasks, id, Entry(snapshot, worker)),
      pending: dict.insert(state.pending, id, waiting),
    ),
  )
}

fn handle_finished(
  state: State,
  id: String,
  result: ToolResult,
) -> actor.Next(State, Msg) {
  use Entry(snapshot, worker) <- with_entry(state, id)
  let state = release_worker(state, worker)
  let store = fn(snapshot) {
    actor.continue(
      State(..state, tasks: dict.insert(state.tasks, id, Entry(snapshot, None))),
    )
  }
  use <- bool.lazy_guard(is_terminal(snapshot.status), fn() { store(snapshot) })
  store(
    Snapshot(
      ..snapshot,
      status: Completed,
      result: Some(result),
      last_updated_at: now_rfc3339(),
    ),
  )
}

fn handle_down(state: State, down: process.Down) -> actor.Next(State, Msg) {
  case down {
    process.ProcessDown(pid: pid, reason: reason, ..) ->
      worker_down(state, pid, reason)
    _ -> actor.continue(state)
  }
}

fn worker_down(
  state: State,
  pid: Pid,
  reason: process.ExitReason,
) -> actor.Next(State, Msg) {
  case dict.get(state.workers, pid) {
    Error(Nil) -> actor.continue(state)
    Ok(id) -> {
      let state = State(..state, workers: dict.delete(state.workers, pid))
      use snapshot <- update_snapshot(state, id)
      use <- bool.guard(is_terminal(snapshot.status), snapshot)
      Snapshot(
        ..snapshot,
        status: Failed,
        status_message: Some("Task process exited"),
        error: Some(jsonrpc.internal_error(
          "Task process exited: " <> string.inspect(reason),
        )),
      )
    }
  }
}

fn handle_expire(state: State, id: String) -> actor.Next(State, Msg) {
  use Entry(snapshot, _) <- with_entry(state, id)
  // Still running past its TTL: keep it, check again in one TTL.
  use <- bool.lazy_guard(!is_terminal(snapshot.status), fn() {
    let _ =
      option.map(snapshot.ttl_ms, fn(ttl) {
        process.send_after(state.self, ttl, Expire(id))
      })
    actor.continue(state)
  })
  actor.continue(
    State(
      ..state,
      tasks: dict.delete(state.tasks, id),
      pending: dict.delete(state.pending, id),
    ),
  )
}

fn lookup(state: State, id: String) -> Result(Snapshot, Nil) {
  dict.get(state.tasks, id)
  |> result.map(fn(entry) { entry.snapshot })
}

fn update_snapshot(
  state: State,
  id: String,
  update: fn(Snapshot) -> Snapshot,
) -> actor.Next(State, Msg) {
  use Entry(snapshot, worker) <- with_entry(state, id)
  let snapshot = Snapshot(..update(snapshot), last_updated_at: now_rfc3339())
  actor.continue(
    State(..state, tasks: dict.insert(state.tasks, id, Entry(snapshot, worker))),
  )
}

fn is_terminal(status: Status) -> Bool {
  case status {
    Completed | Failed | Cancelled -> True
    Working | InputRequired -> False
  }
}

fn generate_id() -> String {
  let hex =
    crypto.strong_random_bytes(16)
    |> bit_array.base16_encode
    |> string.lowercase
  "task_" <> hex
}

fn now_rfc3339() -> String {
  timestamp.system_time()
  |> timestamp.to_rfc3339(calendar.utc_offset)
}
