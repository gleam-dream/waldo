#let terms = (
  (slug: "term-connection", title: [Connection], body: [One process that owns one VNC session: its socket, zlib streams, framebuffer, pointer state, clipboard text and subscribers. Every operation on a remote desktop goes through it.]),
  (slug: "term-desktop", title: [Desktop handle], body: [The value callers hold to reach a connection. It carries a subject and an operation timeout; it holds no session state.]),
  (slug: "term-owned", title: [Owned connection], body: [A connection started by `connect`, tied to the calling process by a monitor. It closes when that process exits, and ends for good when the session drops.]),
  (slug: "term-supervised", title: [Supervised connection], body: [A connection started from a supervision tree under a registered name. It outlives drops and reconnects itself with capped exponential backoff.]),
  (slug: "term-framebuffer", title: [Framebuffer], body: [The client's copy of the remote screen, kept current from the server's updates, four bytes per pixel.]),
  (slug: "term-screenshot", title: [Screenshot], body: [A whole-screen image taken from the framebuffer once the server has painted every area of it after reading a full request made for the call.]),
  (slug: "term-marker", title: [Marker], body: [The update that shows that the server has read a full request. A server with the ExtendedDesktopSize extension must announce its size for every full request, in an update without pixels. Some servers send none; there the first pixels after the request count as the answer.]),
  (slug: "term-pixel-less-update", title: [Pixel-less update], body: [A framebuffer update that carries only pseudo-rectangles, such as a desktop size or name. It does not satisfy a screenshot.]),
  (slug: "term-security-type", title: [Security type], body: [The RFB login method a server offers and the client chooses: none, VNC password, Apple Remote Desktop, or VeNCrypt with its subtypes.]),
  (slug: "term-still", title: [Still screen], body: [A screen that has sent no rectangle with pixels for a chosen quiet period, measured from the later of the wait's start and the last such rectangle. It suggests that an action's effect has been drawn, but does not prove it: drawing can resume after the quiet period.]),
  (slug: "term-chord", title: [Chord], body: [Keys pressed together and released in reverse order, written as names joined by `+`, such as `ctrl+shift+t`.]),
)
