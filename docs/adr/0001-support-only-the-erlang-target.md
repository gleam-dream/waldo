# Support only the Erlang target

<a id="adr-0001"></a>

- Decided 2026-12-19. waldo targets Erlang/OTP only.
- The owner set the goal: a backend library that keeps connections to remote desktops reliably. The BEAM gives that directly: one process owns each socket, monitors tie a connection to its owner, supervision restarts what crashes, and `ssl`, `zlib` and `crypto` cover TLS, ZRLE and the three login ciphers (DES, AES-128 with Diffie-Hellman, X.509).
- On JavaScript the protocol core would port, but the connection would need Node sockets, a TLS upgrade on an open socket, a zlib stream and promise-based calls, a second runtime to verify for no named consumer. A browser cannot open raw TCP at all.
- Revisit only when a JavaScript consumer exists. The pure protocol modules are the part it would reuse.
