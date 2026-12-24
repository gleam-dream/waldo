//// One actor per connection. It owns the socket, the zlib streams, the
//// framebuffer, the pointer and button state, the last clipboard text and
//// the subscriber list, and it is the only process that touches them. A
//// supervised connection logs in again through a process of its own, which
//// hands the socket over, so that the actor answers calls meanwhile.

import gleam/bit_array
import gleam/bool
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
import waldo/key

/// Deadlines are the callers' own, in monotonic milliseconds.
pub type Message {
  FromSocket(native.SocketEvent)
  ProcessDown(process.Down)
  TakeCapture(deadline: Int, reply: Subject(Result(Capture, Error)))
  Perform(steps: List(Step), reply: Subject(Result(Nil, Error)))
  WriteClipboard(text: String, reply: Subject(Result(Nil, Error)))
  ReadClipboard(reply: Subject(Result(Option(String), Error)))
  Describe(reply: Subject(Result(Info, Error)))
  Resize(
    width: Int,
    height: Int,
    deadline: Int,
    reply: Subject(Result(Nil, Error)),
  )
  Subscribe(subscriber: Subject(Event), reply: Subject(Result(Nil, Error)))
  Unsubscribe(subscriber: Subject(Event))
  Close(reply: Subject(Result(Nil, Error)))
  /// Answer `True` once no update with pixels has arrived for `quiet` ms,
  /// or `False` at the deadline.
  AwaitStill(quiet: Int, deadline: Int, reply: Subject(Result(Bool, Error)))
  /// The time of something awaited has come: see `look`.
  Look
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

/// An outstanding full request. At most one is, so that what the server says
/// about a full request is about this one, except after a guess. The first one
/// has no captures. From `guess_at` on, it no longer waits for a marker: halfway
/// to the first deadline, counted from when a caller first waited for it.
type Request {
  Request(captures: List(Capturing), guess_at: Option(Int), stage: Stage)
}

/// One caller waiting for a capture until `deadline`.
type Capturing {
  Capturing(reply: Subject(Result(Capture, Error)), deadline: Int)
}

/// An update does not name the request it answers. A server that can resize
/// announces its size for every full request, though, in an update of its own:
/// this marker shows that the pixels after it are newer than the request.
type Stage {
  /// Not known to be read: pixels may be older than the request.
  Unread
  /// The update being read is the marker. neatvnc puts an older frame in it.
  Marked
  Read
}

type Resizing {
  NotResizing
  /// Waits for the full request that is outstanding.
  Deferred(
    width: Int,
    height: Int,
    reply: Subject(Result(Nil, Error)),
    deadline: Int,
  )
  /// No full request goes out before the answer or the deadline: x11vnc
  /// announces one size for both.
  Requested(reply: Subject(Result(Nil, Error)), deadline: Int)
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
    /// The server's screen layout, once it has announced ExtendedDesktopSize.
    screens: Option(List(wire.Screen)),
    /// Whether the server sends a marker for each full request, as its answer to
    /// the last one suggests. Otherwise the first pixels after a request count
    /// as the answer.
    marks: Bool,
    request: Option(Request),
    /// Whether any update request has gone out since the last update ended.
    /// The server may hold an incremental one until something changes.
    asked: Bool,
    /// When the last rectangle with pixels was applied, whether or not its
    /// update has ended.
    last_paint: Int,
    watchers: List(Watcher),
    /// The one pending `Look`.
    timer: Option(process.Timer),
    /// Captures that arrived after the request in flight was sent, served by
    /// the next one so that they see the screen after their own input.
    queued: List(Capturing),
    resizing: Resizing,
  )
}

