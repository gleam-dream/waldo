<!-- design-units:begin -->
<!-- Generated from the design layer by design-units. Do not edit between these markers: change the unit in its Typst source and regenerate. -->
<!-- prettier-ignore-start -->

## Design unit: Public API

Overview: What callers import: `waldo` for connections and operations, `waldo/config` for how to reach and log in, `waldo/key` for keys and chords, `waldo/image` for screenshots and PNG, `waldo/event` and `waldo/error`; and the native shim the internals bind to.

Interface:

- Connect owned, or describe a supervised child by name.
- Screenshot; move, click, double and right click, drag, scroll, press and release buttons.
- Wait until the screen is still, up to a limit.
- Type text, press chords, hold and release keys.
- Read and write the clipboard; resize the desktop; describe it.
- Subscribe to bell, clipboard, size, name, disconnect and reconnect events.

Invariants:

- Every operation returns within the handle's timeout; `wait_until_still` within its own limit plus that timeout.
- An unparseable chord returns `InvalidChord` and sends nothing.
- A text with a control character that has no key returns `CannotType` and sends nothing. Any other character is sent, and a line end, also one of two characters, is one Enter. A server may ignore a character it has no key for, which waldo cannot know.
- Two keys are equal exactly when the server receives the same number, and a number outside the keysym ranges cannot become a key.
- A screen that keeps changing past the limit is an answer (`KeptChanging`), not an error.
- The native shim (`waldo_ffi.erl`) binds sockets, TLS, zlib, crypto and a send to a registered name, and decides no protocol behaviour.
- A name released just before a send never crashes the sender: a call answers `Disconnected`, and an event is dropped.

Side effects:

- Messages to the connection process only.

Verification: Unit tests for keys and images; the live suite works real servers through this interface. The README's examples are compiled from `examples/usage`, which `dev/live` runs against the same servers, so a public signature change breaks the build before it breaks a reader.

Source: [docs/design/design.typ#unit-api](../docs/design/design.typ#unit-api)

Full unit: `nix run .#design-gate-context -- docs/design --unit api`

<!-- prettier-ignore-end -->
<!-- design-units:end -->
