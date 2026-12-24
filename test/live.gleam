//// Behaviour against real VNC servers in Docker, started by `dev/live`.
//// Run with `sh dev/live`; each check crashes the run when it fails.

import gleam/bit_array
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/otp/static_supervisor as supervisor
import gleam/string
import waldo
import waldo/config.{
  type Config, CaCertificateFile, Config, Disabled, NoCredentials, Password,
  Required, SystemCertificates, Unverified,
}
import waldo/error
import waldo/event
import waldo/image
import waldo/internal/native
import waldo/key

@external(erlang, "live_ffi", "sh")
fn sh(command: String) -> String

@external(erlang, "live_ffi", "write_file")
fn write_file(path: String, data: BitArray) -> Nil

/// A port that leads to `port` with `delay` ms each way. Once, right after
/// the third update that holds only the desktop size, it holds back what
/// follows for `stall` ms, as a lost packet does, and then calls `stalled`.
@external(erlang, "live_ffi", "slow_network")
fn slow_network(port: Int, delay: Int, stall: Int, stalled: fn() -> Nil) -> Int

fn server(port: Int) -> Config {
  Config(..config.new("127.0.0.1"), port:)
}

fn exec(container: String, command: String) -> String {
  sh("docker exec -e DISPLAY=:1 " <> container <> " sh -c '" <> command <> "'")
  |> string.trim
}

/// Polls `check` every 100 ms for up to five seconds.
fn eventually(label: String, check: fn() -> Bool) -> Nil {
  eventually_loop(label, check, 50)
}

fn eventually_loop(label: String, check: fn() -> Bool, tries: Int) -> Nil {
  case check(), tries {
    True, _ -> Nil
    False, 0 -> panic as { "never happened: " <> label }
    False, _ -> {
      process.sleep(100)
      eventually_loop(label, check, tries - 1)
    }
  }
}

/// The first event matching `wanted` within `timeout` ms, skipping others.
fn await_event(
  events: process.Subject(event.Event),
  wanted: fn(event.Event) -> Bool,
  timeout: Int,
) -> event.Event {
  case process.receive(events, timeout) {
    Ok(received) ->
      case wanted(received) {
        True -> received
        False -> await_event(events, wanted, timeout)
      }
    Error(Nil) -> panic as "the expected event never arrived"
  }
}

fn is_disconnected(received: event.Event) -> Bool {
  case received {
    event.Disconnected(_) -> True
    _ -> False
  }
}

fn is_reconnected(received: event.Event) -> Bool {
  received == event.Reconnected
}

fn step(label: String) -> Nil {
  io.println("live: " <> label)
}

pub fn main() -> Nil {
  logins()
  screenshots()
  keyboard()
  stillness()
  pointer()
  clipboard()
  resizing()
  late_pixels()
  events_and_drops()
  owner_exit()
  supervised_reconnect()
  io.println("live: all checks passed")
}

fn logins() -> Nil {
  step("security types: None, VNC password, anonymous TLS, X.509, x11vnc")
  let cases = [
    #(15_900, NoCredentials),
    #(15_901, Password("secret")),
    #(15_902, Password("secret")),
    #(15_903, Password("secret")),
    #(15_904, NoCredentials),
  ]
  cases
  |> list.each(fn(entry) {
    let assert Ok(desktop) =
      waldo.connect(Config(..server(entry.0), credentials: entry.1))
    let assert Ok(info) = waldo.info(desktop)
    assert info.width == 800 && info.height == 600
    waldo.close(desktop)
  })

  step("wrong password is refused")
  let assert Error(error.AuthenticationFailed(_)) =
    waldo.connect(Config(..server(15_901), credentials: Password("wrong")))

  step("no credentials where a password is needed")
  let assert Error(error.NoAcceptableSecurity([2])) =
    waldo.connect(server(15_901))

  step("required verified TLS refuses a self-signed certificate")
  let assert Error(error.ConnectionFailed("TLS: " <> _)) =
    waldo.connect(
      Config(
        ..server(15_903),
        credentials: Password("secret"),
        encryption: Required(SystemCertificates),
      ),
    )

  step("required TLS accepts the server's own certificate authority")
  let pem = exec("waldo-x509vnc", "cat /tmp/ca.pem")
  write_file("build/waldo-ca.pem", <<pem:utf8, "\n":utf8>>)
  let assert Ok(desktop) =
    waldo.connect(
      Config(
        ..server(15_903),
        host: "localhost",
        credentials: Password("secret"),
        encryption: Required(CaCertificateFile("build/waldo-ca.pem")),
      ),
    )
  waldo.close(desktop)

  step("required unverified TLS takes anonymous TLS")
  let assert Ok(desktop) =
    waldo.connect(
      Config(
        ..server(15_902),
        credentials: Password("secret"),
        encryption: Required(Unverified),
      ),
    )
  waldo.close(desktop)

  step("disabled TLS refuses a TLS-only server")
  let assert Error(error.NoAcceptableSecurity([19])) =
    waldo.connect(
      Config(
        ..server(15_902),
        credentials: Password("secret"),
        encryption: Disabled,
      ),
    )

  step("nothing listening")
  let assert Error(error.ConnectionFailed(_)) = waldo.connect(server(15_999))
  Nil
}

