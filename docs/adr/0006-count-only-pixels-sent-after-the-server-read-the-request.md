# Count only pixels sent after the server read the request

<a id="adr-0006"></a>

- Decided 2026-12-23. Supersedes parts of [ADR 3](0003-take-every-screenshot-from-a-full-update.md), the retry after 100 ms and any update with pixels as the answer, and of [ADR 4](0004-detect-a-still-screen-from-held-incremental-requests.md), one update that paints the whole screen as the answer. The rest of both stands: a screenshot comes from a full request, and a still screen is one for which the server holds an incremental request and sends no pixels.
- An RFB update does not name the request it answers. A server that supports ExtendedDesktopSize must announce its size for every full request, though. That announcement, the marker, shows that the server has read the request. Pixels count for a screenshot only after it, and the screenshot is ready when every area of the screen has been painted since. A copied area counts only if its source does.
- An announcement marks a request only if it leaves the size as it is and does not answer a resize of this client. If the size changes before the server has read the request, the screenshot is asked for again at the new size.
- At most one full request is out. One incremental request is out beside it, whenever none is, until the answer is complete: TigerVNC 1.12 sends the marker at once and the pixels only for the next request, while x11vnc 0.9.16 sends both.
- One function, `decide`, runs after every event that can change what is needed or owed. It alone sends requests, gives up what is overdue and sets the one timer. Requests go out only between updates, because the rest of an update that has begun was sent earlier.
- A full request that makes no progress for 5 s is given up, and its screenshots are asked for again. Progress is an owed area painted, not any byte: a clock that ticks in a corner would otherwise hold the request for ever. The limit is 5 s because x11vnc has been seen to pause for 2.6 s inside one answer.
- A resize and a full request do not overlap, because x11vnc merges their two announcements into one. The resize waits for the screenshot, and a screenshot waits at most 5 s for the resize.
- A resize succeeds only at the size it asked for. One whose caller has gone stays owed until its answer, or for 5 s after the caller's deadline. A new one gets `ResizeRefused` meanwhile, so that a late answer never reaches the next caller.
- `Still` also needs that no full request is unanswered and no update is under way.
- Known limits, in which a screenshot can miss its latest input:
  - A server without the extension gives no marker. The next update to begin is then taken for the answer, so a late answer to an older incremental request that repaints the whole screen can serve a screenshot. If it completes the count early, the rest of the real answer can count for the next one.
  - x11vnc announces an unchanged size by itself when it rebuilds its framebuffer, for example after a remote-control command. In the round trip in which a full request is sent, that passes for the marker.
  - The marker of a request that was dropped, because the server changed the size or the 5 s ran out, can arrive after the next request was sent and pass for its marker.
- A fourth limit costs an answer, not a wrong one: with a server that never paints some area, against RFC 6143, a screenshot ends in `Timeout`.
- Not taken: the Fence extension (pseudo-encoding -312) orders answers too, but x11vnc does not support it. Counting markers to match them to requests fails where a server merges them.