/// A step of the session. A failed one keeps the state it had reached, so that
/// nothing is answered twice and nothing received is lost.
type Progress =
  Result(State, #(State, Error))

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
      framebuffer: framebuffer.new(session.width, session.height)
        |> framebuffer.expect_all,
      name: session.name,
      zrle: native.inflate_open(),
      zlib: native.inflate_open(),
      buttons: 0,
      x: 0,
      y: 0,
      screens: None,
      marks: False,
      request: Some(Request(captures: [], guess_at: None, stage: Unread)),
      asked: True,
      last_paint: now,
      watchers: [],
      timer: None,
      queued: [],
      resizing: NotResizing,
    )
  let started =
    native.send(state.socket, update_request(state, incremental: False))
    |> result.try(fn(_) { native.activate(state.socket) })
  case started {
    Ok(Nil) -> Ok(state)
    Error(reason) -> {
      native.close(state.socket)
      native.inflate_close(state.zrle)
      native.inflate_close(state.zlib)
      Error(error.Disconnected(reason))
    }
  }
}

fn handle(actor: Actor, message: Message) -> actor.Next(Actor, Message) {
  let actor = case actor {
    Live(state) -> Live(drop_expired(state, native.monotonic_ms()))
    Waiting(..) -> actor
  }
  let shared = shared(actor)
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
              keep(state)
            }
            Error(error) -> actor.continue(wait(shared, attempt + 1, error))
          }
        _, _ -> subscribed(actor, drop_subscriber(shared.subscribers, monitor))
      }
    ProcessDown(process.PortDown(..)), _ -> actor.continue(actor)

    FromSocket(event), Live(state) -> from_socket(state, event)
    TakeCapture(deadline, reply), Live(state) -> {
      let queued = [Capturing(reply:, deadline:), ..state.queued]
      settle(look(State(..state, queued:)))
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
      keep(state)
    }
    Resize(width, height, deadline, reply), Live(state) ->
      resize(state, width, height, deadline, reply)
    AwaitStill(quiet, deadline, reply), Live(state) -> {
      let quiet = int.max(quiet, 0)
      let started = native.monotonic_ms()
      let watcher = Watcher(reply:, quiet:, started:, deadline:)
      settle(look(State(..state, watchers: [watcher, ..state.watchers])))
    }
    Look, Live(state) -> settle(look(state))
    Reconnect, Live(state) -> keep(state)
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
    FromSocket(_), Waiting(..) | Look, Waiting(..) -> actor.continue(actor)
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

fn keep(state: State) -> actor.Next(Actor, Message) {
  actor.continue(Live(state))
}

/// Goes on, or ends the session.
fn settle(progress: Progress) -> actor.Next(Actor, Message) {
  case progress {
    Ok(state) -> keep(state)
    Error(#(state, error)) -> fail(state, error)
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
      advance(State(..state, buffer: bit_array.append(state.buffer, data)))
      |> result.try(look)
      |> result.try(fn(state) {
        native.activate(state.socket)
        |> result.map_error(disconnected(state, _))
        |> result.replace(state)
      })
      |> settle
    }
    native.SocketClosed ->
      fail(state, error.Disconnected("the server closed the connection"))
    native.SocketFailed(reason) -> fail(state, error.Disconnected(reason))
    native.Unrecognised -> keep(state)
  }
}

fn resize(
  state: State,
  width: Int,
  height: Int,
  deadline: Int,
  reply: Subject(Result(Nil, Error)),
) -> actor.Next(Actor, Message) {
  case state.resizing {
    Deferred(..) | Requested(..) -> {
      process.send(reply, Error(error.ResizeRefused("a resize is in progress")))
      keep(state)
    }
    NotResizing -> {
      let resizing = Deferred(width:, height:, reply:, deadline:)
      let state = State(..state, resizing:)
      settle(look(state))
    }
  }
}

// --- Writing ---------------------------------------------------------------

fn transmit(state: State, bytes: BitArray) -> Progress {
  native.send(state.socket, bytes)
  |> result.map_error(disconnected(state, _))
  |> result.replace(state)
}

fn disconnected(state: State, reason: String) -> #(State, Error) {
  #(state, error.Disconnected(reason))
}

