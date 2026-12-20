# Detect a still screen from held incremental requests

<a id="adr-0004"></a>

- Decided 2026-12-20. `wait_until_still(desktop, quiet, within)` answers `Still` once no update with pixels has arrived for `quiet` milliseconds, counted from the later of the call and the last such update, and `KeptChanging` when `within` passes first.
- While anyone waits, the connection keeps one incremental update request outstanding. A server holds an incremental request until part of the screen changes, so silence means a still screen and costs no traffic; each update with pixels restarts the quiet period and sends the next request. Comparing successive full screenshots would cost a whole screen per sample, about 45 ms at 1920 by 1080, and could not tell a change between samples.
- A held request can stay outstanding after the wait ends. A screenshot therefore never queues behind it: it sends its own full request at once, and the next update with pixels answers it. The server merges the two requests into one update, so the screenshot still sees the screen after its own input.
- A screen that never stops changing, such as a clock with seconds or a video, is an ordinary answer and not an error: an agent then takes its screenshot anyway.
