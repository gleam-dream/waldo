<!-- design-units:begin -->
<!-- Generated from the design layer by design-units. Do not edit between these markers: change the unit in its Typst source and regenerate. -->
<!-- prettier-ignore-start -->

## Design unit: Connection and login

Overview: The actor that owns one session, and the handshake it runs: version, security type, authentication, TLS upgrade, ServerInit, then the client's pixel format and encodings. Once logged in it reads server messages as they arrive, keeps the framebuffer current, serves requests in order and decides what happens when the session ends.

Interface:

- Log in for a configuration, answering the session or a typed error; choose security types and VeNCrypt subtypes.
- Serve captures, input batches, clipboard, describe and resize requests, and waits for a still screen.
- Add and remove event subscribers, monitoring each.
- Close on request, on its owner's exit, or on a drop.

Invariants:

- `Required` encryption accepts only VeNCrypt TLS subtypes, and anonymous TLS only when verification is `Unverified`.
- One limit, the connect timeout, covers the whole login, TLS included, and running out of it is always a `Timeout`.
- A failed login closes the socket before returning.
- One process at a time reads or writes the socket: the login process of a supervised connection until it hands the socket over, then the connection, which alone uses the zlib streams.
- While a supervised connection logs in again, a call answers `Disconnected` at once and a close ends the login and its socket. A login process that dies counts as a failed login.
- Captures that arrive while a request is in flight are served by the next request, never by the one already sent.
- A capture never waits on a request sent for a still-screen wait: it sends its own full request at once.
- A full request is answered once as many pixels as the screen has were painted by updates that began after it (ADR-0006 ). The next full request is sent only then. If the screen changes size first, the part of the area still on the screen is awaited anew, and a screen that grew is asked for again after that.
- A wait for a still screen answers by its limit, whether or not the server sends anything.
- On a drop every waiting caller is answered before the session state is discarded.
- A subscriber is forgotten when its process exits; a process that takes over its name must subscribe again.
- A supervised connection never stops on a drop or a failed login; it retries with backoff capped at 30 s.

Side effects:

- Opens, writes and upgrades the socket; timers for retries and reconnects.

Verification: Unit tests for the choice of security and the exit of a named subscriber. Scripted servers for each login, the connect timeout during TCP and TLS, which update answers a screenshot, resizes and reconnects. The live suite: None, VNC password, anonymous and X.509 TLS logins, wrong credentials, TLS policy, drops, owner exit, supervised reconnect through a restart and a long outage, and a still-screen wait on an idle screen, after a change and on a screen that keeps changing.

Source: [docs/design/design.typ#unit-connection](../../../docs/design/design.typ#unit-connection)

Full unit: `nix run .#design-gate-context -- docs/design --unit connection`

<!-- prettier-ignore-end -->
<!-- design-units:end -->
