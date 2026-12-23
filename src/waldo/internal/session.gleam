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
  TakeCapture(reply: Subject(Result(Capture, Error)))
  Perform(steps: List(Step), reply: Subject(Result(Nil, Error)))
  WriteClipboard(text: String, reply: Subject(Result(Nil, Error)))
  ReadClipboard(reply: Subject(Result(Option(String), Error)))
  Describe(reply: Subject(Result(Info, Error)))
  Resize(width: Int, height: Int, reply: Subject(Result(Nil, Error)))
  Subscribe(subscriber: Subject(Event), reply: Subject(Result(Nil, Error)))
  Unsubscribe(subscriber: Subject(Event))
  Close(reply: Subject(Result(Nil, Error)))
  /// Answer `True` once no update with pixels has arrived for `quiet` ms,
  /// or `False` after `within` ms.
  AwaitStill(quiet: Int, within: Int, reply: Subject(Result(Bool, Error)))
  /// Time to look at the still-screen waits.
  CheckStill
  /// Re-ask for a full update if update number `updates` was the last one.
  Retry(updates: Int)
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

/// The outstanding request for the whole screen; the first one and a resize's
/// have no captures. It is answered once as many pixels as the screen has
/// were painted after it was sent. Less can be the answer to an older
/// incremental request, which may predate the captures' input. No other full
/// request is sent before that, since nothing in an answer says which of two
/// it belongs to.
type Request {
  Request(
    captures: List(Subject(Result(Capture, Error))),
    /// The area asked for, as far as it is on the screen: a server owes no
    /// more, also when the screen grows meanwhile.
    width: Int,
    height: Int,
    /// The first update that can answer: one under way when the request was
    /// sent does not count.
    first: Int,
    /// Pixels still to be painted.
    missing: Int,
  )
}

