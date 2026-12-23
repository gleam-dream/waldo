//// Control a remote desktop over VNC (the RFB protocol, RFC 6143): look at
//// it, move and click the pointer, type, and share the clipboard.
////
//// ```gleam
//// import waldo
//// import waldo/config.{Config, Password}
//// import waldo/image
////
//// pub fn main() {
////   let config = Config(..config.new("10.0.0.5"), credentials: Password("secret"))
////   let assert Ok(desktop) = waldo.connect(config)
////   let assert Ok(screen) = waldo.screenshot(desktop)
////   let png = image.to_png(screen)
////   let assert Ok(Nil) = waldo.click(desktop, 120, 300)
////   let assert Ok(Nil) = waldo.type_text(desktop, "hello\n")
////   let assert Ok(Nil) = waldo.press(desktop, "ctrl+s")
////   waldo.close(desktop)
//// }
//// ```
////
//// Each connection is one process that owns the socket and the remote
//// screen's state. `connect` ties it to the calling process: it closes when
//// that process exits or the connection drops. `supervised` puts it in a
//// supervision tree instead, where it reconnects by itself.

import gleam/erlang/process.{type Name, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option}
import gleam/otp/actor
import gleam/otp/supervision.{type ChildSpecification}
import gleam/result
import waldo/config.{type Config}
import waldo/error.{type Error}
import waldo/event.{type Event}
import waldo/image.{type Image, Image}
import waldo/internal/native
import waldo/internal/session.{
  ButtonDown, ButtonUp, KeyDown, KeyUp, MoveTo, Owned, Supervised,
}
import waldo/key.{type Key}

/// A connection to one remote desktop. Every operation on it waits at most
/// the configured `timeout`, except `wait_until_still`, which waits at most
/// its own limit plus that timeout.
pub opaque type Desktop {
  Desktop(subject: Subject(session.Message), timeout: Int)
}

/// The messages a connection process receives; only needed to name one with
/// `process.new_name` for `supervised`.
pub type Message =
  session.Message

pub type Info {
  Info(width: Int, height: Int, name: String)
}

/// How a wait for a still screen ended.
pub type Stillness {
  /// No update with pixels arrived for the quiet period.
  Still
  /// The screen was still changing when the limit passed, as a clock with
  /// seconds or a video keeps it; take the screenshot anyway.
  KeptChanging
}

pub type Button {
  LeftButton
  MiddleButton
  RightButton
}

pub type Direction {
  ScrollUp
  ScrollDown
  ScrollLeft
  ScrollRight
}

// --- Connecting ------------------------------------------------------------

/// Connects and logs in. The connection closes when the calling process
/// exits, when `close` is called, or when the server or network drops it;
/// after that every operation returns `Disconnected`.
pub fn connect(config: Config) -> Result(Desktop, Error) {
  let failures = process.new_subject()
  case session.start(config, Owned(process.self(), failures)) {
    Ok(started) -> {
      // The connection follows its owner through a monitor, not a link, so a
      // dropped connection never kills the caller.
      process.unlink(started.pid)
      Ok(Desktop(started.data, config.timeout))
    }
    Error(actor.InitFailed(reason)) ->
      case process.receive(failures, 0) {
        Ok(error) -> Error(error)
        Error(Nil) -> Error(error.ConnectionFailed(reason))
      }
    Error(actor.InitTimeout) -> Error(error.Timeout)
    Error(actor.InitExited(_)) ->
      Error(error.ConnectionFailed("the connection process exited"))
  }
}

/// A child specification for a supervision tree, registered as `name`;
/// reach it with `named`. The process outlives the connection: when login
/// fails or the connection drops it retries with exponential backoff (250 ms
/// doubling to 30 s, with jitter), answering operations with `Disconnected`
/// meanwhile and sending `Reconnected` to subscribers when it is back. The
/// supervisor only restarts it after a crash; `close` ends it for good.
pub fn supervised(
  config: Config,
  name: Name(Message),
) -> ChildSpecification(Desktop) {
  supervision.worker(fn() {
    session.start(config, Supervised(name))
    |> result.map(fn(started) {
      actor.Started(..started, data: Desktop(started.data, config.timeout))
    })
  })
  |> supervision.restart(supervision.Transient)
}

/// The connection registered as `name` by `supervised`. The handle follows
/// restarts, since it resolves the name on every operation.
pub fn named(name: Name(Message), timeout: Int) -> Desktop {
  Desktop(process.named_subject(name), timeout)
}

/// The same connection with another operation timeout, in milliseconds.
pub fn with_timeout(desktop: Desktop, timeout: Int) -> Desktop {
  Desktop(..desktop, timeout:)
}

/// Logs out and closes the connection. Closing a closed connection does
/// nothing.
///
/// What was sent before still goes out first. If the server reads slowly or
/// has stopped reading, that can take longer than the operation timeout:
/// `close` then returns, and the connection ends later by itself: once the
/// server has taken everything, or within minutes after it stops reading,
/// whatever it sends meanwhile.
pub fn close(desktop: Desktop) -> Nil {
  let _ = call(desktop, session.Close)
  Nil
}

