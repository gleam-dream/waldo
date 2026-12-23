//// One actor per connection. It owns the socket, the zlib streams, the
//// framebuffer, the pointer and button state, the last clipboard text and
//// the subscriber list, and it is the only process that touches them. A
//// supervised connection logs in again through a process of its own, which
//// hands the socket over, so that the actor answers calls meanwhile.

import gleam/bit_array
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import waldo/config.{type Config}
import waldo/error.{type Error}
import waldo/event.{type Event}
import waldo/internal/handshake
import waldo/internal/native.{type Inflater, type Socket}
import waldo/internal/protocol/decode
import waldo/internal/protocol/framebuffer.{type Framebuffer}
import waldo/internal/protocol/wire.{type Parse, Invalid, NeedMore, Parsed}

pub type Message {
  FromSocket(native.SocketEvent)
  ProcessDown(process.Down)
  TakeCapture(within: Int, reply: Subject(Result(Capture, Error)))
  Perform(steps: List(Step), reply: Subject(Result(Nil, Error)))
  WriteClipboard(text: String, reply: Subject(Result(Nil, Error)))
  ReadClipboard(reply: Subject(Result(Option(String), Error)))
  Describe(reply: Subject(Result(Info, Error)))
  Resize(
    width: Int,
    height: Int,
    within: Int,
    reply: Subject(Result(Nil, Error)),
  )
  Subscribe(subscriber: Subject(Event), reply: Subject(Result(Nil, Error)))
  Unsubscribe(subscriber: Subject(Event))
  Close(reply: Subject(Result(Nil, Error)))
  /// Answer `True` once no update with pixels has arrived for `quiet` ms,
  /// or `False` after `within` ms.
  AwaitStill(quiet: Int, within: Int, reply: Subject(Result(Bool, Error)))
  /// Time has passed; `decide` looks at what is due. It carries nothing, so a
  /// late one is harmless.
  Tick
  /// Try to connect again after a supervised connection dropped.
  Reconnect
  /// How the login that process `from` ran ended. The socket of a session is
  /// this connection's by then.
  LoggedIn(from: Pid, result: Result(handshake.Session, Error))
}

/// The framebuffer as R G B X bytes.
pub type Capture {
  Capture(width: Int, height: Int, pixels: BitArray)
}

pub type Info {
  Info(width: Int, height: Int, name: String)
}

/// One input event. Buttons are RFB button-mask bits.
pub type Step {
  MoveTo(x: Int, y: Int)
  ButtonDown(mask: Int)
  ButtonUp(mask: Int)
  KeyDown(keysym: Int)
  KeyUp(keysym: Int)
}

/// Who decides the actor's lifetime. An owned connection closes when its
/// owner exits and ends on disconnect; a supervised one outlives
/// disconnects and reconnects with capped exponential backoff, so that an
/// outage never exhausts its supervisor's restart intensity.
pub type Mode {
  /// A failed first login is also sent to `failures` with its type.
  Owned(owner: Pid, failures: Subject(Error))
  Supervised(name: process.Name(Message))
}

/// One caller waiting for a still screen. Times are monotonic milliseconds.
type Watcher {
  Watcher(
    reply: Subject(Result(Bool, Error)),
    quiet: Int,
    started: Int,
    deadline: Int,
  )
}

type Phase {
  Idle
  InUpdate(remaining: Int)
}

/// A full request, at most one at a time.
type Full {
  Full(captures: List(Waiter(Capture)), stage: Stage)
}

type Stage {
  /// Sent. What arrives now may answer an older request and pays for nothing.
  Unread
  /// The server has read it. These parts have not been painted since.
  Painting(owed: List(Area))
}

type Area {
  Area(x: Int, y: Int, w: Int, h: Int)
}

/// A caller, who has stopped waiting at `deadline`.
type Waiter(a) {
  Waiter(reply: Subject(Result(a, Error)), deadline: Int)
}

type Layout {
  /// Nothing asked yet.
  Unasked
  Unknown
  /// The server cannot resize, and does not mark its answers.
  Fixed
  /// The server can resize, and announces its size in answer to each full
  /// request. `marked`: whether it did so for the last one.
  Screens(screens: List(wire.Screen), marked: Bool)
}

type Resizing {
  NotResizing
  Wanted(width: Int, height: Int, caller: Waiter(Nil))
  /// Sent at `sent`. The server owes the answer also when the caller has left.
  Requested(width: Int, height: Int, sent: Int, caller: Waiter(Nil))
}

