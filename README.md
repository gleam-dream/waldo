# waldo

Upgrading from 0.1? Read the [migration guide](https://github.com/gleam-dream/waldo/blob/main/docs/MIGRATION.md) first.

Control a remote desktop over VNC from Gleam on the BEAM: take screenshots,
move and click the pointer, type, press key chords, share the clipboard and
resize the desktop. A waldo is a remote manipulator, hands that work where
you are not.

```sh
gleam add waldo
```

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/usage/tour.gleam#tour -->
```gleam
import gleam/result
import waldo
import waldo/config.{type Config}
import waldo/error.{type Error}
import waldo/image

/// Clicks into a window, types a line, waits for the screen to draw nothing
/// for 300 ms (or 5 s to pass) and returns the screen as a PNG. The connection is closed whether
/// or not the steps succeed.
pub fn tour(config: Config) -> Result(BitArray, Error) {
  use desktop <- result.try(waldo.connect(config))
  let outcome = {
    use _ <- result.try(waldo.click(desktop, 120, 100))
    use _ <- result.try(waldo.type_text(desktop, "echo hello\n"))
    use _ <- result.try(waldo.press(desktop, "ctrl+l"))
    use _ <- result.try(waldo.wait_until_still(desktop, 300, 5000))
    use screen <- result.try(waldo.screenshot(desktop))
    Ok(image.to_png(screen))
  }
  waldo.close(desktop)
  outcome
}
```

<!-- prettier-ignore-end -->

## What it does

| Area      | Operations                                                                                           |
| --------- | ---------------------------------------------------------------------------------------------------- |
| Look      | `screenshot` (RGBA `Image`), `image.to_png`, `image.crop`, `image.pixel`, `info`                     |
| Settle    | `wait_until_still`: the screen drew nothing for a quiet period, or `KeptChanging` at the limit       |
| Pointer   | `move`, `click`, `double_click`, `right_click`, `click_with`, `drag`, `scroll`, hold/release buttons |
| Keyboard  | `type_text` (Unicode text), `press("ctrl+shift+t")`, `press_keys`, `key_down`, `key_up`              |
| Clipboard | `set_clipboard`, `clipboard`, and `ClipboardChanged` events                                          |
| Desktop   | `resize` (servers with ExtendedDesktopSize), `Resized` and `Renamed` events, `Bell`                  |

Every operation but `close` and `unsubscribe` returns a `Result` with a typed
`waldo/error.Error`, and none crashes the caller. Each waits at most 10
seconds, or the timeout set by `with_timeout` (`wait_until_still`: its own limit
plus that). `connect` has a limit of its own, `Config.connect_timeout`.

### Screenshots for a model

`screenshot` answers plain 8-bit RGBA, row-major with no padding, so any
image library can shrink it to the size a model expects; waldo does not
resample. libvips (the `image` and `vix` Hex packages) reads it with
`Vix.Vips.Image.new_from_binary(pixels, width, height, 4, :VIPS_FORMAT_UCHAR)`.
A point on the shrunk copy maps back to the screen by the ratio of the two
sizes. Call `wait_until_still` between an action and the screenshot so the
picture is less likely to catch the action half drawn. `Still` means only
that nothing was drawn for the quiet period, and `KeptChanging` means the
limit passed first; either way the screenshot that follows is current.

## Logging in

`config.new(host)` targets port 5900 with no credentials. Set `credentials`
to `Password(..)` for VNC passwords or `Account(username:, password:)` for
macOS Screen Sharing and VeNCrypt Plain. waldo picks the best login the
server offers for those credentials:

| Security type        | Servers                   | Credentials     |
| -------------------- | ------------------------- | --------------- |
| None                 | any                       | `NoCredentials` |
| VNC password         | TigerVNC, x11vnc, QEMU, … | `Password`      |
| VeNCrypt TLS / X.509 | TigerVNC, wayvnc, QEMU    | any             |
| Apple Remote Desktop | macOS Screen Sharing      | `Account`       |

`encryption` is `Opportunistic` by default: TLS when offered, without
checking the server. `Required(SystemCertificates)` or
`Required(CaCertificateFile(path))` insists on a verified X.509 server;
`Required(Unverified)` accepts anonymous TLS; `Disabled` never uses TLS.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/usage/login.gleam#login -->
```gleam
import waldo/config.{
  type Config, Account, CaCertificateFile, Config, Password, Required,
}

/// TigerVNC, x11vnc or QEMU with a VNC password, TLS when offered.
pub fn vnc_password(host: String, password: String) -> Config {
  Config(..config.new(host), credentials: Password(password))
}

/// macOS Screen Sharing logs in with a user account.
pub fn screen_sharing(host: String, user: String, password: String) -> Config {
  Config(..config.new(host), credentials: Account(username: user, password:))
}

/// A VeNCrypt server whose certificate a private authority signed; anything
/// else is refused.
pub fn verified(host: String, password: String, ca_file: String) -> Config {
  Config(
    ..config.new(host),
    credentials: Password(password),
    encryption: Required(CaCertificateFile(ca_file)),
  )
}
```

<!-- prettier-ignore-end -->

## Connections and supervision

`connect` starts one process per connection, tied to the caller: it closes
when the caller exits or the connection drops. For a long-lived connection,
put it in a supervision tree; it reconnects by itself with backoff:

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/usage/supervised.gleam#supervised -->
```gleam
import gleam/erlang/process
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import waldo
import waldo/config.{type Config}
import waldo/event.{type Event}

/// Starts a supervisor holding one connection and returns its handle, which
/// keeps working across reconnects. `events` receives what the connection
/// reports, `Disconnected` and `Reconnected` included.
pub fn start(
  config: Config,
  events: process.Subject(Event),
) -> Result(waldo.Desktop, actor.StartError) {
  let name = process.new_name("desktop")
  let started =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(waldo.supervised(config, name))
    |> supervisor.start
  case started {
    Error(error) -> Error(error)
    Ok(_) -> {
      let desktop = waldo.named(name)
      let _ = waldo.subscribe(desktop, events)
      Ok(desktop)
    }
  }
}
```

<!-- prettier-ignore-end -->

Every example in this README is compiled from `examples/usage`. CI runs the
tour, the VNC password login and the supervised connection against real VNC
servers; the macOS and certificate-checked logins are compiled and unit-tested
only.

## Scope

waldo is a client library, not an agent: it has no MCP server, tool schemas
or telemetry. Those compose on top of it. It targets Erlang only. See
`docs/design/design-layer.pdf` for the design and `docs/adr/` for the
decisions behind it.