// --- Looking ---------------------------------------------------------------

/// The desktop's size and name.
pub fn info(desktop: Desktop) -> Result(Info, Error) {
  call(desktop, session.Describe)
  |> result.map(fn(info) { Info(info.width, info.height, info.name) })
}

/// A full picture of the screen. Each call asks the server for the whole
/// screen, after every input sent before it, and waits until all of it was
/// painted after the server read that request. Servers that can resize the
/// desktop say when they did. With others, and in two rare cases, the picture
/// can miss the latest input; ADR 6 in the repository lists them.
///
/// A server that stops in the middle of its answer is asked again after five
/// seconds, so a shorter timeout ends in `Timeout`.
pub fn screenshot(desktop: Desktop) -> Result(Image, Error) {
  call(desktop, session.TakeCapture(desktop.timeout, _))
  |> result.map(fn(capture) {
    Image(capture.width, capture.height, native.rgbx_to_rgba(capture.pixels))
  })
}

/// Waits until the screen has been still for `quiet` milliseconds, counted
/// from the later of this call and the last change, for at most `within`
/// milliseconds. `Still` means only that nothing was drawn for the quiet
/// period: an action that pauses longer than that and draws again is not
/// covered, so choose `quiet` longer than the pauses you expect. Call it
/// after an action and before a screenshot, so the screenshot is less
/// likely to catch the action half drawn:
///
/// ```gleam
/// use _ <- result.try(waldo.click(desktop, 120, 300))
/// use _ <- result.try(waldo.wait_until_still(desktop, 300, 5000))
/// waldo.screenshot(desktop)
/// ```
///
/// While the server still owes the picture of a screenshot whose caller has
/// stopped waiting, for up to five seconds, the screen does not count as still,
/// so a short `within` can end in `KeptChanging`.
///
/// The server reports only changes, so a still screen costs no traffic.
/// Waits longer than the handle's timeout are allowed: this call waits
/// `within` plus that timeout.
pub fn wait_until_still(
  desktop: Desktop,
  quiet: Int,
  within: Int,
) -> Result(Stillness, Error) {
  call(
    Desktop(..desktop, timeout: desktop.timeout + int.max(within, 0)),
    fn(reply) { session.AwaitStill(quiet:, within:, reply:) },
  )
  |> result.map(fn(still) {
    case still {
      True -> Still
      False -> KeptChanging
    }
  })
}

// --- Pointer ---------------------------------------------------------------

/// Moves the pointer. Coordinates are clamped to the screen.
pub fn move(desktop: Desktop, x: Int, y: Int) -> Result(Nil, Error) {
  perform(desktop, [MoveTo(x, y)])
}

/// Moves to `x`, `y` and clicks the left button.
pub fn click(desktop: Desktop, x: Int, y: Int) -> Result(Nil, Error) {
  click_with(desktop, x, y, LeftButton, 1)
}

pub fn double_click(desktop: Desktop, x: Int, y: Int) -> Result(Nil, Error) {
  click_with(desktop, x, y, LeftButton, 2)
}

pub fn right_click(desktop: Desktop, x: Int, y: Int) -> Result(Nil, Error) {
  click_with(desktop, x, y, RightButton, 1)
}

/// Moves to `x`, `y` and clicks `button` `count` times.
pub fn click_with(
  desktop: Desktop,
  x: Int,
  y: Int,
  button: Button,
  count: Int,
) -> Result(Nil, Error) {
  let clicks = presses(button_mask(button), int.max(count, 1))
  perform(desktop, [MoveTo(x, y), ..clicks])
}

/// Holds `button` down where the pointer is.
pub fn press_button(desktop: Desktop, button: Button) -> Result(Nil, Error) {
  perform(desktop, [ButtonDown(button_mask(button))])
}

/// Releases `button` where the pointer is.
pub fn release_button(desktop: Desktop, button: Button) -> Result(Nil, Error) {
  perform(desktop, [ButtonUp(button_mask(button))])
}

/// Presses the left button at `from`, moves to `to` in small steps and
/// releases it there.
pub fn drag(
  desktop: Desktop,
  from: #(Int, Int),
  to: #(Int, Int),
) -> Result(Nil, Error) {
  let steps = 10
  let path =
    int.range(from: steps, to: 0, with: [], run: fn(acc, i) {
      [
        MoveTo(
          from.0 + { to.0 - from.0 } * i / steps,
          from.1 + { to.1 - from.1 } * i / steps,
        ),
        ..acc
      ]
    })
  let mask = button_mask(LeftButton)
  perform(
    desktop,
    list.flatten([
      [MoveTo(from.0, from.1), ButtonDown(mask)],
      path,
      [
        ButtonUp(mask),
      ],
    ]),
  )
}

/// Scrolls `steps` wheel notches with the pointer at `x`, `y`.
pub fn scroll(
  desktop: Desktop,
  x: Int,
  y: Int,
  direction: Direction,
  steps: Int,
) -> Result(Nil, Error) {
  let mask = case direction {
    ScrollUp -> 8
    ScrollDown -> 16
    ScrollLeft -> 32
    ScrollRight -> 64
  }
  perform(desktop, [MoveTo(x, y), ..presses(mask, steps)])
}

