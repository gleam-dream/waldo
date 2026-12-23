# Log in again from a process of its own

<a id="adr-0005"></a>

- Decided 2026-12-22. Supersedes the part of [ADR 2](0002-own-each-session-in-one-process-that-reconnects-when-supervised.md) by which the connection process runs every login. When a supervised connection logs in again, a separate process connects, runs the handshake and hands the socket over. The rest of ADR 2 stands: one actor owns the session.
- An outage answers calls with `Disconnected` at once. While the connection ran the login itself it read no messages, so against a server that accepts and then stays silent a call waited out its own timeout and answered `Timeout`, and `close` waited too. A caller could not tell an outage from a slow server.
- The rule "only the connection process touches a socket" becomes "one process at a time": the login process until it hands the socket over, the connection from then on. The zlib streams are opened by the connection, after the hand-over.
- The login process tells its result, hands the socket over and ends. The login is over when the process has ended, and a session counts only if it ended normally, which shows that it got past the hand-over. Otherwise the connection closes the socket, which it always knows.
- The login process is monitored, not linked. If it dies, that login failed and the next one follows with the usual backoff; clipboard text and subscribers stay. Closing kills it, and a socket closes with the process that owns it, so none outlives the connection, not even when the login ends behind the close.
- Known limit: a connection that is itself killed during a login leaves the login process to end alone, within the connect timeout. That limit covers its sends and the close after a failed login too.
- The first login still runs before `start` returns, for owned and supervised connections, so that a program can use the desktop as soon as it has started.
