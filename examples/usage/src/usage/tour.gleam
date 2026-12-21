//// Connect, look, act, look again, close.

// snips-start: tour
import gleam/result
import waldo
import waldo/config.{type Config}
import waldo/error.{type Error}
import waldo/image

/// Clicks into a window, types a line, waits for the screen to draw nothing
/// for 300 ms (or 5 s to pass) and returns the screen as a PNG. The connection is closed whether
/// or not the steps succeed.
pub fn tour(config: Config) -> Result(BitArray, Error) {
  use desktop <- result.try(waldo.connect(config))
  let outcome = {
    use _ <- result.try(waldo.click(desktop, 120, 100))
    use _ <- result.try(waldo.type_text(desktop, "echo hello\n"))
    use _ <- result.try(waldo.press(desktop, "ctrl+l"))
    use _ <- result.try(waldo.wait_until_still(desktop, 300, 5000))
    use screen <- result.try(waldo.screenshot(desktop))
    Ok(image.to_png(screen))
  }
  waldo.close(desktop)
  outcome
}
// snips-end: tour