fn write(
  state: State,
  bytes: BitArray,
  reply: Subject(Result(Nil, Error)),
) -> actor.Next(Actor, Message) {
  let sent = transmit(state, bytes)
  process.send(reply, case sent {
    Ok(_) -> Ok(Nil)
    Error(#(_, error)) -> Error(error)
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

// --- Looking ---------------------------------------------------------------

/// Answers what is due and asks for what is awaited, after every event that can
/// change either and once everything that has arrived is applied. Nothing else
/// sends an update request or a resize, and both go out only between updates:
/// the rest of an update that has begun is older.
fn look(state: State) -> Progress {
  let now = native.monotonic_ms()
  let state = state |> answer_captures(now) |> answer_watchers(now)
  case state.phase, state.buffer {
    // The first bytes of an update (message type 0) may be all there is of it.
    InUpdate(_), _ | Idle, <<0, _:bits>> -> Ok(state)
    Idle, _ ->
      ask_to_resize(state)
      |> result.try(ask_for_captures(_, now))
      |> result.try(ask_for_changes(_, now))
  }
  |> result.map(fn(state) { state |> time_guess(now) |> look_again(now) })
}

/// Sets when to guess, once a caller waits for the request or behind it. The
/// time that a caller waited for its turn does not count: it says nothing about
/// the marker.
fn time_guess(state: State, now: Int) -> State {
  case state.request {
    Some(Request(guess_at: None, ..) as request) -> {
      let guess_at =
        list.filter(deadlines(state), fn(at) { at > now })
        |> list.reduce(int.min)
        |> result.map(fn(first) { { now + first } / 2 })
        |> option.from_result
      State(..state, request: Some(Request(..request, guess_at:)))
    }
    _ -> state
  }
}

/// Forgets the callers that have gone: when a message is taken up, since the
/// timer's `Look` may still be behind it, and before captures are answered,
/// since reading an update takes time. A resize already sent stays, because its
/// answer is still to come.
fn drop_expired(state: State, now: Int) -> State {
  let in_time = list.filter(_, fn(one: Capturing) { one.deadline > now })
  let request =
    option.map(state.request, fn(request) {
      Request(..request, captures: in_time(request.captures))
    })
  let resizing = case state.resizing {
    Deferred(deadline:, ..) if deadline <= now -> NotResizing
    resizing -> resizing
  }
  State(..state, request:, queued: in_time(state.queued), resizing:)
}

/// Ends the outstanding request once the whole screen has been painted since
/// the server read it, or once nobody waits for that any more. An unread one
/// stays, or its marker would pass for the next one's, unless the marker does
/// not come although the whole screen did: then this server sends none.
fn answer_captures(state: State, now: Int) -> State {
  let state = drop_expired(state, now)
  case state.phase, state.request {
    InUpdate(_), _ | Idle, None -> state
    Idle, Some(Request(captures:, guess_at:, stage:)) -> {
      let painted = framebuffer.is_painted(state.framebuffer)
      let over = case stage, guess_at {
        Read, _ -> painted || captures == []
        _, Some(at) -> painted && at <= now
        _, None -> False
      }
      use <- bool.guard(!over, state)
      serve(state, captures)
      State(..state, request: None, marks: state.marks && stage == Read)
    }
  }
}

fn serve(state: State, captures: List(Capturing)) -> Nil {
  use <- bool.guard(captures == [], Nil)
  let capture =
    Capture(
      width: framebuffer.width(state.framebuffer),
      height: framebuffer.height(state.framebuffer),
      pixels: framebuffer.pixels(state.framebuffer),
    )
  list.each(captures, fn(one) { process.send(one.reply, Ok(capture)) })
}

fn ask_to_resize(state: State) -> Progress {
  case state.resizing, state.request, state.screens {
    Deferred(reply:, ..), None, None -> {
      process.send(reply, Error(error.NotSupported("desktop resizing")))
      Ok(State(..state, resizing: NotResizing))
    }
    Deferred(width:, height:, reply:, deadline:), None, Some(screens) -> {
      let screens = case screens {
        [first, ..] -> [wire.Screen(..first, x: 0, y: 0, w: width, h: height)]
        [] -> [wire.Screen(id: 0, x: 0, y: 0, w: width, h: height, flags: 0)]
      }
      State(..state, resizing: Requested(reply:, deadline:))
      |> transmit(wire.set_desktop_size(width, height, screens))
    }
    _, _, _ -> Ok(state)
  }
}

fn ask_for_captures(state: State, now: Int) -> Progress {
  let resizing = case state.resizing {
    Requested(deadline:, ..) -> deadline > now
    Deferred(..) | NotResizing -> False
  }
  case state.queued, state.request, resizing {
    [_, ..] as captures, None, False -> {
      let request = Some(Request(captures:, guess_at: None, stage: Unread))
      let framebuffer = framebuffer.expect_all(state.framebuffer)
      State(..state, request:, framebuffer:, queued: [], asked: True)
      |> transmit(update_request(state, incremental: False))
    }
    _, _, _ -> Ok(state)
  }
}

/// Keeps one request outstanding while anyone waits. TigerVNC sends the pixels
/// of a full request only for the next request, a server may paint the screen in
/// parts, and x11vnc answers a resize only inside an update.
fn ask_for_changes(state: State, now: Int) -> Progress {
  let awaited =
    state.watchers != [] || list.any(deadlines(state), fn(at) { at > now })
  case awaited && !state.asked {
    True ->
      State(..state, asked: True)
      |> transmit(update_request(state, incremental: True))
    False -> Ok(state)
  }
}

/// The captures not answered yet.
fn captures(state: State) -> List(Capturing) {
  case state.request {
    Some(request) -> list.append(request.captures, state.queued)
    None -> state.queued
  }
}

/// When the captures and the resize not answered yet run out of time.
fn deadlines(state: State) -> List(Int) {
  let captures = list.map(captures(state), fn(one) { one.deadline })
  case state.resizing {
    Requested(deadline:, ..) | Deferred(deadline:, ..) -> [deadline, ..captures]
    NotResizing -> captures
  }
}

/// Sets the one timer for the next time that something is due.
fn look_again(state: State, now: Int) -> State {
  option.map(state.timer, process.cancel_timer)
  let timer =
    list.map(state.watchers, fn(watcher) {
      case still_since(state, watcher) {
        Some(since) -> int.min(since + watcher.quiet, watcher.deadline)
        None -> watcher.deadline
      }
    })
    |> list.append(case state.request {
      Some(Request(guess_at: Some(at), ..)) -> [at]
      _ -> []
    })
    |> list.append(deadlines(state))
    |> list.filter(fn(at) { at > now })
    |> list.reduce(int.min)
    |> result.map(fn(at) {
      process.send_after(state.shared.self, at - now, Look)
    })
    |> option.from_result
  State(..state, timer:)
}

/// Answers the waits whose screen has been still for their quiet period or
/// whose limit has passed.
fn answer_watchers(state: State, now: Int) -> State {
  let watchers =
    list.filter(state.watchers, fn(watcher) {
      let since = still_since(state, watcher)
      case still_verdict(since, watcher.quiet, watcher.deadline, now) {
        Some(still) -> {
          process.send(watcher.reply, Ok(still))
          False
        }
        None -> True
      }
    })
  State(..state, watchers:)
}

/// Since when the screen has been still, or `None` while something is still to
/// come: the rest of what has begun to arrive, or the answer to a full request.
fn still_since(state: State, watcher: Watcher) -> Option(Int) {
  case state.phase, state.buffer, state.request {
    Idle, <<>>, None -> Some(int.max(watcher.started, state.last_paint))
    _, _, _ -> None
  }
}

// --- Reading ---------------------------------------------------------------

/// Consumes every complete message in the buffer.
fn advance(state: State) -> Progress {
  case state.phase {
    Idle ->
      case wire.server_message(state.buffer) {
        NeedMore -> Ok(state)
        Invalid(reason) -> Error(#(state, error.ProtocolViolation(reason)))
        Parsed(message, rest) -> {
          let state = State(..state, buffer: rest)
          case message {
            wire.UpdateStarted(count) ->
              advance(State(..state, phase: InUpdate(count)))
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
    InUpdate(0) -> advance(finish_update(state))
    InUpdate(remaining) ->
      case wire.rectangle_header(state.buffer) {
        NeedMore -> Ok(state)
        Invalid(reason) -> Error(#(state, error.ProtocolViolation(reason)))
        Parsed(header, body) ->
          case rectangle(state, header, body) {
            Error(error) -> Error(#(state, error))
            Ok(None) -> Ok(state)
            Ok(Some(#(state, rest, done))) -> {
              let state = case header.encoding >= 0 {
                True -> painted(state)
                False -> state
              }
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
          Ok(framebuffer) -> Ok(#(State(..state, framebuffer:), rest, False))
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
      State(
        ..state,
        framebuffer: framebuffer.resize(state.framebuffer, width, height),
      )
    }
  }
}

/// `reason` 1 answers this client's SetDesktopSize with `status`.
fn extended_desktop_size(
  state: State,
  reason: Int,
  status: Int,
  width: Int,
  height: Int,
  screens: List(wire.Screen),
) -> State {
  let state = State(..state, screens: Some(screens))
  case reason, state.resizing {
    1, Requested(reply:, ..) -> {
      let state = State(..state, resizing: NotResizing)
      case status {
        0 -> {
          process.send(reply, Ok(Nil))
          resized(state, width, height)
        }
        _ -> {
          process.send(reply, Error(error.ResizeRefused(resize_status(status))))
          state
        }
      }
    }
    _, _ -> {
      let request = case state.request {
        // The marker. Pixels counted without one count no more.
        Some(request) if request.stage == Unread || !state.marks ->
          Some(Request(..request, stage: Marked))
        request -> request
      }
      // After a guess, the marker can come when no request is outstanding.
      resized(State(..state, marks: True, request:), width, height)
    }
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

/// Pixels have been applied. They answer the request if there is no marker to
/// tell.
fn painted(state: State) -> State {
  let request = case state.request, state.marks {
    Some(Request(stage: Unread, ..) as request), False ->
      Some(Request(..request, stage: Read))
    request, _ -> request
  }
  State(..state, request:, last_paint: native.monotonic_ms())
}

/// Captures are answered here and not only by `look`, before a later update
/// that has already arrived paints over the screen.
fn finish_update(state: State) -> State {
  let now = native.monotonic_ms()
  let state = State(..state, phase: Idle, asked: False)
  case state.request {
    Some(Request(stage: Marked, ..) as request) -> {
      let request = Some(Request(..request, stage: Read))
      let framebuffer = framebuffer.expect_all(state.framebuffer)
      State(..state, request:, framebuffer:)
    }
    _ -> state
  }
  |> answer_captures(now)
}

/// Whether a wait is over at `now`: `Some(True)` when the screen has been
/// still for `quiet` ms since `since`, if it is, and that happened by the
/// deadline,
/// `Some(False)` once the deadline passed first, `None` while neither.
/// Comparing the two due times, not only each with `now`, keeps a late
/// check from turning an expired wait into a still one.
pub fn still_verdict(
  since: Option(Int),
  quiet: Int,
  deadline: Int,
  now: Int,
) -> Option(Bool) {
  let still = case since {
    Some(since) -> since + quiet <= int.min(deadline, now)
    None -> False
  }
  case still, now >= deadline {
    True, _ -> Some(True)
    False, True -> Some(False)
    False, False -> None
  }
}

// --- Ending ----------------------------------------------------------------

fn fail(state: State, reason: Error) -> actor.Next(Actor, Message) {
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
  list.each(captures(state), fn(one) { process.send(one.reply, Error(reason)) })
  list.each(state.watchers, fn(watcher) {
    process.send(watcher.reply, Error(reason))
  })
  case state.resizing {
    Requested(reply:, ..) | Deferred(reply:, ..) ->
      process.send(reply, Error(reason))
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
    error.InvalidChord(key.EmptyChord) -> "invalid key chord: a key is missing"
    error.InvalidChord(key.UnknownKey(name)) ->
      "invalid key chord: unknown key " <> string.inspect(name)
    error.CannotType(character) ->
      "no key for the control character " <> string.inspect(character)
  }
}
