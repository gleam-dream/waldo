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
- One limit, the connect timeout, covers connecting, TLS and every wait for the server's bytes during a login, and running out of it is always a `Timeout`. A send has no limit of its own.
- A failed login closes the socket before returning.
- One process at a time reads or writes the socket: the login process of a supervised connection until it hands the socket over, then the connection, which alone uses the zlib streams.
- While a supervised connection logs in again, a call answers `Disconnected` at once and a close ends the login and its socket. A login process that dies counts as a failed login.
- At most one full request is outstanding. Captures that arrive meanwhile are served by the next one, never by the one already sent.
- Pixels count for a full request only after its marker, and it is answered once they cover the whole screen.
- When half of the time that a capture had left at the sending of its request has passed without a marker, and the whole screen was painted meanwhile, that picture is the answer. The connection then expects no marker until one arrives again. If the marker was only late, that picture can be old, and the next one too.
- A full request whose callers have all timed out is given up once the server has read it. An unread one stays, and later captures and resizes wait behind it until its marker or the whole screen arrives, or the connection ends.
- Update requests and resizes go out only between updates, and only while someone waits for them.
- A capture never waits on a request sent for a still-screen wait: it sends its own full request.
- A resize waits for the full request that is outstanding. A capture waits for the resize, at most for the resize's own timeout. A resize whose caller has timed out is not sent. The caller makes the deadline, so the time before the connection reads the call counts.
- A wait for a still screen answers by its limit, whether or not the server sends anything. It never answers that the screen is still while an update is half read or a full request is outstanding.
- On a drop every waiting caller is answered, once, before the session state is discarded. What arrived before a bad message still counts.
- A subscriber is forgotten when its process exits; a process that takes over its name must subscribe again.
- A supervised connection never stops on a drop or a failed login; it retries with backoff capped at 30 s.

Side effects:

- Opens, writes and upgrades the socket; one timer for what is due next and one for reconnects.

Verification: Unit tests for the choice of security and the exit of a named subscriber. Scripted servers for each login, the connect timeout during TCP and TLS, which update answers a screenshot, resizes and reconnects. The live suite: None, VNC password, anonymous and X.509 TLS logins, wrong credentials, TLS policy, drops, owner exit, supervised reconnect through a restart and a long outage, screenshots over a slow network that stalls once, and a still-screen wait on an idle screen, after a change and on a screen that keeps changing.

Source: [docs/design/design.typ#unit-connection](../../../docs/design/design.typ#unit-connection)

Full unit: `nix run .#design-gate-context -- docs/design --unit connection`

<!-- prettier-ignore-end -->
<!-- design-units:end -->
