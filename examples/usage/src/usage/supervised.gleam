//// A long-lived connection in a supervision tree.

// snips-start: supervised
import gleam/erlang/process
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import waldo
import waldo/config.{type Config}
import waldo/event.{type Event}

/// Starts a supervisor holding one connection and returns its handle, which
/// keeps working across reconnects. `events` receives what the connection
/// reports, `Disconnected` and `Reconnected` included.
pub fn start(
  config: Config,
  events: process.Subject(Event),
) -> Result(waldo.Desktop, actor.StartError) {
  let name = process.new_name("desktop")
  let started =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(waldo.supervised(config, name))
    |> supervisor.start
  case started {
    Error(error) -> Error(error)
    Ok(_) -> {
      let desktop = waldo.named(name, 10_000)
      let _ = waldo.subscribe(desktop, events)
      Ok(desktop)
    }
  }
}
// snips-end: supervised