/// What outlives a drop of a supervised connection.
type Shared {
  Shared(
    self: Subject(Message),
    mode: Mode,
    config: Config,
    clipboard: Option(String),
    subscribers: List(#(Subject(Event), process.Monitor)),
  )
}

type State {
  State(
    shared: Shared,
    socket: Socket,
    buffer: BitArray,
    phase: Phase,
    framebuffer: Framebuffer,
    name: String,
    zrle: Inflater,
    zlib: Inflater,
    buttons: Int,
    x: Int,
    y: Int,
    layout: Layout,
    /// When the message being handled came in, or the last send ended.
    now: Int,
    full: Option(Full),
    /// Whether no update has ended since the last request was sent.
    outstanding: Bool,
    /// Since when no pixels have come, or the last full request ended.
    quiet_since: Int,
    /// When the full request last came closer to its end: it was sent or read,
    /// an older update ended before it was read, or an owed area was painted.
    progress: Int,
    /// Captures not asked for yet, so that they see their own input.
    waiting: List(Waiter(Capture)),
    watchers: List(Watcher),
    /// The one pending `Tick`.
    timer: Option(process.Timer),
    resizing: Resizing,
  )
}

/// Why a session ended, with the state it had by then: who still waits, and
/// what a supervised connection keeps.
type Ended {
  Ended(state: State, reason: Error)
}

type Actor {
  Live(State)
  /// A supervised connection between a drop and the end of the next login,
  /// which `login` runs once it has begun.
  Waiting(shared: Shared, attempt: Int, last: Error, login: Option(Login))
}

/// The process that logs a supervised connection in again. It tells the
/// `result`, hands the socket over and ends; the login is over when it has
/// ended. A socket not handed over closes with it.
type Login {
  Login(
    pid: Pid,
    monitor: process.Monitor,
    result: Result(handshake.Session, Error),
  )
}

/// Starts the actor; it connects and logs in before `start` returns.
pub fn start(
  config: Config,
  mode: Mode,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  let builder =
    actor.new_with_initialiser(config.connect_timeout + 1000, fn(self) {
      initialise(self, config, mode)
    })
    |> actor.on_message(handle)
  case mode {
    Supervised(name) -> actor.named(builder, name)
    Owned(..) -> builder
  }
  |> actor.start
}

fn initialise(
  self: Subject(Message),
  config: Config,
  mode: Mode,
) -> Result(actor.Initialised(Actor, Message, Subject(Message)), String) {
  let selector =
    process.new_selector()
    |> process.select(self)
    |> process.select_monitors(ProcessDown)
    |> process.select_other(fn(message) { FromSocket(native.classify(message)) })
  let ready = fn(state) {
    actor.initialised(state)
    |> actor.selecting(selector)
    |> actor.returning(self)
    |> Ok
  }
  let shared = Shared(self:, mode:, config:, clipboard: None, subscribers: [])
  case handshake.run(config) |> result.try(open(shared, _)), mode {
    Ok(state), Owned(owner:, ..) -> {
      process.monitor(owner)
      ready(Live(state))
    }
    Ok(state), Supervised(_) -> ready(Live(state))
    Error(error), Owned(failures:, ..) -> {
      process.send(failures, error)
      Error(describe_error(error))
    }
    Error(error), Supervised(_) -> ready(wait(shared, 0, error))
  }
}

/// Takes over a session just logged in and asks for the first full update.
fn open(shared: Shared, session: handshake.Session) -> Result(State, Error) {
  let now = native.monotonic_ms()
  let state =
    State(
      shared:,
      socket: session.socket,
      buffer: <<>>,
      phase: Idle,
      framebuffer: framebuffer.new(session.width, session.height),
      name: session.name,
      zrle: native.inflate_open(),
      zlib: native.inflate_open(),
      buttons: 0,
      x: 0,
      y: 0,
      layout: Unasked,
      now:,
      full: None,
      outstanding: False,
      quiet_since: now,
      progress: now,
      waiting: [],
      watchers: [],
      timer: None,
      resizing: NotResizing,
    )
  let started =
    decide(state)
    |> result.try(fn(state) {
      native.activate(state.socket)
      |> result.replace(state)
      |> result.map_error(fn(reason) {
        Ended(state, error.Disconnected(reason))
      })
    })
  case started {
    Ok(state) -> Ok(state)
    Error(ended) -> {
      native.close(state.socket)
      native.inflate_close(state.zrle)
      native.inflate_close(state.zlib)
      Error(ended.reason)
    }
  }
}

fn handle(actor: Actor, message: Message) -> actor.Next(Actor, Message) {
  let shared = shared(actor)
  let actor = case actor {
    Live(state) -> Live(State(..state, now: native.monotonic_ms()))
    Waiting(..) -> actor
  }
  case message, actor {
    // The same whether or not the connection is logged in.
    ReadClipboard(reply), _ -> {
      process.send(reply, Ok(shared.clipboard))
      actor.continue(actor)
    }
    Subscribe(subscriber, reply), _ -> {
      process.send(reply, Ok(Nil))
      subscribed(actor, add_subscriber(shared.subscribers, subscriber))
    }
    Unsubscribe(subscriber), _ ->
      subscribed(actor, remove_subscriber(shared.subscribers, subscriber))
    ProcessDown(process.ProcessDown(monitor:, pid:, reason:)), _ ->
      case shared.mode, actor {
        Owned(owner:, ..), Live(state) if owner == pid -> {
          shutdown(state, error.Disconnected("the owning process exited"))
          actor.stop()
        }
        _, Waiting(attempt:, login: Some(login), ..)
          if login.monitor == monitor
        ->
          case result.try(outcome(login, reason), open(shared, _)) {
            Ok(state) -> {
              notify(state, event.Reconnected)
              settle(Ok(state))
            }
            Error(error) -> actor.continue(wait(shared, attempt + 1, error))
          }
        _, _ -> subscribed(actor, drop_subscriber(shared.subscribers, monitor))
      }
    ProcessDown(process.PortDown(..)), _ -> actor.continue(actor)

    FromSocket(event), Live(state) -> from_socket(state, event)
    TakeCapture(within, reply), Live(state) -> {
      let waiter = Waiter(reply:, deadline: state.now + within)
      settle(Ok(State(..state, waiting: [waiter, ..state.waiting])))
    }
    Perform(steps, reply), Live(state) -> {
      let #(state, bytes) = encode_steps(state, steps)
      write(state, bytes, reply)
    }
    WriteClipboard(text, reply), Live(state) ->
      write(copied(state, text), wire.client_cut_text(text), reply)
    Describe(reply), Live(state) -> {
      process.send(
        reply,
        Ok(Info(
          width: framebuffer.width(state.framebuffer),
          height: framebuffer.height(state.framebuffer),
          name: state.name,
        )),
      )
      settle(Ok(state))
    }
    Resize(width, height, within, reply), Live(state) ->
      case state.resizing {
        NotResizing -> {
          let caller = Waiter(reply:, deadline: state.now + within)
          let resizing = Wanted(width:, height:, caller:)
          settle(Ok(State(..state, resizing:)))
        }
        Wanted(..) | Requested(..) -> {
          let reason = case state.resizing {
            Requested(caller:, ..) if caller.deadline <= state.now ->
              "the server has not answered an earlier resize yet"
            _ -> "a resize is in progress"
          }
          process.send(reply, Error(error.ResizeRefused(reason)))
          settle(Ok(state))
        }
      }
    AwaitStill(quiet, within, reply), Live(state) ->
      await_still(state, quiet, within, reply)
    Tick, Live(state) -> settle(Ok(state))
    Reconnect, Live(state) -> settle(Ok(state))
    Close(reply), Live(state) -> {
      shutdown(state, error.Disconnected("closed by the client"))
      process.send(reply, Ok(Nil))
      actor.stop()
    }

    Reconnect, Waiting(..) ->
      actor.continue(Waiting(..actor, login: Some(log_in(shared))))
    LoggedIn(from:, result:), Waiting(login: Some(login), ..)
      if login.pid == from
    -> {
      let login = Some(Login(..login, result:))
      actor.continue(Waiting(..actor, login:))
    }
    // Only the login under way counts.
    LoggedIn(..), _ -> actor.continue(actor)
    Close(reply), Waiting(login:, ..) -> {
      // A socket already handed over closes with this process.
      option.map(login, fn(login) { process.kill(login.pid) })
      process.send(reply, Ok(Nil))
      actor.stop()
    }
    FromSocket(_), Waiting(..) | Tick, Waiting(..) -> actor.continue(actor)
    TakeCapture(reply:, ..), Waiting(last:, ..) ->
      unavailable(actor, last, reply)
    Perform(reply:, ..), Waiting(last:, ..) -> unavailable(actor, last, reply)
    WriteClipboard(reply:, ..), Waiting(last:, ..) ->
      unavailable(actor, last, reply)
    Describe(reply), Waiting(last:, ..) -> unavailable(actor, last, reply)
    Resize(reply:, ..), Waiting(last:, ..) -> unavailable(actor, last, reply)
    AwaitStill(reply:, ..), Waiting(last:, ..) ->
      unavailable(actor, last, reply)
  }
}

fn shared(actor: Actor) -> Shared {
  case actor {
    Live(state) -> state.shared
    Waiting(shared:, ..) -> shared
  }
}

fn subscribed(
  actor: Actor,
  subscribers: List(#(Subject(Event), process.Monitor)),
) -> actor.Next(Actor, Message) {
  let shared = Shared(..shared(actor), subscribers:)
  actor.continue(case actor {
    Live(state) -> Live(State(..state, shared:))
    Waiting(..) -> Waiting(..actor, shared:)
  })
}

fn unavailable(
  actor: Actor,
  last: Error,
  reply: Subject(Result(a, Error)),
) -> actor.Next(Actor, Message) {
  let reason = "reconnecting after: " <> describe_error(last)
  process.send(reply, Error(error.Disconnected(reason)))
  actor.continue(actor)
}

fn copied(state: State, text: String) -> State {
  State(..state, shared: Shared(..state.shared, clipboard: Some(text)))
}

/// Every event of a live session ends here, so that `decide` cannot be
/// forgotten.
fn settle(result: Result(State, Ended)) -> actor.Next(Actor, Message) {
  case result.try(result, decide) {
    Ok(state) -> actor.continue(Live(state))
    Error(ended) -> end(ended)
  }
}

// --- Reconnecting ----------------------------------------------------------

const backoff_base = 250

const backoff_cap = 30_000

/// Schedules the next attempt: 250 ms doubling to 30 s, with up to 25%
/// random jitter so that many connections do not retry in step.
fn wait(shared: Shared, attempt: Int, last: Error) -> Actor {
  let delay =
    int.min(
      backoff_cap,
      int.bitwise_shift_left(backoff_base, int.min(attempt, 10)),
    )
  let jitter = int.random(delay / 4 + 1)
  process.send_after(shared.self, delay + jitter, Reconnect)
  Waiting(shared:, attempt:, last:, login: None)
}

/// Logs in from a process of its own. It is monitored, not linked: should it
/// die, the login failed and the connection goes on.
fn log_in(shared: Shared) -> Login {
  let connection = process.self()
  let pid =
    process.spawn_unlinked(fn() {
      let result = handshake.run(shared.config)
      // Told first, so that the connection never owns a socket it does not
      // know. It may have ended meanwhile, and its name with it.
      let _ = native.try_send(shared.self, LoggedIn(process.self(), result))
      // A socket that cannot be handed over is closed, and the connection
      // finds that out when it sends.
      case result {
        Ok(session) ->
          native.give(session.socket, connection)
          |> result.map_error(fn(_) { native.close(session.socket) })
        Error(_) -> Ok(Nil)
      }
    })
  Login(pid:, monitor: process.monitor(pid), result: login_process_exited)
}

const login_process_exited =
  Error(error.Disconnected("the login process exited"))

/// How the login ended, once its process has. Only a normal end shows that a
/// session's socket was handed over.
fn outcome(
  login: Login,
  reason: process.ExitReason,
) -> Result(handshake.Session, Error) {
  case login.result, reason {
    Ok(session), process.Killed | Ok(session), process.Abnormal(_) -> {
      native.close(session.socket)
      login_process_exited
    }
    result, _ -> result
  }
}

// --- Subscribers -----------------------------------------------------------

/// A subject already subscribed is subscribed anew, since another process may
/// hold its name by now.
fn add_subscriber(
  subscribers: List(#(Subject(Event), process.Monitor)),
  subscriber: Subject(Event),
) -> List(#(Subject(Event), process.Monitor)) {
  case process.subject_owner(subscriber) {
    Ok(pid) -> [
      #(subscriber, process.monitor(pid)),
      ..remove_subscriber(subscribers, subscriber)
    ]
    Error(Nil) -> subscribers
  }
}

fn remove_subscriber(
  subscribers: List(#(Subject(Event), process.Monitor)),
  subscriber: Subject(Event),
) -> List(#(Subject(Event), process.Monitor)) {
  let #(gone, kept) =
    list.partition(subscribers, fn(entry) { entry.0 == subscriber })
  list.each(gone, fn(entry) { process.demonitor_process(entry.1) })
  kept
}

/// Forgets the subscriber whose monitor fired. Its subject cannot tell: a
/// named one has no owner once its process has exited.
fn drop_subscriber(
  subscribers: List(#(Subject(Event), process.Monitor)),
  monitor: process.Monitor,
) -> List(#(Subject(Event), process.Monitor)) {
  list.filter(subscribers, fn(entry) { entry.1 != monitor })
}

// --- Connected -------------------------------------------------------------

fn from_socket(
  state: State,
  event: native.SocketEvent,
) -> actor.Next(Actor, Message) {
  case event {
    native.SocketData(data) -> {
      // Copies the buffer for each chunk: large uncompressed pictures cost
      // processor time that grows with the square of their size.
      let buffer = bit_array.append(state.buffer, data)
      let state = State(..state, buffer:)
      settle({
        use state <- result.try(advance(state))
        native.activate(state.socket)
        |> result.replace(state)
        |> result.map_error(fn(reason) {
          Ended(state, error.Disconnected(reason))
        })
      })
    }
    native.SocketClosed ->
      end(Ended(state, error.Disconnected("the server closed the connection")))
    native.SocketFailed(reason) -> end(Ended(state, error.Disconnected(reason)))
    native.Unrecognised -> settle(Ok(state))
  }
}

/// How long a full request may make no progress before it is given up.
/// x11vnc has been seen to pause for 2.6 seconds.
const patience = 5000

/// What to do at `state.now`, from what is known. Every event ends here; it
/// alone sends requests, ends what is overdue and sets the timer.
fn decide(state: State) -> Result(State, Ended) {
  let state = expire(state)
  let asked = case state.phase {
    Idle -> ask(state)
    // What is left of this update was sent before any request sent now.
    _ -> Ok(state)
  }
  use state <- result.map(asked)
  schedule(answer_watchers(state))
}

/// Drops the callers whose deadline has passed, and then what the server has
/// owed for too long.
fn expire(state: State) -> State {
  let now = state.now
  let live = list.filter(_, fn(waiter: Waiter(Capture)) {
    waiter.deadline > now
  })
  let full =
    option.map(state.full, fn(full) {
      Full(..full, captures: live(full.captures))
    })
  let resizing = case state.resizing {
    Wanted(caller:, ..) if caller.deadline <= now -> NotResizing
    Requested(caller:, ..) if caller.deadline + patience <= now -> NotResizing
    resizing -> resizing
  }
  let state = State(..state, full:, resizing:, waiting: live(state.waiting))
  case state.full, state.phase {
    Some(full), Idle if state.progress + patience <= now -> {
      let layout = case full.stage, state.layout {
        Unread, Screens(screens, _) -> Screens(screens, marked: False)
        _, layout -> layout
      }
      let waiting = list.append(full.captures, state.waiting)
      State(..state, layout:, full: None, quiet_since: now, waiting:)
    }
    _, _ -> state
  }
}

/// Sends what is needed next. A full request waits for the answer to a
/// resize, because servers merge the two, but not for long.
fn ask(state: State) -> Result(State, Ended) {
  let needs_full = state.waiting != [] || state.layout == Unasked
  case state.full, state.resizing, state.layout {
    Some(_), _, _ -> ask_for_changes(state)
    None, Requested(sent:, ..), _
      if needs_full && sent + patience <= state.now
    -> ask_for_all(state)
    None, Requested(..), _ -> ask_for_changes(state)
    None, Wanted(caller:, ..), Fixed -> {
      let reason = error.NotSupported("desktop resizing")
      process.send(caller.reply, Error(reason))
      ask(State(..state, resizing: NotResizing))
    }
    None, Wanted(width, height, caller), Screens(screens, _) -> {
      let screens = case screens {
        [first, ..] -> [wire.Screen(..first, x: 0, y: 0, w: width, h: height)]
        [] -> [wire.Screen(id: 0, x: 0, y: 0, w: width, h: height, flags: 0)]
      }
      let resizing = Requested(width, height, state.now, caller)
      State(..state, resizing:, outstanding: False)
      |> transmit(wire.set_desktop_size(width, height, screens))
      |> result.try(ask_for_changes)
    }
    None, Wanted(..), _ -> ask_for_all(state)
    None, NotResizing, _ if needs_full -> ask_for_all(state)
    None, NotResizing, _ if state.watchers != [] -> ask_for_changes(state)
    None, NotResizing, _ -> Ok(state)
  }
}

fn ask_for_all(state: State) -> Result(State, Ended) {
  let #(stage, layout) = case state.layout {
    // Nothing older can be on its way.
    Unasked -> #(Painting([whole(state.framebuffer)]), Unknown)
    known -> #(Unread, known)
  }
  State(
    ..state,
    layout:,
    full: Some(Full(captures: state.waiting, stage:)),
    waiting: [],
    outstanding: True,
  )
  |> transmit(update_request(state, incremental: False))
  |> result.map(fn(state) { State(..state, progress: state.now) })
}

fn ask_for_changes(state: State) -> Result(State, Ended) {
  case state.outstanding {
    True -> Ok(state)
    False ->
      State(..state, outstanding: True)
      |> transmit(update_request(state, incremental: True))
  }
}

/// The server has read the full request: what it sends from here on was drawn
/// after that.
fn read(state: State) -> State {
  case state.full {
    Some(full) -> {
      let stage = Painting([whole(state.framebuffer)])
      State(..state, full: Some(Full(..full, stage:)), progress: state.now)
    }
    None -> state
  }
}

/// The server announced its size, as it must once it has read a full request.
fn mark(state: State, screens: List(wire.Screen)) -> State {
  let marked = State(..state, layout: Screens(screens, marked: True))
  case state.full, state.layout {
    Some(Full(stage: Unread, ..)), _ -> read(marked)
    // The request was taken for read without a marker. Here it is.
    _, Screens(marked: False, ..) -> read(marked)
    _, _ -> marked
  }
}

fn whole(framebuffer: Framebuffer) -> Area {
  Area(0, 0, framebuffer.width(framebuffer), framebuffer.height(framebuffer))
}

/// The time until which nothing happens unless the server sends something.
fn schedule(state: State) -> State {
  option.map(state.timer, process.cancel_timer)
  let captures = case state.full {
    Some(full) -> list.append(full.captures, state.waiting)
    None -> state.waiting
  }
  let dues =
    list.flatten([
      list.map(captures, fn(waiter) { waiter.deadline }),
      list.map(state.watchers, still_due(state, _)),
      case state.resizing {
        Wanted(caller:, ..) -> [caller.deadline]
        Requested(sent:, caller:, ..) if state.waiting != [] -> [
          sent + patience,
          caller.deadline + patience,
        ]
        Requested(caller:, ..) -> [caller.deadline + patience]
        NotResizing -> []
      },
      case state.full, state.phase {
        Some(_), Idle -> [state.progress + patience]
        _, _ -> []
      },
    ])
  let timer =
    // What is due by now has been done, or waits for something else. If it fell
    // due during a slow send, the next message finds it.
    list.filter(dues, fn(due) { due > state.now })
    |> list.reduce(int.min)
    |> option.from_result
    |> option.map(fn(due) {
      process.send_after(state.shared.self, due - state.now, Tick)
    })
  State(..state, timer:)
}

/// Since when the server has held a request and sent no pixels, if it does.
fn still_since(state: State, watcher: Watcher) -> Option(Int) {
  case state.full, state.outstanding, state.phase {
    None, True, Idle -> Some(int.max(watcher.started, state.quiet_since))
    _, _, _ -> None
  }
}

fn still_due(state: State, watcher: Watcher) -> Int {
  case still_since(state, watcher) {
    Some(since) -> int.min(since + watcher.quiet, watcher.deadline)
    None -> watcher.deadline
  }
}

/// Answers the waits whose screen has been still for their quiet period or
/// whose limit has passed.
fn answer_watchers(state: State) -> State {
  let now = state.now
  let watchers =
    list.filter(state.watchers, fn(watcher) {
      let verdict = case still_since(state, watcher) {
        Some(since) ->
          still_verdict(since, watcher.quiet, watcher.deadline, now)
        None if now >= watcher.deadline -> Some(False)
        None -> None
      }
      case verdict {
        Some(still) -> {
          process.send(watcher.reply, Ok(still))
          False
        }
        None -> True
      }
    })
  State(..state, watchers:)
}

fn await_still(
  state: State,
  quiet: Int,
  within: Int,
  reply: Subject(Result(Bool, Error)),
) -> actor.Next(Actor, Message) {
  let now = state.now
  let watcher =
    Watcher(
      reply:,
      quiet: int.max(quiet, 0),
      started: now,
      deadline: now + int.max(within, 0),
    )
  settle(Ok(State(..state, watchers: [watcher, ..state.watchers])))
}

// --- Writing ---------------------------------------------------------------

/// Sends `bytes` once the server has taken what was sent before, so that the
/// send itself never blocks.
fn transmit(state: State, bytes: BitArray) -> Result(State, Ended) {
  let socket = state.socket
  case native.unsent(socket) {
    0 -> Ok(Nil)
    unsent -> {
      let read = native.pause(socket)
      let read = #([read], bit_array.byte_size(read))
      let now = native.monotonic_ms()
      wait_for_server(state, unsent, read, taken: now, moved: now)
    }
  }
  |> result.try(fn(_) { native.send(socket, bytes) })
  // The wait can take a while.
  |> result.map(fn(_) { State(..state, now: native.monotonic_ms()) })
  |> result.map_error(fn(reason) { Ended(state, error.Disconnected(reason)) })
}

/// The most the connection reads ahead while it waits, in bytes. Whole raw
/// screens of 5120 by 2880 pixels fit. Joining the parts at the end of the
/// wait takes as much again for a moment.
const most_read_ahead = 64_000_000

/// Waits until the server has taken all that was sent before. Bytes that
/// come from it show that it is alive as well as bytes that it takes, and it
/// may have to write before it can read. So what comes is read, and handled
/// after the wait. A server is gone once no byte has `moved` for the connect
/// timeout. Once the connection is to end, only bytes `taken` count: what was
/// sent still goes out, and nothing else keeps the connection.
fn wait_for_server(
  state: State,
  unsent: Int,
  read: #(List(BitArray), Int),
  taken taken: Int,
  moved moved: Int,
) -> Result(Nil, String) {
  let socket = state.socket
  let #(chunks, size) = read
  let came = case size < most_read_ahead {
    True -> native.read(socket, 10)
    False -> {
      process.sleep(10)
      Error(native.TimedOut)
    }
  }
  use data <- result.try(case came {
    Ok(data) -> Ok(data)
    Error(native.TimedOut) -> Ok(<<>>)
    Error(native.Closed) -> Error("closed")
    Error(native.Failed(reason)) -> Error(reason)
  })
  let read = case data {
    <<>> -> read
    _ -> #([data, ..chunks], size + bit_array.byte_size(data))
  }
  let now = native.monotonic_ms()
  let left = native.unsent(socket)
  let taken = case left == unsent {
    True -> taken
    False -> now
  }
  let moved = case data {
    <<>> -> int.max(moved, taken)
    _ -> now
  }
  let since = case is_ending(state.shared) {
    True -> taken
    False -> moved
  }
  case left {
    0 -> native.resume(socket, bit_array.concat(list.reverse(read.0)))
    _ if now - since >= state.shared.config.connect_timeout -> {
      // Closing must not wait for it either. A TLS close sends an alert first.
      native.limit_sends(socket, 1)
      Error("the server stopped reading")
    }
    _ -> wait_for_server(state, left, read, taken:, moved:)
  }
}

/// Whether the connection has been told to close or its owner has exited. The
/// messages that say so stay in the mailbox, in their place.
fn is_ending(shared: Shared) -> Bool {
  let owner_exited = case shared.mode {
    Owned(owner:, ..) -> !process.is_alive(owner)
    Supervised(_) -> False
  }
  owner_exited
  || native.has_message(shared.self, fn(message) {
    case message {
      Close(_) -> True
      _ -> False
    }
  })
}

fn write(
  state: State,
  bytes: BitArray,
  reply: Subject(Result(Nil, Error)),
) -> actor.Next(Actor, Message) {
  let sent = transmit(state, bytes)
  process.send(reply, case sent {
    Ok(_) -> Ok(Nil)
    Error(ended) -> Error(ended.reason)
  })
  settle(sent)
}

fn encode_steps(state: State, steps: List(Step)) -> #(State, BitArray) {
  let #(state, chunks) =
    list.fold(steps, #(state, []), fn(acc, step) {
      let #(state, chunks) = acc
      case step {
        MoveTo(x, y) -> {
          let x = int.clamp(x, 0, framebuffer.width(state.framebuffer) - 1)
          let y = int.clamp(y, 0, framebuffer.height(state.framebuffer) - 1)
          #(State(..state, x:, y:), [
            wire.pointer_event(state.buttons, x, y),
            ..chunks
          ])
        }
        ButtonDown(mask) -> {
          let buttons = int.bitwise_or(state.buttons, mask)
          #(State(..state, buttons:), [
            wire.pointer_event(buttons, state.x, state.y),
            ..chunks
          ])
        }
        ButtonUp(mask) -> {
          let buttons = int.bitwise_and(state.buttons, int.bitwise_not(mask))
          #(State(..state, buttons:), [
            wire.pointer_event(buttons, state.x, state.y),
            ..chunks
          ])
        }
        KeyDown(keysym) -> #(state, [wire.key_event(True, keysym), ..chunks])
        KeyUp(keysym) -> #(state, [wire.key_event(False, keysym), ..chunks])
      }
    })
  #(state, bit_array.concat(list.reverse(chunks)))
}

