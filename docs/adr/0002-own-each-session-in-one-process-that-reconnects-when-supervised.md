# Own each session in one process that reconnects when supervised

<a id="adr-0002"></a>

- Superseded in part by [ADR 5](0005-log-in-again-from-a-process-of-its-own.md): a supervised connection no longer runs its later logins itself.
- Decided 2026-12-19. Each VNC session is one actor that owns the socket, zlib streams, framebuffer, pointer state, clipboard text and subscribers. Callers hold a handle and talk to it by request and reply.
- RFB is stateful in both directions. ZRLE's zlib stream spans the whole session, CopyRect reads earlier pixels, and a drag needs the button held across moves. One owner keeps that state consistent and serialises input with screenshot requests, so a screenshot sees the caller's earlier input, within the limits that [ADR 6](0006-answer-a-screenshot-once-the-whole-screen-is-painted.md) lists.
- `connect` starts an owned connection. It is linked only while starting, then follows its owner by a monitor, so a dropped session never kills the caller and an exited caller never leaks a session.
- `supervised` starts a connection that keeps its process across drops and failed logins, retrying at 250 ms doubling to 30 s with jitter. A first version ended the process abnormally on a drop and left reconnection to the supervisor. During any outage longer than an instant, each restart failed at once on a refused connection, the supervisor exhausted its restart intensity, and the failure spread up the tree. The process now reconnects itself, as Postgrex and DBConnection do, and the supervisor only restarts it after a crash.
- Calls never use `process.call`, which panics when the callee exits. Each call monitors the connection and waits on the reply, the monitor and the timeout together.
