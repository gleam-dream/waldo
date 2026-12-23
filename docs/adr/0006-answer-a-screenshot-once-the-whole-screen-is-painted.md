# Answer a screenshot once the whole screen is painted

<a id="adr-0006"></a>

- Decided 2026-12-22. A full request remembers the size it asked for and counts the pixels painted by updates that began after it. It is answered when as many pixels as the screen has were painted. This replaces two rules: any update with pixels answers ([ADR 3](0003-take-every-screenshot-from-a-full-update.md)), and only while a still-screen request is outstanding must one update paint the whole screen ([ADR 4](0004-detect-a-still-screen-from-held-incremental-requests.md)).
- An incremental request may be held by the server and answered late, with pixels older than a screenshot's input. The still-screen wait sends such requests, and so does the retry after an update without pixels. A small late answer now never serves a screenshot, whichever request it answers, so the connection need not track them for this.
- A server owes only the area it was asked for. When the screen has changed size by the end of an update, the connection asks again for the new size instead of waiting for pixels that nobody requested.
- A server may send the screen in several updates; the screenshot waits for all of them.
- Cost: a resize takes one more request. A server that answers a full request with less than the whole screen, against RFC 6143, no longer serves a screenshot, which then ends in `Timeout`. TigerVNC and x11vnc send it whole.
- Known limit, as in ADR 4: RFB does not tie an update to its request. Late pixels that repaint as much as the whole screen, or enough to complete the count before the last part of an answer sent in several updates, still count.
- Decided 2026-12-23: this limit is stated where `screenshot` is documented, and waldo does not add the Fence extension (pseudo-encoding -312) to close it. The case is rare, and x11vnc does not support Fence.