fn presses(mask: Int, count: Int) -> List(session.Step) {
  list.repeat([ButtonDown(mask), ButtonUp(mask)], count) |> list.flatten
}

fn button_mask(button: Button) -> Int {
  case button {
    LeftButton -> 1
    MiddleButton -> 2
    RightButton -> 4
  }
}

// --- Keyboard --------------------------------------------------------------

/// Types `text` one character at a time. A line end (`"\n"`, `"\r\n"` or
/// `"\r"`) presses Enter once and a tab presses Tab.
pub fn type_text(desktop: Desktop, text: String) -> Result(Nil, Error) {
  let steps =
    key.characters(text)
    |> list.flat_map(fn(character) {
      let keysym = key.character_keysym(character)
      [KeyDown(keysym), KeyUp(keysym)]
    })
  perform(desktop, steps)
}

/// Presses and releases a chord such as `"ctrl+c"`, `"alt+tab"` or
/// `"Enter"`; see `key.parse` for the names.
pub fn press(desktop: Desktop, chord: String) -> Result(Nil, Error) {
  case key.parse(chord) {
    Ok(keys) -> press_keys(desktop, keys)
    Error(reason) -> Error(error.InvalidChord(reason))
  }
}

/// Presses `keys` in order and releases them in reverse order.
pub fn press_keys(desktop: Desktop, keys: List(Key)) -> Result(Nil, Error) {
  let keysyms = list.map(keys, key.keysym)
  perform(
    desktop,
    list.append(
      list.map(keysyms, KeyDown),
      list.map(list.reverse(keysyms), KeyUp),
    ),
  )
}

/// Holds `key` down until `key_up`.
pub fn key_down(desktop: Desktop, key: Key) -> Result(Nil, Error) {
  perform(desktop, [KeyDown(key.keysym(key))])
}

pub fn key_up(desktop: Desktop, key: Key) -> Result(Nil, Error) {
  perform(desktop, [KeyUp(key.keysym(key))])
}

// --- Clipboard -------------------------------------------------------------

/// Puts `text` on the remote clipboard. RFB carries Latin-1 only; other
/// characters arrive as `?`.
pub fn set_clipboard(desktop: Desktop, text: String) -> Result(Nil, Error) {
  call(desktop, session.WriteClipboard(text, _))
}

/// The clipboard text the server last announced, or what this client last
/// set; `None` before either happened. Servers announce clipboard changes
/// on their own; this does not ask.
pub fn clipboard(desktop: Desktop) -> Result(Option(String), Error) {
  call(desktop, session.ReadClipboard)
}

// --- Desktop size ----------------------------------------------------------

/// Asks the server to change the desktop size. Servers without the
/// ExtendedDesktopSize extension answer `NotSupported`. A resize under way is
/// answered first: until then, or for five seconds after its caller's timeout,
/// another one gets `ResizeRefused`. A resize also waits for a screenshot under
/// way.
pub fn resize(desktop: Desktop, width: Int, height: Int) -> Result(Nil, Error) {
  call(desktop, session.Resize(width, height, desktop.timeout, _))
}

// --- Events ----------------------------------------------------------------

/// Sends the connection's events to `subscriber` until it unsubscribes or
/// its process exits. A process that later takes over the subscriber's name
/// must subscribe again.
pub fn subscribe(
  desktop: Desktop,
  subscriber: Subject(Event),
) -> Result(Nil, Error) {
  call(desktop, session.Subscribe(subscriber, _))
}

/// Stops sending events to `subscriber`. Does nothing when the connection
/// is not running.
pub fn unsubscribe(desktop: Desktop, subscriber: Subject(Event)) -> Nil {
  let _ = native.try_send(desktop.subject, session.Unsubscribe(subscriber))
  Nil
}

// --- Plumbing --------------------------------------------------------------

fn perform(desktop: Desktop, steps: List(session.Step)) -> Result(Nil, Error) {
  call(desktop, session.Perform(steps, _))
}

/// Sends a request and waits for its reply, the connection's exit or the
/// timeout, whichever comes first; it never crashes the caller.
fn call(
  desktop: Desktop,
  make: fn(Subject(Result(a, Error))) -> session.Message,
) -> Result(a, Error) {
  case process.subject_owner(desktop.subject) {
    Error(Nil) -> Error(error.Disconnected("the connection is not running"))
    Ok(pid) -> {
      let reply = process.new_subject()
      let monitor = process.monitor(pid)
      // To the process monitored, so that its end is the call's end.
      native.send_to(pid, desktop.subject, make(reply))
      let selector =
        process.new_selector()
        |> process.select(reply)
        |> process.select_specific_monitor(monitor, fn(_) {
          Error(error.Disconnected("the connection is closed"))
        })
      let result = case process.selector_receive(selector, desktop.timeout) {
        Ok(result) -> result
        Error(Nil) -> Error(error.Timeout)
      }
      process.demonitor_process(monitor)
      result
    }
  }
}