type Resizing {
  NotResizing
  /// Asked for before the first full update, which tells whether the server
  /// can resize.
  Deferred(width: Int, height: Int, reply: Subject(Result(Nil, Error)))
  Requested(reply: Subject(Result(Nil, Error)))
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
    /// Whether the first full update has arrived; until then capabilities
    /// such as resizing are unknown.
    ready: Bool,
    request: Option(Request),
    /// Whether an incremental request for still-screen waits is
    /// outstanding. The server may hold it until something changes, so no
    /// capture ever waits on it.
    watch_pending: Bool,
    /// When the last rectangle with pixels was applied, whether or not its
    /// update has ended.
    last_paint: Int,
    watchers: List(Watcher),
    /// The one pending `CheckStill`, due when the next watcher is.
    still_check: Option(process.Timer),
    /// Updates read so far, which numbers the one being read.
    updates: Int,
    /// Whether this server sends pixels only on a further request after a
    /// size-only update; learnt from the first retry it needed.
    retry_at_once: Bool,
    /// Captures that arrived after the request in flight was sent, served by
    /// the next one so that they see the screen after their own input.
    queued: List(Subject(Result(Capture, Error))),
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

/// The process that logs a supervised connection in again. Until it hands the
/// socket over, its end closes it.
type Login {
  Login(pid: Pid, monitor: process.Monitor)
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
      screens: None,
      ready: False,
      request: None,
      watch_pending: False,
      last_paint: native.monotonic_ms(),
      watchers: [],
      still_check: None,
      updates: 0,
      retry_at_once: False,
      queued: [],
      resizing: NotResizing,
    )
  let started =
    request_screen(state, [])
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
    ProcessDown(process.ProcessDown(monitor:, pid:, ..)), _ ->
      case shared.mode, actor {
        Owned(owner:, ..), Live(state) if owner == pid -> {
          shutdown(state, error.Disconnected("the owning process exited"))
          actor.stop()
        }
        _, Waiting(attempt:, login: Some(login), ..)
          if login.monitor == monitor
        ->
          error.Disconnected("the login process exited")
          |> wait(shared, attempt + 1, _)
          |> actor.continue
        _, _ -> subscribed(actor, drop_subscriber(shared.subscribers, monitor))
      }
    ProcessDown(process.PortDown(..)), _ -> actor.continue(actor)

    FromSocket(event), Live(state) -> from_socket(state, event)
    TakeCapture(reply), Live(state) -> take_capture(state, reply)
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
    Resize(width, height, reply), Live(state) ->
      settle(begin_resize(state, width, height, reply))
    AwaitStill(quiet, within, reply), Live(state) ->
      await_still(state, quiet, within, reply)
    CheckStill, Live(state) -> keep(check_still(state))
    Retry(updates), Live(state) ->
      case updates == state.updates && option.is_some(state.request) {
        False -> keep(state)
        True ->
          // Incremental: a full request would make TigerVNC answer with
          // the desktop size again, while the screen it already marked as
          // changed arrives for an incremental one.
          State(..state, retry_at_once: True)
          |> transmit(update_request(state, incremental: True))
          |> settle
      }
    Reconnect, Live(state) -> keep(state)
    Close(reply), Live(state) -> {
      shutdown(state, error.Disconnected("closed by the client"))
      process.send(reply, Ok(Nil))
      actor.stop()
    }

    Reconnect, Waiting(..) ->
      actor.continue(Waiting(..actor, login: Some(log_in(shared))))
    LoggedIn(from:, result:), Waiting(attempt:, login: Some(login), ..)
      if login.pid == from
    -> {
      process.demonitor_process(login.monitor)
      case result.try(result, open(shared, _)) {
        Ok(state) -> {
          notify(state, event.Reconnected)
          keep(state)
        }
        Error(error) -> actor.continue(wait(shared, attempt + 1, error))
      }
    }
    // Only the login under way answers, and once.
    LoggedIn(..), _ -> actor.continue(actor)
    Close(reply), Waiting(login:, ..) -> {
      // A socket already handed over closes with this process.
      option.map(login, fn(login) { process.kill(login.pid) })
      process.send(reply, Ok(Nil))
      actor.stop()
    }
    FromSocket(_), Waiting(..)
    | Retry(_), Waiting(..)
    | CheckStill, Waiting(..)
    -> actor.continue(actor)
    TakeCapture(reply), Waiting(last:, ..) -> unavailable(actor, last, reply)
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

fn settle(result: Result(State, Ended)) -> actor.Next(Actor, Message) {
  case result {
    Ok(state) -> keep(state)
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
      let result = {
        use session <- result.try(handshake.run(shared.config))
        native.give(session.socket, connection)
        |> result.replace(session)
        |> result.map_error(error.Disconnected)
      }
      // The connection may have ended meanwhile, and its name with it.
      native.try_send(shared.self, LoggedIn(process.self(), result))
    })
  Login(pid:, monitor: process.monitor(pid))
}

// --- Subscribers -----------------------------------------------------------

