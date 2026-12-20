//// Runs the examples against the live test servers (see `dev/live`).

import gleam/erlang/process
import gleam/io
import usage/login
import usage/supervised
import usage/tour
import waldo
import waldo/config.{Config, NoCredentials}

pub fn main() -> Nil {
  let none = Config(..config.new("127.0.0.1"), port: 15_900)
  let assert Ok(<<137, 80, 78, 71, _:bits>>) = tour.tour(none)

  let assert Ok(desktop) =
    waldo.connect(
      Config(..login.vnc_password("127.0.0.1", "secret"), port: 15_901),
    )
  waldo.close(desktop)

  let events = process.new_subject()
  let assert Ok(desktop) =
    supervised.start(Config(..none, credentials: NoCredentials), events)
  let assert Ok(_) = waldo.info(desktop)
  waldo.close(desktop)
  io.println("usage: examples ran against the live servers")
}
