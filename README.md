# waldo

Control a remote desktop over VNC from Gleam on the BEAM: take screenshots,
move and click the pointer, type, press key chords, share the clipboard and
resize the desktop. A waldo is a remote manipulator, hands that work where
you are not.

```sh
gleam add waldo
```

```gleam
import gleam/erlang/process
import waldo
import waldo/config.{Config, Password}
import waldo/image

pub fn main() {
  let config =
    Config(..config.new("10.0.0.5"), credentials: Password("secret"))
  let assert Ok(desktop) = waldo.connect(config)

  let assert Ok(screen) = waldo.screenshot(desktop)
  let _png = image.to_png(screen)

  let assert Ok(Nil) = waldo.click(desktop, 120, 300)
  let assert Ok(Nil) = waldo.type_text(desktop, "hello\n")
  let assert Ok(Nil) = waldo.press(desktop, "ctrl+s")

  waldo.close(desktop)
}
```

## What it does

| Area      | Operations                                                                                           |
| --------- | ---------------------------------------------------------------------------------------------------- |
| Look      | `screenshot` (RGBA `Image`), `image.to_png`, `image.crop`, `image.pixel`, `info`                     |
| Pointer   | `move`, `click`, `double_click`, `right_click`, `click_with`, `drag`, `scroll`, hold/release buttons |
| Keyboard  | `type_text` (any Unicode text), `press("ctrl+shift+t")`, `press_keys`, `key_down`, `key_up`          |
| Clipboard | `set_clipboard`, `clipboard`, and `ClipboardChanged` events                                          |
| Desktop   | `resize` (servers with ExtendedDesktopSize), `Resized` and `Renamed` events, `Bell`                  |

Every operation returns a `Result` with a typed `waldo/error.Error` and waits
at most the configured timeout. None of them crashes the caller.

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

## Connections and supervision

`connect` starts one process per connection, tied to the caller: it closes
when the caller exits or the connection drops. For a long-lived connection,
put it in a supervision tree; it reconnects by itself with backoff:

```gleam
import gleam/erlang/process
import gleam/otp/static_supervisor as supervisor

let name = process.new_name("desk")
let assert Ok(_) =
  supervisor.new(supervisor.OneForOne)
  |> supervisor.add(waldo.supervised(config, name))
  |> supervisor.start
let desktop = waldo.named(name, 10_000)
```

Subscribe to `waldo/event` events with `waldo.subscribe(desktop, subject)`.

## Scope

waldo is a client library, not an agent: it has no MCP server, tool schemas
or telemetry. Those compose on top of it. It targets Erlang only. See
`docs/design/design-layer.pdf` for the design and `docs/adr/` for the
decisions behind it.