/// Asks for the whole screen, or for what changed in it.
fn update_request(state: State, incremental incremental: Bool) -> BitArray {
  wire.framebuffer_update_request(
    incremental,
    framebuffer.width(state.framebuffer),
    framebuffer.height(state.framebuffer),
  )
}

// --- Reading ---------------------------------------------------------------

/// Consumes every complete message in the buffer.
fn advance(state: State) -> Result(State, Ended) {
  case state.phase {
    Idle ->
      case wire.server_message(state.buffer) {
        NeedMore -> Ok(state)
        Invalid(reason) -> Error(Ended(state, error.ProtocolViolation(reason)))
        Parsed(message, rest) -> {
          let state = State(..state, buffer: rest)
          case message {
            wire.UpdateStarted(count) -> {
              let state = State(..state, phase: InUpdate(count))
              // Without the size announcement, the next update is the best
              // sign there is that the request was read.
              case state.full, state.layout {
                _, Screens(marked: True, ..) -> advance(state)
                Some(Full(stage: Unread, ..)), _ -> advance(read(state))
                _, _ -> advance(state)
              }
            }
            wire.Bell -> {
              notify(state, event.Bell)
              advance(state)
            }
            wire.CutText(text) -> {
              notify(state, event.ClipboardChanged(text))
              advance(copied(state, text))
            }
            wire.ColourMapEntries -> advance(state)
          }
        }
      }
    InUpdate(0) -> finish_update(state) |> result.try(advance)
    InUpdate(remaining) ->
      case wire.rectangle_header(state.buffer) {
        NeedMore -> Ok(state)
        Invalid(reason) -> Error(Ended(state, error.ProtocolViolation(reason)))
        Parsed(header, body) ->
          case rectangle(state, header, body) {
            Error(error) -> Error(Ended(state, error))
            Ok(None) -> Ok(state)
            Ok(Some(#(state, rest, done))) -> {
              let phase = case done {
                True -> InUpdate(0)
                False -> InUpdate(remaining - 1)
              }
              advance(State(..state, buffer: rest, phase:))
            }
          }
      }
  }
}

/// Applies one rectangle: `None` when its body is incomplete, otherwise the
/// new state, the remaining bytes and whether the update ends here.
fn rectangle(
  state: State,
  header: wire.RectangleHeader,
  body: BitArray,
) -> Result(Option(#(State, BitArray, Bool)), Error) {
  let wire.RectangleHeader(x:, y:, w:, h:, encoding:) = header
  let put = fn(pixels) {
    State(
      ..state,
      framebuffer: framebuffer.put(state.framebuffer, x, y, w, h, pixels),
    )
    |> painted(Area(x, y, w, h))
  }
  case encoding {
    _ if encoding == wire.encoding_raw ->
      parsed(decode.raw(body, w, h), fn(pixels, rest) {
        Ok(#(put(pixels), rest, False))
      })
    _ if encoding == wire.encoding_copy_rect ->
      parsed(decode.copy_rect(body), fn(source, rest) {
        case
          framebuffer.copy(state.framebuffer, source.0, source.1, x, y, w, h)
        {
          Ok(framebuffer) -> {
            let state = State(..state, framebuffer:)
            let source = Area(source.0, source.1, w, h)
            Ok(#(copied_area(state, source, Area(x, y, w, h)), rest, False))
          }
          Error(Nil) ->
            Error(error.ProtocolViolation("CopyRect from outside the screen"))
        }
      })
    _ if encoding == wire.encoding_rre ->
      parsed(decode.rre(body, w, h), fn(pixels, rest) {
        Ok(#(put(pixels), rest, False))
      })
    _ if encoding == wire.encoding_hextile ->
      parsed(decode.hextile(body, w, h), fn(pixels, rest) {
        Ok(#(put(pixels), rest, False))
      })
    _ if encoding == wire.encoding_zlib ->
      parsed(wire.length_prefixed(body), fn(compressed, rest) {
        case native.inflate(state.zlib, compressed) {
          Error(reason) -> Error(error.ProtocolViolation("zlib: " <> reason))
          Ok(inflated) ->
            case decode.raw(inflated, w, h) {
              Parsed(pixels, _) -> Ok(#(put(pixels), rest, False))
              _ -> Error(error.ProtocolViolation("short zlib rectangle"))
            }
        }
      })
    _ if encoding == wire.encoding_zrle ->
      parsed(wire.length_prefixed(body), fn(compressed, rest) {
        case native.inflate(state.zrle, compressed) {
          Error(reason) -> Error(error.ProtocolViolation("ZRLE: " <> reason))
          Ok(inflated) ->
            case decode.zrle(inflated, w, h) {
              Ok(pixels) -> Ok(#(put(pixels), rest, False))
              Error(reason) -> Error(error.ProtocolViolation(reason))
            }
        }
      })
    _ if encoding == wire.pseudo_desktop_size ->
      Ok(Some(#(resized(state, w, h), body, False)))
    _ if encoding == wire.pseudo_extended_desktop_size ->
      parsed(wire.screens(body), fn(screens, rest) {
        Ok(#(extended_desktop_size(state, x, y, w, h, screens), rest, False))
      })
    _ if encoding == wire.pseudo_last_rect -> Ok(Some(#(state, body, True)))
    _ if encoding == wire.pseudo_desktop_name ->
      parsed(wire.length_prefixed(body), fn(name, rest) {
        let name = wire.text(name)
        notify(state, event.Renamed(name))
        Ok(#(State(..state, name:), rest, False))
      })
    _ ->
      Error(error.ProtocolViolation(
        "unrequested encoding " <> int.to_string(encoding),
      ))
  }
}

fn parsed(
  parse: Parse(a),
  next: fn(a, BitArray) -> Result(#(State, BitArray, Bool), Error),
) -> Result(Option(#(State, BitArray, Bool)), Error) {
  case parse {
    NeedMore -> Ok(None)
    Invalid(reason) -> Error(error.ProtocolViolation(reason))
    Parsed(value, rest) -> next(value, rest) |> result.map(Some)
  }
}

fn resized(state: State, width: Int, height: Int) -> State {
  case
    width == framebuffer.width(state.framebuffer)
    && height == framebuffer.height(state.framebuffer)
  {
    True -> state
    False -> {
      notify(state, event.Resized(width, height))
      let framebuffer = framebuffer.resize(state.framebuffer, width, height)
      let state = State(..state, framebuffer:)
      case state.full {
        // It asked for the old size: ask again.
        Some(Full(captures:, stage: Unread)) ->
          State(
            ..state,
            full: None,
            waiting: list.append(captures, state.waiting),
          )
        Some(Full(captures:, stage: Painting(_))) -> {
          let stage = Painting([whole(framebuffer)])
          State(..state, full: Some(Full(captures:, stage:)))
        }
        None -> state
      }
    }
  }
}

/// `reason` 1 answers this client's SetDesktopSize with `status`. For any
/// other reason, the server also announces its size after a full request.
fn extended_desktop_size(
  state: State,
  reason: Int,
  status: Int,
  width: Int,
  height: Int,
  screens: List(wire.Screen),
) -> State {
  case reason, state.resizing {
    1, Requested(caller:, ..) if status != 0 -> {
      let reason = error.ResizeRefused(resize_status(status))
      answer(caller, Error(reason), state.now)
      State(..state, resizing: NotResizing)
    }
    // A refusal leaves the other fields undefined.
    1, _ if status != 0 -> state
    1, Requested(width: w, height: h, caller:, ..)
      if w == width && h == height
    -> {
      answer(caller, Ok(Nil), state.now)
      resized(State(..state, resizing: NotResizing), width, height)
    }
    // A success repeats what was asked, so this one is for an older resize.
    1, Requested(..) -> resized(state, width, height)
    // An unread request for another size has just been put back.
    _, _ -> mark(resized(state, width, height), screens)
  }
}

fn answer(caller: Waiter(a), result: Result(a, Error), now: Int) -> Nil {
  case caller.deadline > now {
    True -> process.send(caller.reply, result)
    False -> Nil
  }
}

fn resize_status(status: Int) -> String {
  case status {
    1 -> "resizing is administratively prohibited"
    2 -> "out of resources"
    3 -> "invalid screen layout"
    _ -> "status " <> int.to_string(status)
  }
}

fn finish_update(state: State) -> Result(State, Ended) {
  let state = State(..state, phase: Idle, outstanding: False)
  case state.full {
    Some(Full(captures:, stage: Painting([]))) -> {
      let capture =
        Capture(
          width: framebuffer.width(state.framebuffer),
          height: framebuffer.height(state.framebuffer),
          pixels: framebuffer.pixels(state.framebuffer),
        )
      list.each(captures, fn(waiter) { process.send(waiter.reply, Ok(capture)) })
      Ok(State(..state, full: None, quiet_since: state.now))
    }
    Some(Full(stage: Unread, ..)) -> Ok(State(..state, progress: state.now))
    _ -> Ok(state)
  }
}

fn painted(state: State, area: Area) -> State {
  let state = State(..state, quiet_since: state.now)
  let state = case state.layout {
    // The announcement would have come before any pixels.
    Unknown -> State(..state, layout: Fixed)
    _ -> state
  }
  case state.full {
    Some(Full(captures:, stage: Painting(owed))) -> {
      let left = list.flat_map(owed, without(_, area))
      let progress = case left == owed {
        True -> state.progress
        False -> state.now
      }
      let full = Some(Full(captures:, stage: Painting(left)))
      State(..state, full:, progress:)
    }
    _ -> state
  }
}

/// A copy pays for its target only when its source is paid for. Otherwise the
/// target is owed, even if it was painted before.
fn copied_area(state: State, source: Area, target: Area) -> State {
  case state.full {
    Some(Full(captures:, stage: Painting(owed))) ->
      case list.all(owed, fn(area) { without(area, source) == [area] }) {
        True -> painted(state, target)
        False -> {
          let target = clipped(target, state.framebuffer)
          let owed =
            [target, ..list.flat_map(owed, without(_, target))]
            |> list.filter(fn(area) { area.w > 0 && area.h > 0 })
          let stage = Painting(owed)
          State(
            ..state,
            full: Some(Full(captures:, stage:)),
            quiet_since: state.now,
          )
        }
      }
    _ -> painted(state, target)
  }
}

/// The part of `area` on the screen, which may be empty.
fn clipped(area: Area, framebuffer: Framebuffer) -> Area {
  let w = int.min(area.w, framebuffer.width(framebuffer) - area.x)
  let h = int.min(area.h, framebuffer.height(framebuffer) - area.y)
  Area(..area, w: int.max(w, 0), h: int.max(h, 0))
}

/// The parts of `area` outside `painted`.
fn without(area: Area, painted: Area) -> List(Area) {
  let left = int.max(area.x, painted.x)
  let right = int.min(area.x + area.w, painted.x + painted.w)
  let top = int.max(area.y, painted.y)
  let bottom = int.min(area.y + area.h, painted.y + painted.h)
  case left < right && top < bottom {
    False -> [area]
    True ->
      [
        Area(area.x, area.y, area.w, top - area.y),
        Area(area.x, bottom, area.w, area.y + area.h - bottom),
        Area(area.x, top, left - area.x, bottom - top),
        Area(right, top, area.x + area.w - right, bottom - top),
      ]
      |> list.filter(fn(part) { part.w > 0 && part.h > 0 })
  }
}

/// Whether a wait is over at `now`: `Some(True)` when the screen has been
/// still for `quiet` ms since `since` and that happened by the deadline,
/// `Some(False)` once the deadline passed first, `None` while neither.
/// Comparing the two due times, not only each with `now`, keeps a late
/// check from turning an expired wait into a still one.
pub fn still_verdict(
  since: Int,
  quiet: Int,
  deadline: Int,
  now: Int,
) -> Option(Bool) {
  let still_at = since + quiet
  case still_at <= deadline && now >= still_at, now >= deadline {
    True, _ -> Some(True)
    False, True -> Some(False)
    False, False -> None
  }
}

// --- Ending ----------------------------------------------------------------

fn end(ended: Ended) -> actor.Next(Actor, Message) {
  let Ended(state, reason) = ended
  shutdown(state, reason)
  case state.shared.mode {
    Owned(..) -> actor.stop()
    Supervised(_) -> actor.continue(wait(state.shared, 0, reason))
  }
}

fn shutdown(state: State, reason: Error) -> Nil {
  native.close(state.socket)
  native.inflate_close(state.zrle)
  native.inflate_close(state.zlib)
  option.map(state.timer, process.cancel_timer)
  let captures = case state.full {
    Some(full) -> list.append(full.captures, state.waiting)
    None -> state.waiting
  }
  list.each(captures, fn(waiter) { process.send(waiter.reply, Error(reason)) })
  list.each(state.watchers, fn(watcher) {
    process.send(watcher.reply, Error(reason))
  })
  case state.resizing {
    Requested(caller:, ..) | Wanted(caller:, ..) ->
      answer(caller, Error(reason), state.now)
    NotResizing -> Nil
  }
  notify(state, event.Disconnected(reason))
}

fn notify(state: State, event: Event) -> Nil {
  list.each(state.shared.subscribers, fn(entry) {
    // A named subscriber may have exited before its monitor's message is
    // read; there is nobody to tell then.
    native.try_send(entry.0, event)
  })
}

pub fn describe_error(error: Error) -> String {
  case error {
    error.ConnectionFailed(reason) -> "connection failed: " <> reason
    error.Timeout -> "timed out"
    error.UnsupportedServer(reason) -> "unsupported server: " <> reason
    error.NoAcceptableSecurity(offered) ->
      "no acceptable security type among "
      <> string.join(list.map(offered, int.to_string), ", ")
    error.AuthenticationFailed(reason) -> "authentication failed: " <> reason
    error.ProtocolViolation(reason) -> "protocol violation: " <> reason
    error.Disconnected(reason) -> "disconnected: " <> reason
    error.NotSupported(feature) -> "not supported: " <> feature
    error.ResizeRefused(reason) -> "resize refused: " <> reason
    error.InvalidChord(reason) -> "invalid key chord: " <> reason
  }
}
