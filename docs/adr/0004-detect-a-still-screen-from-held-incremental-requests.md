# Detect a still screen from held incremental requests

<a id="adr-0004"></a>

- Decided 2026-12-20. `wait_until_still(desktop, quiet, within)` answers `Still` once no update with pixels has arrived for `quiet` milliseconds, counted from the later of the call and the last such update, and `KeptChanging` when `within` passes first.
- While anyone waits, the connection keeps one incremental update request outstanding. A server holds an incremental request until part of the screen changes, so silence means a still screen and costs no traffic; each update with pixels restarts the quiet period and sends the next request. Comparing successive full screenshots would cost a whole screen per sample, about 45 ms at 1920 by 1080, and could not tell a change between samples.
- A held request can stay outstanding after the wait ends. A screenshot therefore never queues behind it: it sends its own full request at once. The answer to the older request may already be on its way and predate the screenshot's input, so while a watch request is outstanding a screenshot is served only by an update that paints the whole screen, as the answer to a full request does, and never by an update that had begun when it asked. The server merges a still-held request into the full one, so the screenshot gets one prompt update either way.
- A wait answers `Still` only when its quiet period ended by its deadline; a check that runs late compares the two due times, not each with the clock.
- A screen that never stops changing, such as a clock with seconds or a video, is an ordinary answer and not an error: an agent then takes its screenshot anyway.
