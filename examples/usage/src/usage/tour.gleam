//// Connect, look, act, look again, close.

import gleam/result
import waldo
import waldo/config.{type Config}
import waldo/error.{type Error}
import waldo/image

// snips-start: tour
/// Clicks into a window, types a line and returns the screen as a PNG.
pub fn tour(config: Config) -> Result(BitArray, Error) {
  use desktop <- result.try(waldo.connect(config))
  use _ <- result.try(waldo.click(desktop, 120, 100))
  use _ <- result.try(waldo.type_text(desktop, "echo hello\n"))
  use _ <- result.try(waldo.press(desktop, "ctrl+l"))
  use screen <- result.try(waldo.screenshot(desktop))
  waldo.close(desktop)
  Ok(image.to_png(screen))
}
// snips-end: tour
