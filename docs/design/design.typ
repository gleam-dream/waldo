#import ".render/designlib.typ": *

#let title = [waldo: control a remote desktop over VNC]
#let accent = "teal"
#let context_command = "nix run .#design-gate-context --"

#let body = [
  waldo lets a BEAM program look at a remote desktop and work it: take a
  screenshot, move and click the pointer, type, press key chords and share
  the clipboard, over the VNC protocol (RFB, RFC 6143). It is meant to sit
  under software agents that operate a machine, but it holds no agent logic
  of its own.

  #section(title: "Foundation", lead: "A small, typed VNC client that a supervision tree can rely on.", body: [
    #goal(title: "Give a program eyes and hands on a remote desktop")[
      One call each to connect, see the whole screen, point, click, drag,
      scroll, type, press chords, read and write the clipboard and resize the
      desktop. Every call that can fail returns a typed result.
    ]
    #goal(title: "Log in to the servers people run")[
      TigerVNC, x11vnc, libvncserver-based servers, QEMU and macOS Screen
      Sharing: no authentication, the VNC password, Apple Remote Desktop
      accounts, and VeNCrypt with anonymous or X.509 TLS.
    ]
    #no-goal(title: "Agent tools, MCP and telemetry")[
      Tool schemas, model prompts, an MCP server and telemetry belong to the
      libraries that compose waldo, such as relay and sinal. waldo exposes the
      operations they need and nothing above them.
    ]
    #no-goal(title: "The JavaScript target")[
      waldo is a backend library: sockets, TLS, zlib and supervision come from
      Erlang/OTP. #adr(1) records why.
    ]
    #no-goal(title: "Lossy or bandwidth-tuned viewing")[
      Tight, JPEG, continuous updates and cursor shapes serve people watching
      a stream. A program needs exact pixels on demand, so waldo asks for the
      whole screen when it needs it and the server draws the cursor.
    ]
    #invariant(title: "A failed operation never crashes the caller", enforcement: "mechanism")[
      Every operation waits on its reply, the connection's exit and its
      timeout together, and returns `Timeout` or `Disconnected` instead of
      raising. A dropped connection never takes its caller down.
    ]
    #invariant(title: "A screenshot shows the screen after the caller's earlier input", enforcement: "mechanism")[
      Input and requests travel in order on one socket. A #term("term-screenshot")
      is answered once every area was painted after the server read its own
      full request, which the server shows with a #term("term-marker"). A
      server without that extension gives no such sign, and there and in two
      rare cases the picture can miss the latest input. #adr(6) lists them.
    ]
    #principle(title: "Choose the safest login the credentials allow")[
      The client picks among the server's offers by credentials and the
      encryption setting, preferring TLS, and fails with the offer rather than
      fall back to something the setting forbids.
    ]
  ])

  #section(title: "System at a glance", lead: "One process per session; protocol code is pure.", body: [
    #diagram(
      review-id: "connection-runtime",
      altitude: "L2",
      viewpoint: "runtime",
      title: "A caller works a remote desktop through one connection process",
      flow: "left-to-right",
      accent: accent,
      nodes: (
        (id: "caller", label: "Caller", sub: "agent, script or service", kind: "external-system"),
        (id: "api", label: "Public API", sub: "waldo, key, image", kind: "component"),
        (id: "connection", label: "Connection", sub: "one actor per session", kind: "component"),
        (id: "login", label: "Login", sub: "version, security, TLS", kind: "component"),
        (id: "protocol", label: "Protocol", sub: "wire, decoders, framebuffer", kind: "component"),
        (id: "server", label: "VNC server", sub: "RFB 3.3 to 3.8", kind: "external-system"),
      ),
      edges: (
        (from: "caller", to: "api", relation: "call", label: "operations"),
        (from: "api", to: "connection", relation: "call", label: "request and reply"),
        (from: "connection", to: "login", relation: "call", label: "connect and log in"),
        (from: "connection", to: "protocol", relation: "call", label: "encode and decode"),
        (from: "connection", to: "server", relation: "dataflow", label: "RFB over TCP or TLS"),
        (from: "connection", to: "caller", relation: "dataflow", label: "events"),
      ),
      caption: [The #term("term-connection") is the only process that touches
        the session state, and the socket once logged in. The caller holds a
        #term("term-desktop") and may share it between processes; requests are
        served one at a time in arrival order.],
    )
    #points(
      [An #term("term-owned") connection follows the process that opened it
        through a monitor, not a link: its owner's exit closes it, and its own
        end never kills the owner.],
      [A #term("term-supervised") connection keeps its process across drops
        and reconnects with backoff (#adr(2)). A process of its own runs each
        new login, so that calls are answered meanwhile (#adr(5)).],
      [Protocol parsing, decoding and the #term("term-framebuffer") are pure
        functions over bytes; only the connection and login perform I/O.],
    )
    #state-machine(
      title: "A supervised connection waits and retries where an owned one closes",
      accent: accent,
      states: ("connecting", "connected", "waiting", "closed"),
      initial: "connecting",
      accepting: ("closed",),
      transitions: (
        ("connecting", "connected", "logged in"),
        ("connecting", "waiting", "supervised: login fails"),
        ("connecting", "closed", "owned: login fails"),
        ("connected", "waiting", "supervised: drop"),
        ("connected", "closed", "close, or owned: drop or owner exit"),
        ("waiting", "connecting", "backoff ends"),
        ("waiting", "closed", "close"),
      ),
      caption: [While waiting, a supervised connection keeps its subscribers
        and the last clipboard text. It answers operations that need the
        server with `Disconnected` at once instead of holding them until the
        next login.],
    )
  ])

  #section(title: "End-to-end walkthrough", lead: "Connect, look, act, look again.", body: [
    *Connect.* `connect` starts the connection process, which opens TCP,
    agrees the protocol version, chooses a #term("term-security-type"),
    upgrades to TLS for VeNCrypt, logs in and reads the desktop size and name,
    all within the connect timeout. It sets a 32-bit true-colour pixel format,
    lists its encodings (ZRLE first) and asks for the whole screen.

    *Look.* `screenshot` asks for the whole screen (#adr(3)) and waits until all
    of it was painted after the server's #term("term-marker") (#adr(6)). Some servers
    answer a full request with a #term("term-pixel-less-update") only and send
    the pixels for the next one, so the connection keeps an incremental
    request out until the picture is complete. The reply is plain 8-bit RGBA, which `image.to_png` encodes
    and any image library takes as raw input: shrinking a screenshot to the
    size a model expects is that library's job, not waldo's. A caller maps a
    point on the shrunk copy back by the ratio of the two sizes.

    *Act.* Pointer and key operations become RFB events written to the socket
    in one batch. The connection tracks the pointer position and held buttons
    so that moves during a drag keep the button down. Typing sends each code
    point's keysym; a #term("term-chord") presses keys in order and releases
    them in reverse.

    *Settle.* `wait_until_still` answers once the screen is
    #term("term-still") for the quiet period, or reports that it kept
    changing until the limit. The connection keeps one incremental request
    outstanding while anyone waits, which the server holds until something
    changes, and times the gaps between rectangles with pixels (#adr(4)).

    #sequence(
      title: "A screenshot never waits behind a held request",
      accent: accent,
      participants: (
        (id: "caller", label: "Caller", shape: "participant"),
        (id: "connection", label: "Connection", shape: "control"),
        (id: "server", label: "VNC server", shape: "participant"),
      ),
      steps: (
        seq-msg("caller", "connection", "wait until still"),
        seq-msg("connection", "server", "incremental request"),
        seq-loop("while the screen changes", (
          seq-msg("server", "connection", "changed pixels", dashed: true),
          seq-msg("connection", "server", "next incremental request"),
        )),
        seq-note("server", [Holds the last request: nothing changes.]),
        seq-msg("connection", "caller", "still, after the quiet period", dashed: true),
        seq-msg("caller", "connection", "click"),
        seq-msg("connection", "server", "pointer events"),
        seq-msg("caller", "connection", "screenshot"),
        seq-msg("connection", "server", "full request, sent at once"),
        seq-opt("the held request is answered first", (
          seq-msg("server", "connection", "part of the screen", dashed: true),
          seq-note("connection", [Serves no screenshot.]),
        )),
        seq-msg("server", "connection", "size announcement", dashed: true),
        seq-note("connection", [The server has read the full request.]),
        seq-msg("server", "connection", "whole screen", dashed: true),
        seq-msg("connection", "caller", "screenshot", dashed: true),
      ),
      caption: [The request left over from the wait may be answered with
        pixels older than the click, so only pixels that follow the size
        announcement serve the screenshot. #adr(6) lists what this rule
        cannot tell apart.],
    )

    *Drop.* When the server or network ends the session, waiting callers get
    `Disconnected`, subscribers get a `Disconnected` event, and an owned
    connection ends. A supervised one waits 250 ms, doubling to 30 s with
    jitter, logs in again and sends `Reconnected`.
  ])

  #section(title: "Units", lead: "Three parts: the public API, the connection with its login, and the protocol.", body: [
    #unit(
      id: "api",
      title: "Public API",
      overview: [What callers import: `waldo` for connections and operations,
        `waldo/config` for how to reach and log in, `waldo/key` for keys and
        chords, `waldo/image` for screenshots and PNG, `waldo/event` and
        `waldo/error`; and the native shim the internals bind to.],
      interface: (
        [Connect owned, or describe a supervised child by name.],
        [Screenshot; move, click, double and right click, drag, scroll, press
          and release buttons.],
        [Wait until the screen is still, up to a limit.],
        [Type text, press chords, hold and release keys.],
        [Read and write the clipboard; resize the desktop; describe it.],
        [Subscribe to bell, clipboard, size, name, disconnect and reconnect
          events.],
      ),
      invariants: (
        [Every operation returns within the handle's timeout;
          `wait_until_still` within its own limit plus that timeout.],
        [An unparseable chord returns `InvalidChord` and sends nothing.],
        [A screen that keeps changing past the limit is an answer
          (`KeptChanging`), not an error.],
        [The native shim (`waldo_ffi.erl`) binds sockets, TLS, zlib, crypto
          and a send to a registered name, and decides no protocol
          behaviour.],
        [A name released just before a send never crashes the sender: a call
          answers `Disconnected`, and an event is dropped.],
      ),
      side-effects: ([Messages to the connection process only.],),
      verification: [Unit tests for keys and images; the live suite works
        real servers through this interface. The README's examples are
        compiled from `examples/usage`, which `dev/live` runs against the
        same servers, so a public signature change breaks the build before
        it breaks a reader.],
      paths: ("src",),
    )

    #unit(
      id: "connection",
      title: "Connection and login",
      overview: [The actor that owns one session, and the handshake it runs:
        version, security type, authentication, TLS upgrade, ServerInit, then
        the client's pixel format and encodings. Once logged in it reads
        server messages as they arrive, keeps the framebuffer current, serves
        requests in order and decides what happens when the session ends.],
      interface: (
        [Log in for a configuration, answering the session or a typed
          error; choose security types and VeNCrypt subtypes.],
        [Serve captures, input batches, clipboard, describe and resize
          requests, and waits for a still screen.],
        [Add and remove event subscribers, monitoring each.],
        [Close on request, on its owner's exit, or on a drop.],
      ),
      invariants: (
        [`Required` encryption accepts only VeNCrypt TLS subtypes, and
          anonymous TLS only when verification is `Unverified`.],
        [One limit, the connect timeout, covers the whole login, TLS
          included, and running out of it is always a `Timeout`.],
        [A failed login closes the socket before returning.],
        [One process at a time reads or writes the socket: the login process of
          a supervised connection until it hands the socket over, then the
          connection, which alone uses the zlib streams.],
        [While a supervised connection logs in again, a call answers
          `Disconnected` at once and a close ends the login and its socket. A
          login process that dies counts as a failed login.],
        [Captures that arrive while a request is in flight are served by the
          next request, never by the one already sent.],
        [A capture never waits on a request sent for a still-screen wait: it
          sends its own full request as soon as no update is under way. It
          waits at most 5 s for the answer to a resize.],
        [Pixels count for a full request only after its #term("term-marker"),
          or, from a server without one, from the next update on. A request
          that makes no progress for 5 s is given up and asked again.],
        [One function decides after every event what to ask for, what to give
          up and when to look again. Nothing else sends a request.],
        [A resize whose caller has gone stays owed for up to 5 s; a new one is
          refused meanwhile, so that a late answer reaches nobody else.],
        [A wait for a still screen answers by its limit, whether or not the
          server sends anything, and never `Still` while a full request is
          unanswered.],
        [A send waits until the server has taken the earlier bytes, and reads
          what comes meanwhile, up to 64 MB, to be handled after the wait.
          Joining the parts then takes as much again, so a connection can hold
          about 128 MB for a moment. When no byte is seen to move either way for as long as the connect
          timeout, the session ends as a drop. Bytes taken show only in steps,
          of about 1 MB on Linux, so a slow but healthy reader, below about
          100 kB a second with the default limit, can be dropped too.],
        [Once a close has been asked for or the owner has exited, only bytes the
          server takes prolong such a wait, never what it sends.],
        [On a drop every waiting caller is answered before the session state
          is discarded.],
        [A subscriber is forgotten when its process exits; a process that
          takes over its name must subscribe again.],
        [A supervised connection never stops on a drop or a failed login; it
          retries with backoff capped at 30 s.],
      ),
      side-effects: (
        [Opens, writes and upgrades the socket; one timer for what is due next
          and one for reconnects.],
      ),
      verification: [Unit tests for the choice of security and the exit of a
        named subscriber. Scripted servers for each login, the connect
        timeout during TCP and TLS, which update answers a screenshot,
        resizes and reconnects. The live suite: None, VNC password, anonymous
        and X.509 TLS logins, wrong credentials, TLS policy, drops, owner exit,
        supervised reconnect through a restart and a long outage, and a
        still-screen wait on an idle screen, after a change and on a screen
        that keeps changing.],
      paths: ("src/waldo/internal",),
    )

    #unit(
      id: "protocol",
      title: "Protocol",
      overview: [Pure RFB: client message encoders, incremental server
        message parsing, rectangle decoders (Raw, CopyRect, RRE, Hextile,
        Zlib, ZRLE) and the framebuffer.],
      interface: (
        [Encode client messages.],
        [Parse a server message or rectangle from the bytes so far, or answer
          that more are needed.],
        [Decode a rectangle into pixels; write, copy and read framebuffer
          areas.],
      ),
      invariants: (
        [A parser consumes nothing until its whole item is present.],
        [A rectangle outside the framebuffer is clipped, never grown into.],
        [A ZRLE run past its tile, a ZRLE index outside the palette and a copy
          from outside the screen end the connection. An RRE or Hextile
          subrectangle is cut at the edge of its rectangle or tile.],
      ),
      side-effects: (),
      verification: [Unit tests per message and encoding, including
        truncation.],
      paths: ("src/waldo/internal/protocol",),
    )
  ])

  #pending-ledger(
    pending-entry(title: "macOS Screen Sharing is untested live", kind: "verify", since: "2026-12-19")[
      Apple Remote Desktop authentication follows the published exchange but
      has not run against a Mac. Newer macOS releases also offer RSA-based
      types (33, 35, 36) that waldo does not implement.
    ],
    pending-entry(title: "Unicode clipboard", kind: "ruling", since: "2026-12-19")[
      RFB cut text is Latin-1. The Extended Clipboard extension carries UTF-8;
      undecided whether agents need it enough to add.
    ],
    pending-entry(title: "Incremental screenshots", kind: "ruling", since: "2026-12-19")[
      Every screenshot asks for the whole screen, about 45 ms at 1920 by 1080
      on a local server. An incremental path would save bandwidth on slow
      links but cannot promise an answer when nothing changed.
    ],
  )
]
