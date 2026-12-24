# Take every screenshot from a full update

<a id="adr-0003"></a>

- Replaced in part by [ADR 6](0006-answer-a-screenshot-with-pixels-sent-after-its-request-was-read.md): which update answers a screenshot, and the retry after 100 ms.
- Decided 2026-12-19. A screenshot sends a non-incremental update request and answers with the framebuffer once an update that carries pixels has been applied.
- An incremental request answers only when something changed, so a screenshot of an idle screen could wait for ever. A full request is always answered, and because it travels after the caller's input on the same socket, it reflects that input.
- Servers differ on what follows a full request. TigerVNC 1.12 answers every full request with only the desktop size and sends the pixels on the next request; repeating full requests looped for ever. x11vnc sends the size and then the pixels for the same request. The connection therefore waits 100 ms after a pixel-less update and then sends an incremental request, which TigerVNC answers with the screen it already marked as changed. Once a server has needed that retry, later retries go out at once.
- Cost measured on a local TigerVNC at 1920 by 1080: about 45 ms per screenshot and 24 ms to encode PNG. Bandwidth on slow links is the price, recorded as an open question in the design.