fn add_subscriber(
  subscribers: List(#(Subject(Event), process.Monitor)),
  subscriber: Subject(Event),
) -> List(#(Subject(Event), process.Monitor)) {
  case process.subject_owner(subscriber) {
    Ok(pid) -> [#(subscriber, process.monitor(pid)), ..subscribers]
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
      let state = State(..state, buffer: bit_array.append(state.buffer, data))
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
    native.Unrecognised -> keep(state)
  }
}

fn take_capture(
  state: State,
  reply: Subject(Result(Capture, Error)),
) -> actor.Next(Actor, Message) {
  case state.request {
    Some(_) -> keep(State(..state, queued: [reply, ..state.queued]))
    None -> settle(request_screen(state, [reply]))
  }
}

/// Asks for the whole screen on behalf of `captures`. The one place that
/// makes a `Request`, so that each knows what may answer it.
fn request_screen(
  state: State,
  captures: List(Subject(Result(Capture, Error))),
) -> Result(State, Ended) {
  let width = framebuffer.width(state.framebuffer)
  let height = framebuffer.height(state.framebuffer)
  // An update under way: being read, or its first bytes (message type 0)
  // buffered. A partial clipboard or bell message is not.
  let first = case state.phase, state.buffer {
    InUpdate(_), _ | Idle, <<0, _:bits>> -> state.updates + 1
    Idle, _ -> state.updates
  }
  let request =
    Request(captures:, width:, height:, first:, missing: width * height)
  State(..state, request: Some(request))
  |> transmit(update_request(state, incremental: False))
}

fn await_still(
  state: State,
  quiet: Int,
  within: Int,
  reply: Subject(Result(Bool, Error)),
) -> actor.Next(Actor, Message) {
  let now = native.monotonic_ms()
  let watcher =
    Watcher(
      reply:,
      quiet: int.max(quiet, 0),
      started: now,
      deadline: now + int.max(within, 0),
    )
  let state = check_still(State(..state, watchers: [watcher, ..state.watchers]))
  settle(watch(state))
}

// --- Writing ---------------------------------------------------------------

fn transmit(state: State, bytes: BitArray) -> Result(State, Ended) {
  case native.send(state.socket, bytes) {
    Ok(Nil) -> Ok(state)
    Error(reason) -> Error(Ended(state, error.Disconnected(reason)))
  }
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

// --- Resizing --------------------------------------------------------------

/// Sends SetDesktopSize when the server supports it, or answers `reply` at
/// once. An error means the socket failed; `reply` has been answered.
fn begin_resize(
  state: State,
  width: Int,
  height: Int,
  reply: Subject(Result(Nil, Error)),
) -> Result(State, Ended) {
  case state.resizing, state.ready, state.screens {
    Deferred(..), _, _ | Requested(_), _, _ -> {
      process.send(reply, Error(error.ResizeRefused("a resize is in progress")))
      Ok(state)
    }
    NotResizing, False, _ ->
      Ok(State(..state, resizing: Deferred(width, height, reply)))
    NotResizing, True, None -> {
      process.send(reply, Error(error.NotSupported("desktop resizing")))
      Ok(state)
    }
    NotResizing, True, Some(screens) -> {
      let screens = case screens {
        [first, ..] -> [wire.Screen(..first, x: 0, y: 0, w: width, h: height)]
        [] -> [wire.Screen(id: 0, x: 0, y: 0, w: width, h: height, flags: 0)]
      }
      use state <- result.try(
        State(..state, resizing: Requested(reply))
        |> transmit(wire.set_desktop_size(width, height, screens)),
      )
      case state.request {
        Some(_) -> Ok(state)
        // The server answers inside a framebuffer update, so one must be
        // asked for; a full one, since the whole screen changes.
        None -> request_screen(state, [])
      }
    }
  }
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
              let state = case header.encoding >= 0 {
                True ->
                  State(
                    ..state,
                    request: option.map(state.request, painted_for(
                      _,
                      state.updates,
                      header.w * header.h,
                    )),
                    last_paint: native.monotonic_ms(),
                  )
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
        request: option.map(state.request, still_owed(_, width, height)),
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
    1, Requested(reply) -> {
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
    _, _ -> resized(state, width, height)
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

/// How long to wait for the rest of the screen after an update that did not
/// complete it before asking again.
const retry_after = 100

fn finish_update(state: State) -> Result(State, Ended) {
  // Whatever answered, the server has no request of ours held any more: it
  // merges outstanding requests into the update it sends.
  let state =
    State(
      ..state,
      phase: Idle,
      updates: state.updates + 1,
      watch_pending: False,
    )
  case state.request {
    None -> Ok(state)
    Some(request) -> {
      let covers =
        request.width == framebuffer.width(state.framebuffer)
        && request.height == framebuffer.height(state.framebuffer)
      case request.missing <= 0, covers {
        False, _ -> ask_for_pixels(state)
        True, True -> answer(state, request.captures)
        // The screen grew, and nothing is owed for the rest of it.
        True, False -> request_screen(state, request.captures)
      }
    }
  }
  |> result.try(watch)
}

/// What a server still owes for `request` once the screen has a new size: the
/// part of the area that is still on the screen, all of it anew.
fn still_owed(request: Request, width: Int, height: Int) -> Request {
  let width = int.min(request.width, width)
  let height = int.min(request.height, height)
  Request(..request, width:, height:, missing: width * height)
}

/// Counts `area` pixels, painted by update number `update`.
fn painted_for(request: Request, update: Int, area: Int) -> Request {
  case update >= request.first {
    True -> Request(..request, missing: request.missing - area)
    False -> request
  }
}

/// Keeps one incremental request outstanding while anyone waits for a
/// still screen and no other request is.
fn watch(state: State) -> Result(State, Ended) {
  case state.watchers, state.request, state.watch_pending {
    [_, ..], None, False ->
      State(..state, watch_pending: True)
      |> transmit(update_request(state, incremental: True))
    _, _, _ -> Ok(state)
  }
}

/// Answers the waits whose screen has been still for their quiet period
/// or whose limit has passed, and looks again when the next one is due.
/// The new timer replaces the pending one, so a session never holds two.
fn check_still(state: State) -> State {
  case state.still_check {
    Some(timer) -> {
      process.cancel_timer(timer)
      Nil
    }
    None -> Nil
  }
  let now = native.monotonic_ms()
  let remaining =
    list.filter(state.watchers, fn(watcher) {
      let since = int.max(watcher.started, state.last_paint)
      case still_verdict(since, watcher.quiet, watcher.deadline, now) {
        Some(still) -> {
          process.send(watcher.reply, Ok(still))
          False
        }
        None -> True
      }
    })
  // Monotonic time can be negative, so the earliest due time is an Option.
  let next =
    list.fold(remaining, None, fn(next, watcher) {
      let since = int.max(watcher.started, state.last_paint)
      let due = int.min(since + watcher.quiet, watcher.deadline)
      case next {
        Some(next) if next <= due -> Some(next)
        _ -> Some(due)
      }
    })
  let still_check =
    option.map(next, fn(due) {
      process.send_after(state.shared.self, int.max(due - now, 1), CheckStill)
    })
  State(..state, watchers: remaining, still_check:)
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

/// After an update that left a part of the screen still to come.
fn ask_for_pixels(state: State) -> Result(State, Ended) {
  // Some servers follow a size-only update with the pixels for the same
  // request (x11vnc); others wait for another request (TigerVNC).
  case state.retry_at_once {
    True -> transmit(state, update_request(state, incremental: True))
    False -> {
      process.send_after(state.shared.self, retry_after, Retry(state.updates))
      Ok(state)
    }
  }
}

/// Answers `captures` with the screen, now whole, and goes on with what waited
/// for it.
fn answer(
  state: State,
  captures: List(Subject(Result(Capture, Error))),
) -> Result(State, Ended) {
  let capture =
    Capture(
      width: framebuffer.width(state.framebuffer),
      height: framebuffer.height(state.framebuffer),
      pixels: framebuffer.pixels(state.framebuffer),
    )
  list.each(captures, fn(reply) { process.send(reply, Ok(capture)) })
  let state = State(..state, ready: True, request: None)
  use state <- result.try(case state.resizing {
    Deferred(width, height, reply) ->
      begin_resize(State(..state, resizing: NotResizing), width, height, reply)
    NotResizing | Requested(_) -> Ok(state)
  })
  let served = State(..state, queued: [])
  case state.queued, state.request {
    [], _ -> Ok(state)
    // A resize has just asked for the screen; its answer serves them too.
    captures, Some(request) ->
      Ok(State(..served, request: Some(Request(..request, captures:))))
    captures, None -> request_screen(served, captures)
  }
}

/// The captures the outstanding request serves.
fn captures(state: State) -> List(Subject(Result(Capture, Error))) {
  case state.request {
    Some(request) -> request.captures
    None -> []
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
  list.each(list.append(captures(state), state.queued), fn(reply) {
    process.send(reply, Error(reason))
  })
  list.each(state.watchers, fn(watcher) {
    process.send(watcher.reply, Error(reason))
  })
  case state.resizing {
    Requested(reply) | Deferred(reply:, ..) ->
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
    error.InvalidChord(reason) -> "invalid key chord: " <> reason
  }
}
