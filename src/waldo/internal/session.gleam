//// One actor per connection. It owns the socket, the zlib streams, the
//// framebuffer, the pointer and button state, the last clipboard text and
//// the subscriber list, and it is the only process that touches them.

import gleam/bit_array
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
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
  Owned(owner: Pid)
  Supervised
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

type State {
  State(
    socket: Socket,
    self: Subject(Message),
    mode: Mode,
    config: Config,
    buffer: BitArray,
    phase: Phase,
    framebuffer: Framebuffer,
    name: String,
    zrle: Inflater,
    zlib: Inflater,
    buttons: Int,
    x: Int,
    y: Int,
    clipboard: Option(String),
    subscribers: List(#(Subject(Event), process.Monitor)),
    /// The server's screen layout, once it has announced ExtendedDesktopSize.
    screens: Option(List(wire.Screen)),
    /// Whether the first full update has arrived; until then capabilities
    /// such as resizing are unknown.
    ready: Bool,
    /// Whether a full request for captures is outstanding.
    in_flight: Bool,
    /// Whether an incremental request for still-screen waits is
    /// outstanding. The server may hold it until something changes, so no
    /// capture ever waits on it.
    watch_pending: Bool,
    /// When the last rectangle with pixels was applied, whether or not its
    /// update has ended.
    last_paint: Int,
    /// Whether the captures in `current` were asked for while a watch
    /// request was outstanding. An update answering that older request may
    /// arrive first and predate their input, so only an update that paints
    /// the whole screen, as the answer to their full request does, serves
    /// them.
    strict: Bool,
    /// Whether the update being read had begun before the strict captures
    /// asked; it never serves them.
    skip: Bool,
    /// Pixels painted by the update being read.
    painted_area: Int,
    watchers: List(Watcher),
    /// The one pending `CheckStill`, due when the next watcher is.
    still_check: Option(process.Timer),
    /// Whether the update being read carried pixels. Servers answer some
    /// requests with only size or name changes; those do not satisfy a
    /// capture.
    painted: Bool,
    /// Updates read so far, to tell whether a retry is still needed.
    updates: Int,
    /// Whether this server sends pixels only on a further request after a
    /// size-only update; learnt from the first retry it needed.
    retry_at_once: Bool,
    /// Captures served by the update in flight.
    current: List(Subject(Result(Capture, Error))),
    /// Captures that arrived after the request in flight was sent, served by
    /// the next one so that they see the screen after their own input.
    queued: List(Subject(Result(Capture, Error))),
    resizing: Option(Subject(Result(Nil, Error))),
    pending_resize: Option(#(Int, Int, Subject(Result(Nil, Error)))),
  )
}

type Actor {
  Live(State)
  /// A supervised connection between a drop and the next login.
  Waiting(Dormant)
}

type Dormant {
  Dormant(
    self: Subject(Message),
    mode: Mode,
    config: Config,
    clipboard: Option(String),
    subscribers: List(#(Subject(Event), process.Monitor)),
    attempt: Int,
    last: Error,
  )
}

/// Starts the actor; it connects and logs in before `start` returns. On an
/// owned start, a login failure is also sent to `failures` with its type.
pub fn start(
  config: Config,
  mode: Mode,
  name: Option(process.Name(Message)),
  failures: Option(Subject(Error)),
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  let builder =
    actor.new_with_initialiser(config.connect_timeout + 1000, fn(self) {
      initialise(self, config, mode, failures)
    })
    |> actor.on_message(handle)
  case name {
    Some(name) -> actor.named(builder, name)
    None -> builder
  }
  |> actor.start
}

fn initialise(
  self: Subject(Message),
  config: Config,
  mode: Mode,
  failures: Option(Subject(Error)),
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
  case login(self, config, mode, None, []), mode {
    Ok(state), Owned(owner) -> {
      process.monitor(owner)
      ready(Live(state))
    }
    Ok(state), Supervised -> ready(Live(state))
    Error(error), Owned(_) -> {
      case failures {
        Some(failures) -> process.send(failures, error)
        None -> Nil
      }
      Error(describe_error(error))
    }
    Error(error), Supervised ->
      ready(Waiting(wait(Dormant(self, mode, config, None, [], 0, error))))
  }
}

/// Connects, logs in and asks for the first full update.
fn login(
  self: Subject(Message),
  config: Config,
  mode: Mode,
  clipboard: Option(String),
  subscribers: List(#(Subject(Event), process.Monitor)),
) -> Result(State, Error) {
  case handshake.run(config) {
    Error(error) -> Error(error)
    Ok(session) -> {
      let state =
        State(
          socket: session.socket,
          self:,
          mode:,
          config:,
          buffer: <<>>,
          phase: Idle,
          framebuffer: framebuffer.new(session.width, session.height),
          name: session.name,
          zrle: native.inflate_open(),
          zlib: native.inflate_open(),
          buttons: 0,
          x: 0,
          y: 0,
          clipboard:,
          subscribers:,
          screens: None,
          ready: False,
          in_flight: True,
          watch_pending: False,
          last_paint: native.monotonic_ms(),
          strict: False,
          skip: False,
          painted_area: 0,
          watchers: [],
          still_check: None,
          painted: False,
          updates: 0,
          retry_at_once: False,
          current: [],
          queued: [],
          resizing: None,
          pending_resize: None,
        )
      let started =
        native.send(state.socket, full_request(state.framebuffer))
        |> result_then(fn(_) { native.activate(state.socket) })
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
  }
}

fn handle(actor: Actor, message: Message) -> actor.Next(Actor, Message) {
  case actor {
    Live(state) -> live(state, message)
    Waiting(dormant) -> waiting(dormant, message)
  }
}

fn keep(state: State) -> actor.Next(Actor, Message) {
  actor.continue(Live(state))
}

// --- Reconnecting ----------------------------------------------------------

const backoff_base = 250

const backoff_cap = 30_000

/// Schedules the next attempt: 250 ms doubling to 30 s, with up to 25%
/// random jitter so that many connections do not retry in step.
fn wait(dormant: Dormant) -> Dormant {
  let delay =
    int.min(
      backoff_cap,
      backoff_base * power_of_two(int.min(dormant.attempt, 10)),
    )
  let jitter = int.random(delay / 4 + 1)
  process.send_after(dormant.self, delay + jitter, Reconnect)
  dormant
}

fn power_of_two(exponent: Int) -> Int {
  case exponent <= 0 {
    True -> 1
    False -> 2 * power_of_two(exponent - 1)
  }
}

fn waiting(dormant: Dormant, message: Message) -> actor.Next(Actor, Message) {
  case message {
    Reconnect ->
      case
        login(
          dormant.self,
          dormant.config,
          dormant.mode,
          dormant.clipboard,
          dormant.subscribers,
        )
      {
        Ok(state) -> {
          notify(state, event.Reconnected)
          keep(state)
        }
        Error(error) ->
          actor.continue(
            Waiting(wait(
              Dormant(..dormant, attempt: dormant.attempt + 1, last: error),
            )),
          )
      }
    FromSocket(_) | Retry(_) | CheckStill -> actor.continue(Waiting(dormant))
    AwaitStill(reply:, ..) -> answer(dormant, reply, unavailable(dormant))
    ProcessDown(process.ProcessDown(monitor:, ..)) ->
      actor.continue(Waiting(
        Dormant(
          ..dormant,
          subscribers: drop_subscriber(dormant.subscribers, monitor),
        ),
      ))
    ProcessDown(process.PortDown(..)) -> actor.continue(Waiting(dormant))
    TakeCapture(reply) -> answer(dormant, reply, unavailable(dormant))
    Perform(reply:, ..) -> answer(dormant, reply, unavailable(dormant))
    WriteClipboard(reply:, ..) -> answer(dormant, reply, unavailable(dormant))
    Describe(reply) -> answer(dormant, reply, unavailable(dormant))
    Resize(reply:, ..) -> answer(dormant, reply, unavailable(dormant))
    ReadClipboard(reply) -> answer(dormant, reply, Ok(dormant.clipboard))
    Subscribe(subscriber, reply) ->
      answer(
        Dormant(
          ..dormant,
          subscribers: add_subscriber(dormant.subscribers, subscriber),
        ),
        reply,
        Ok(Nil),
      )
    Unsubscribe(subscriber) ->
      actor.continue(Waiting(
        Dormant(
          ..dormant,
          subscribers: remove_subscriber(dormant.subscribers, subscriber),
        ),
      ))
    Close(reply) -> {
      process.send(reply, Ok(Nil))
      actor.stop()
    }
  }
}

fn unavailable(dormant: Dormant) -> Result(a, Error) {
  Error(error.Disconnected(
    "reconnecting after: " <> describe_error(dormant.last),
  ))
}

fn answer(
  dormant: Dormant,
  reply: Subject(a),
  value: a,
) -> actor.Next(Actor, Message) {
  process.send(reply, value)
  actor.continue(Waiting(dormant))
}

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

fn live(state: State, message: Message) -> actor.Next(Actor, Message) {
  case message {
    FromSocket(native.SocketData(data)) -> {
      let state = State(..state, buffer: bit_array.append(state.buffer, data))
      case advance(state) {
        Error(error) -> fail(state, error)
        Ok(state) ->
          case native.activate(state.socket) {
            Ok(Nil) -> keep(state)
            Error(reason) -> fail(state, error.Disconnected(reason))
          }
      }
    }
    FromSocket(native.SocketClosed) ->
      fail(state, error.Disconnected("the server closed the connection"))
    FromSocket(native.SocketFailed(reason)) ->
      fail(state, error.Disconnected(reason))
    FromSocket(native.Unrecognised) -> keep(state)

    ProcessDown(process.ProcessDown(monitor:, pid:, ..)) ->
      case state.mode {
        Owned(owner) if owner == pid -> {
          shutdown(state, error.Disconnected("the owning process exited"))
          actor.stop()
        }
        _ ->
          keep(
            State(
              ..state,
              subscribers: drop_subscriber(state.subscribers, monitor),
            ),
          )
      }
    ProcessDown(process.PortDown(..)) -> keep(state)

    TakeCapture(reply) ->
      case state.in_flight {
        True -> keep(State(..state, queued: [reply, ..state.queued]))
        False ->
          case native.send(state.socket, full_request(state.framebuffer)) {
            Ok(Nil) -> {
              // An update under way: being read, or its first bytes (message
              // type 0) buffered. A partial clipboard or bell message is not.
              let begun = case state.phase, state.buffer {
                InUpdate(_), _ -> True
                Idle, <<0, _:bits>> -> True
                Idle, _ -> False
              }
              keep(
                State(
                  ..state,
                  in_flight: True,
                  current: [reply, ..state.current],
                  strict: state.watch_pending,
                  skip: state.watch_pending && begun,
                ),
              )
            }
            Error(reason) -> {
              process.send(reply, Error(error.Disconnected(reason)))
              fail(state, error.Disconnected(reason))
            }
          }
      }

    Perform(steps, reply) -> {
      let #(state, bytes) = encode_steps(state, steps)
      write(state, bytes, reply)
    }

    WriteClipboard(text, reply) -> {
      let state = State(..state, clipboard: Some(text))
      write(state, wire.client_cut_text(text), reply)
    }
    ReadClipboard(reply) -> {
      process.send(reply, Ok(state.clipboard))
      keep(state)
    }
    Describe(reply) -> {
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

    Resize(width, height, reply) -> resize(state, width, height, reply)

    Subscribe(subscriber, reply) -> {
      process.send(reply, Ok(Nil))
      keep(
        State(
          ..state,
          subscribers: add_subscriber(state.subscribers, subscriber),
        ),
      )
    }
    Unsubscribe(subscriber) ->
      keep(
        State(
          ..state,
          subscribers: remove_subscriber(state.subscribers, subscriber),
        ),
      )
    Reconnect -> keep(state)

    AwaitStill(quiet, within, reply) -> {
      let now = native.monotonic_ms()
      let watcher =
        Watcher(
          reply:,
          quiet: int.max(quiet, 0),
          started: now,
          deadline: now + int.max(within, 0),
        )
      let state =
        check_still(State(..state, watchers: [watcher, ..state.watchers]))
      case watch(state) {
        Ok(state) -> keep(state)
        Error(error) -> fail(state, error)
      }
    }
    CheckStill -> keep(check_still(state))

    Retry(updates) ->
      case updates == state.updates && state.in_flight {
        False -> keep(state)
        True ->
          // Incremental: a full request would make TigerVNC answer with
          // the desktop size again, while the screen it already marked as
          // changed arrives for an incremental one.
          case
            native.send(state.socket, incremental_request(state.framebuffer))
          {
            Ok(Nil) -> keep(State(..state, retry_at_once: True))
            Error(reason) -> fail(state, error.Disconnected(reason))
          }
      }

    Close(reply) -> {
      shutdown(state, error.Disconnected("closed by the client"))
      process.send(reply, Ok(Nil))
      actor.stop()
    }
  }
}

// --- Writing ---------------------------------------------------------------

fn write(
  state: State,
  bytes: BitArray,
  reply: Subject(Result(Nil, Error)),
) -> actor.Next(Actor, Message) {
  case native.send(state.socket, bytes) {
    Ok(Nil) -> {
      process.send(reply, Ok(Nil))
      keep(state)
    }
    Error(reason) -> {
      process.send(reply, Error(error.Disconnected(reason)))
      fail(state, error.Disconnected(reason))
    }
  }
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
          let buttons =
            int.bitwise_and(state.buttons, int.bitwise_not(mask))
            |> int.bitwise_and(0xff)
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

fn incremental_request(framebuffer: Framebuffer) -> BitArray {
  wire.framebuffer_update_request(
    True,
    0,
    0,
    framebuffer.width(framebuffer),
    framebuffer.height(framebuffer),
  )
}

fn full_request(framebuffer: Framebuffer) -> BitArray {
  wire.framebuffer_update_request(
    False,
    0,
    0,
    framebuffer.width(framebuffer),
    framebuffer.height(framebuffer),
  )
}

// --- Resizing --------------------------------------------------------------

fn resize(
  state: State,
  width: Int,
  height: Int,
  reply: Subject(Result(Nil, Error)),
) -> actor.Next(Actor, Message) {
  case begin_resize(state, width, height, reply) {
    Ok(state) -> keep(state)
    Error(error) -> fail(state, error)
  }
}

/// Sends SetDesktopSize when the server supports it, or answers `reply` at
/// once. An error means the socket failed; `reply` has been answered.
fn begin_resize(
  state: State,
  width: Int,
  height: Int,
  reply: Subject(Result(Nil, Error)),
) -> Result(State, Error) {
  case state.ready, state.screens, state.resizing, state.pending_resize {
    _, _, Some(_), _ | _, _, _, Some(_) -> {
      process.send(reply, Error(error.ResizeRefused("a resize is in progress")))
      Ok(state)
    }
    False, _, None, None ->
      Ok(State(..state, pending_resize: Some(#(width, height, reply))))
    True, None, None, None -> {
      process.send(reply, Error(error.NotSupported("desktop resizing")))
      Ok(state)
    }
    True, Some(screens), None, None -> {
      let screens = case screens {
        [first, ..] -> [wire.Screen(..first, x: 0, y: 0, w: width, h: height)]
        [] -> [wire.Screen(id: 0, x: 0, y: 0, w: width, h: height, flags: 0)]
      }
      let request = wire.set_desktop_size(width, height, screens)
      // The server answers inside a framebuffer update, so one must be asked
      // for; a full one, since the whole screen changes.
      let bytes = case state.in_flight {
        True -> request
        False -> bit_array.append(request, full_request(state.framebuffer))
      }
      case native.send(state.socket, bytes) {
        Ok(Nil) -> Ok(State(..state, resizing: Some(reply), in_flight: True))
        Error(reason) -> {
          process.send(reply, Error(error.Disconnected(reason)))
          Error(error.Disconnected(reason))
        }
      }
    }
  }
}

// --- Reading ---------------------------------------------------------------

/// Consumes every complete message in the buffer.
fn advance(state: State) -> Result(State, Error) {
  case state.phase {
    Idle ->
      case wire.server_message(state.buffer) {
        NeedMore -> Ok(state)
        Invalid(reason) -> Error(error.ProtocolViolation(reason))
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
              advance(State(..state, clipboard: Some(text)))
            }
            wire.ColourMapEntries -> advance(state)
          }
        }
      }
    InUpdate(0) ->
      case finish_update(state) {
        Ok(state) -> advance(state)
        Error(error) -> Error(error)
      }
    InUpdate(remaining) ->
      case wire.rectangle_header(state.buffer) {
        NeedMore -> Ok(state)
        Invalid(reason) -> Error(error.ProtocolViolation(reason))
        Parsed(header, body) ->
          case rectangle(state, header, body) {
            Error(error) -> Error(error)
            Ok(None) -> Ok(state)
            Ok(Some(#(state, rest, done))) -> {
              let state = case header.encoding >= 0 {
                True ->
                  State(
                    ..state,
                    painted: True,
                    painted_area: state.painted_area + header.w * header.h,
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
        let framebuffer =
          framebuffer.copy(state.framebuffer, source.0, source.1, x, y, w, h)
        Ok(#(State(..state, framebuffer:), rest, False))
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
        let name = case bit_array.to_string(name) {
          Ok(name) -> name
          Error(Nil) -> native.latin1_to_string(name)
        }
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
    Parsed(value, rest) ->
      case next(value, rest) {
        Ok(result) -> Ok(Some(result))
        Error(error) -> Error(error)
      }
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
    1, Some(reply) -> {
      case status {
        0 -> process.send(reply, Ok(Nil))
        _ ->
          process.send(reply, Error(error.ResizeRefused(resize_status(status))))
      }
      let state = State(..state, resizing: None)
      case status {
        0 -> resized(state, width, height)
        _ -> state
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

/// How long to wait for pixels after an update that carried none before
/// asking again.
const retry_after = 100

fn finish_update(state: State) -> Result(State, Error) {
  // Whatever answered, the server has no request of ours held any more: it
  // merges outstanding requests into the update it sends.
  let state =
    State(
      ..state,
      phase: Idle,
      updates: state.updates + 1,
      watch_pending: False,
    )
  let whole =
    framebuffer.width(state.framebuffer) * framebuffer.height(state.framebuffer)
  let serves = !state.strict || { state.painted_area >= whole && !state.skip }
  let painted = state.painted
  let state = State(..state, painted: False, painted_area: 0, skip: False)
  let finished = case painted, serves {
    True, True -> finish_painted_update(state)
    // An older answer to a watch request: the strict captures wait for
    // the answer to their own full request, which is still to come.
    True, False -> Ok(state)
    False, _ -> finish_pixel_less_update(state)
  }
  result_then(finished, watch)
}

/// Keeps one incremental request outstanding while anyone waits for a
/// still screen and no other request is.
fn watch(state: State) -> Result(State, Error) {
  case state.watchers, state.in_flight || state.watch_pending {
    [], _ | _, True -> Ok(state)
    _, False ->
      case native.send(state.socket, incremental_request(state.framebuffer)) {
        Ok(Nil) -> Ok(State(..state, watch_pending: True))
        Error(reason) -> Error(error.Disconnected(reason))
      }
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
      process.send_after(state.self, int.max(due - now, 1), CheckStill)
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

fn finish_pixel_less_update(state: State) -> Result(State, Error) {
  case state.in_flight {
    // An update no capture waits for, such as one answering a still-screen
    // wait: nothing to retry.
    False -> Ok(state)
    True ->
      // Some servers follow a size-only update with the pixels for the same
      // request (x11vnc); others wait for another request (TigerVNC).
      case state.retry_at_once {
        True ->
          case
            native.send(state.socket, incremental_request(state.framebuffer))
          {
            Ok(Nil) -> Ok(state)
            Error(reason) -> Error(error.Disconnected(reason))
          }
        False -> {
          process.send_after(state.self, retry_after, Retry(state.updates))
          Ok(state)
        }
      }
  }
}

fn finish_painted_update(state: State) -> Result(State, Error) {
  let capture =
    Capture(
      width: framebuffer.width(state.framebuffer),
      height: framebuffer.height(state.framebuffer),
      pixels: framebuffer.pixels(state.framebuffer),
    )
  list.each(state.current, fn(reply) { process.send(reply, Ok(capture)) })
  let state =
    State(
      ..state,
      phase: Idle,
      ready: True,
      current: [],
      in_flight: False,
      strict: False,
    )
  let resumed = case state.pending_resize {
    Some(#(width, height, reply)) ->
      begin_resize(State(..state, pending_resize: None), width, height, reply)
    None -> Ok(state)
  }
  case resumed {
    Error(error) -> Error(error)
    Ok(state) ->
      case state.queued, state.in_flight {
        [], _ -> Ok(state)
        queued, True -> Ok(State(..state, current: queued, queued: []))
        queued, False ->
          case native.send(state.socket, full_request(state.framebuffer)) {
            Ok(Nil) ->
              Ok(State(..state, current: queued, queued: [], in_flight: True))
            Error(reason) -> Error(error.Disconnected(reason))
          }
      }
  }
}

// --- Ending ----------------------------------------------------------------

fn fail(state: State, reason: Error) -> actor.Next(Actor, Message) {
  shutdown(state, reason)
  case state.mode {
    Owned(_) -> actor.stop()
    Supervised ->
      actor.continue(
        Waiting(
          wait(Dormant(
            self: state.self,
            mode: state.mode,
            config: state.config,
            clipboard: state.clipboard,
            subscribers: state.subscribers,
            attempt: 0,
            last: reason,
          )),
        ),
      )
  }
}

fn shutdown(state: State, reason: Error) -> Nil {
  native.close(state.socket)
  native.inflate_close(state.zrle)
  native.inflate_close(state.zlib)
  list.each(list.append(state.current, state.queued), fn(reply) {
    process.send(reply, Error(reason))
  })
  list.each(state.watchers, fn(watcher) {
    process.send(watcher.reply, Error(reason))
  })
  case state.resizing {
    Some(reply) -> process.send(reply, Error(reason))
    None -> Nil
  }
  case state.pending_resize {
    Some(#(_, _, reply)) -> process.send(reply, Error(reason))
    None -> Nil
  }
  notify(state, event.Disconnected(reason))
}

fn notify(state: State, event: Event) -> Nil {
  list.each(state.subscribers, fn(entry) {
    // A named subscriber may have exited before its monitor's message is
    // read, and sending to a name nobody holds raises.
    case process.subject_owner(entry.0) {
      Ok(_) -> process.send(entry.0, event)
      Error(Nil) -> Nil
    }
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

fn result_then(
  result: Result(a, e),
  next: fn(a) -> Result(b, e),
) -> Result(b, e) {
  case result {
    Ok(value) -> next(value)
    Error(error) -> Error(error)
  }
}
