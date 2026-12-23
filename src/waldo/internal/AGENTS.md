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
- A capture never waits on a request sent for a still-screen wait: it sends its own full request as soon as no update is under way. It waits at most 5 s for the answer to a resize.
- Pixels count for a full request only after its Marker, or, from a server without one, from the next update on. A request that makes no progress for 5 s is given up and asked again.
- One function decides after every event what to ask for, what to give up and when to look again. Nothing else sends a request.
- A resize whose caller has gone stays owed for up to 5 s; a new one is refused meanwhile, so that a late answer reaches nobody else.
- A wait for a still screen answers by its limit, whether or not the server sends anything, and never `Still` while a full request is unanswered.
- A send waits until the server has taken the earlier bytes, and reads what comes meanwhile, up to 64 MB, to be handled after the wait. Joining the parts then takes as much again, so a connection can hold about 128 MB for a moment. When no byte is seen to move either way for as long as the connect timeout, the session ends as a drop. Bytes taken show only in steps, of about 1 MB on Linux, so a slow but healthy reader, below about 100 kB a second with the default limit, can be dropped too.
- Once a close has been asked for or the owner has exited, only bytes the server takes prolong such a wait, never what it sends.
- On a drop every waiting caller is answered before the session state is discarded.
- A subscriber is forgotten when its process exits; a process that takes over its name must subscribe again.
- A supervised connection never stops on a drop or a failed login; it retries with backoff capped at 30 s.

Side effects:

- Opens, writes and upgrades the socket; one timer for what is due next and one for reconnects.

Verification: Unit tests for the choice of security and the exit of a named subscriber. Scripted servers for each login, the connect timeout during TCP and TLS, which update answers a screenshot, resizes and reconnects. The live suite: None, VNC password, anonymous and X.509 TLS logins, wrong credentials, TLS policy, drops, owner exit, supervised reconnect through a restart and a long outage, and a still-screen wait on an idle screen, after a change and on a screen that keeps changing.

Source: [docs/design/design.typ#unit-connection](../../../docs/design/design.typ#unit-connection)

Full unit: `nix run .#design-gate-context -- docs/design --unit connection`

<!-- prettier-ignore-end -->
<!-- design-units:end -->