fn screenshots() -> Nil {
  step("screenshots show the xterm on both servers")
  [15_900, 15_904]
  |> list.each(fn(port) {
    let assert Ok(desktop) = waldo.connect(server(port))
    let assert Ok(shot) = waldo.screenshot(desktop)
    assert shot.width == 800 && shot.height == 600
    // The xterm's white background at its centre; black desktop outside.
    assert image.pixel(shot, 200, 150) == Ok(#(255, 255, 255))
    assert image.pixel(shot, 700, 500) == Ok(#(0, 0, 0))
    let png = image.to_png(shot)
    write_file("build/waldo-" <> string.inspect(port) <> ".png", png)
    // Consecutive screenshots stay consistent.
    let assert Ok(again) = waldo.screenshot(desktop)
    assert again.pixels == shot.pixels
    waldo.close(desktop)
  })
}

fn keyboard() -> Nil {
  step("typing symbols, upper case and Enter into the xterm")
  let assert Ok(desktop) = waldo.connect(server(15_900))
  let assert Ok(Nil) = waldo.click(desktop, 200, 150)
  let assert Ok(Nil) =
    waldo.type_text(desktop, "echo Waldo-$((6*7)) > /tmp/typed\n")
  eventually("typed file", fn() {
    exec("waldo-none", "cat /tmp/typed 2>/dev/null") == "Waldo-42"
  })

  step("chords: ctrl+u clears the line")
  let assert Ok(Nil) = waldo.type_text(desktop, "echo one")
  let assert Ok(Nil) = waldo.press(desktop, "ctrl+u")
  let assert Ok(Nil) = waldo.type_text(desktop, "echo two > /tmp/chord")
  let assert Ok(Nil) = waldo.press(desktop, "Enter")
  eventually("chord file", fn() {
    exec("waldo-none", "cat /tmp/chord 2>/dev/null") == "two"
  })

  step("an unknown chord sends nothing")
  let assert Error(error.InvalidChord(key.UnknownKey("nope"))) =
    waldo.press(desktop, "ctrl+nope")

  step("a screenshot after typing is answered")
  let assert Ok(Nil) = waldo.type_text(desktop, "clear\n")
  let assert Ok(_) = waldo.screenshot(desktop)
  waldo.close(desktop)
}

/// Runs `work` and answers its result with the milliseconds it took.
fn timed(work: fn() -> a) -> #(a, Int) {
  let start = native.monotonic_ms()
  let result = work()
  #(result, native.monotonic_ms() - start)
}

fn stillness() -> Nil {
  step("an idle screen is still, and a screenshot right after is prompt")
  [15_900, 15_904]
  |> list.each(fn(port) {
    let assert Ok(desktop) = waldo.connect(server(port))
    let #(still, took) =
      timed(fn() { waldo.wait_until_still(desktop, 300, 5000) })
    assert still == Ok(waldo.Still)
    assert took >= 300 && took < 2000
    // The wait's incremental request is still held by the server.
    let #(shot, took) = timed(fn() { waldo.screenshot(desktop) })
    let assert Ok(shot) = shot
    assert took < 1000
    assert image.pixel(shot, 200, 150) == Ok(#(255, 255, 255))
    waldo.close(desktop)
  })

  step("a wait after typing ends once the output stops drawing")
  let assert Ok(desktop) = waldo.connect(server(15_900))
  let assert Ok(Nil) = waldo.click(desktop, 200, 150)
  let assert Ok(Nil) = waldo.type_text(desktop, "seq 1 200\n")
  let #(still, took) =
    timed(fn() { waldo.wait_until_still(desktop, 300, 5000) })
  assert still == Ok(waldo.Still)
  assert took >= 300 && took < 5000
  let assert Ok(Nil) = waldo.type_text(desktop, "clear\n")
  let assert Ok(waldo.Still) = waldo.wait_until_still(desktop, 300, 5000)

  step("a screen that keeps changing is reported at the limit")
  exec(
    "waldo-none",
    "rm -f /tmp/stop-ticking; (xterm -geometry 20x2+400+420 -e sh -c \"while [ ! -e /tmp/stop-ticking ]; do date +%s%N; sleep 0.05; done\" >/dev/null 2>&1 &)",
  )
  process.sleep(1000)
  let #(still, took) =
    timed(fn() { waldo.wait_until_still(desktop, 300, 1500) })
  assert still == Ok(waldo.KeptChanging)
  assert took >= 1500 && took < 3000
  exec("waldo-none", "touch /tmp/stop-ticking")
  let assert Ok(waldo.Still) = waldo.wait_until_still(desktop, 300, 5000)
  let assert Ok(_) = waldo.screenshot(desktop)
  waldo.close(desktop)
}

fn pointer() -> Nil {
  step("pointer moves and clamps to the screen")
  let assert Ok(desktop) = waldo.connect(server(15_900))
  let assert Ok(Nil) = waldo.move(desktop, 321, 222)
  eventually("pointer at 321,222", fn() {
    string.starts_with(
      exec("waldo-none", "xdotool getmouselocation"),
      "x:321 y:222",
    )
  })
  let assert Ok(Nil) = waldo.move(desktop, 5000, -20)
  eventually("pointer clamped", fn() {
    string.starts_with(
      exec("waldo-none", "xdotool getmouselocation"),
      "x:799 y:0",
    )
  })

  step("drag, scroll, double click and a held middle button are accepted")
  let assert Ok(Nil) = waldo.drag(desktop, #(10, 10), #(100, 80))
  let assert Ok(Nil) = waldo.scroll(desktop, 100, 100, waldo.ScrollDown, 3)
  let assert Ok(Nil) = waldo.double_click(desktop, 100, 100)
  let assert Ok(Nil) = waldo.press_button(desktop, waldo.MiddleButton)
  let assert Ok(Nil) = waldo.release_button(desktop, waldo.MiddleButton)
  eventually("pointer after drag sequence", fn() {
    string.starts_with(
      exec("waldo-none", "xdotool getmouselocation"),
      "x:100 y:100",
    )
  })
  waldo.close(desktop)
}

fn clipboard() -> Nil {
  step("clipboard from client to server")
  let assert Ok(desktop) = waldo.connect(server(15_900))
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let assert Ok(Nil) = waldo.set_clipboard(desktop, "from waldo")
  eventually("server clipboard", fn() {
    exec("waldo-none", "xclip -o -selection clipboard 2>/dev/null")
    == "from waldo"
  })
  let assert Ok(Some("from waldo")) = waldo.clipboard(desktop)

  step("clipboard from server to client")
  let _ =
    exec(
      "waldo-none",
      "printf \"from server\" | xclip -selection clipboard -loops 1 >/dev/null 2>&1 &",
    )
  // The server may first announce an older xterm selection.
  await_event(
    events,
    fn(e) { e == event.ClipboardChanged("from server") },
    5000,
  )
  let assert Ok(Some("from server")) = waldo.clipboard(desktop)
  waldo.close(desktop)
}

fn resizing() -> Nil {
  step("resizing a TigerVNC desktop")
  let assert Ok(desktop) = waldo.connect(server(15_900))
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let assert Ok(Nil) = waldo.resize(desktop, 1024, 768)
  await_event(events, fn(e) { e == event.Resized(1024, 768) }, 5000)
  let assert Ok(shot) = waldo.screenshot(desktop)
  assert shot.width == 1024 && shot.height == 768
  let assert Ok(Nil) = waldo.resize(desktop, 800, 600)
  let assert Ok(info) = waldo.info(desktop)
  assert info.width == 800
  waldo.close(desktop)
}

/// x11vnc is the server that shows the defect: it answers a leftover request
/// just before it reads the next one. TigerVNC passes without the rule too.
fn late_pixels() -> Nil {
  use #(container, port) <- list.each([
    #("waldo-none", 15_900),
    #("waldo-x11vnc", 15_904),
  ])
  step(
    "every screenshot over a slow network shows the last move: " <> container,
  )
  // The server always has a change to send for a request it still holds.
  let _ =
    exec(
      container,
      "timeout 30 xterm -geometry 40x4+0+0 -e sh -c \"while sleep 0.1; do date +%N; done\" >/dev/null 2>&1 &",
    )
  let stalled = process.new_subject()
  let slow = slow_network(port, 60, 150, fn() { process.send(stalled, Nil) })
  let assert Ok(desktop) = waldo.connect(server(slow))
  list.repeat(Nil, 30)
  |> list.index_map(fn(_, i) {
    let x = 520 + i * 37 % 250
    let y = 330 + i * 53 % 240
    let assert Ok(_) = waldo.screenshot(desktop)
    let assert Ok(Nil) = waldo.move(desktop, x, y)
    let assert Ok(shot) = waldo.screenshot(desktop)
    // The server draws the pointer on the black desktop.
    let assert Ok(around) = image.crop(shot, x - 5, y - 5, 11, 11)
    assert around.pixels
      != bit_array.concat(list.repeat(<<0, 0, 0, 255>>, 11 * 11))
  })
  // Without the pause the check would show nothing.
  assert process.receive(stalled, 0) == Ok(Nil)
    as "the network never stalled: fewer than three size announcements arrived alone and in one piece"
  waldo.close(desktop)
}

fn events_and_drops() -> Nil {
  step("bell")
  let assert Ok(desktop) = waldo.connect(server(15_900))
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let assert Ok(Nil) = waldo.click(desktop, 200, 150)
  let assert Ok(Nil) = waldo.type_text(desktop, "printf \"\\a\"\n")
  await_event(events, fn(e) { e == event.Bell }, 5000)

  step("close ends the connection; closing twice is harmless")
  waldo.close(desktop)
  let assert event.Disconnected(_) = await_event(events, is_disconnected, 1000)
  let assert Error(error.Disconnected(_)) = waldo.screenshot(desktop)
  waldo.close(desktop)

  step("a server drop reaches subscribers and callers")
  let assert Ok(desktop) = waldo.connect(server(15_905))
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let _ = sh("docker kill waldo-drop")
  let assert event.Disconnected(_) = await_event(events, is_disconnected, 5000)
  let assert Error(error.Disconnected(_)) = waldo.info(desktop)
  Nil
}

fn owner_exit() -> Nil {
  step("a connection closes when its owner exits")
  let handles = process.new_subject()
  process.spawn_unlinked(fn() {
    let assert Ok(desktop) = waldo.connect(server(15_900))
    process.send(handles, desktop)
  })
  let assert Ok(desktop) = process.receive(handles, 5000)
  eventually("orphaned connection closed", fn() {
    case waldo.info(desktop) {
      Error(error.Disconnected(_)) -> True
      _ -> False
    }
  })
}

fn supervised_reconnect() -> Nil {
  step("a supervised connection reconnects after the server returns")
  let _ = sh("docker start waldo-drop")
  process.sleep(1500)
  let name = process.new_name("waldo_live")
  let assert Ok(_) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(waldo.supervised(server(15_905), name))
    |> supervisor.start
  let desktop = waldo.named(name)
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let assert Ok(_) = waldo.screenshot(desktop)
  let _ = sh("docker restart -t 0 waldo-drop")
  let assert event.Disconnected(_) = await_event(events, is_disconnected, 5000)
  let assert event.Reconnected = await_event(events, is_reconnected, 15_000)
  let assert Ok(shot) = waldo.screenshot(desktop)
  assert shot.width == 800

  step("a supervised connection survives a long outage")
  let _ = sh("docker stop -t 0 waldo-drop")
  let assert event.Disconnected(_) = await_event(events, is_disconnected, 5000)
  process.sleep(3000)
  let assert Error(error.Disconnected("reconnecting after: " <> _)) =
    waldo.info(desktop)
  let _ = sh("docker start waldo-drop")
  let assert event.Reconnected = await_event(events, is_reconnected, 20_000)
  let assert Ok(_) = waldo.info(desktop)
  waldo.close(desktop)
}
