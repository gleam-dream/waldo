//// What a connection reports to its subscribers without being asked.

import waldo/error.{type Error}

pub type Event {
  /// The remote desktop rang its bell.
  Bell
  /// The remote clipboard now holds `text`.
  ClipboardChanged(text: String)
  /// The remote desktop is now `width` by `height`.
  Resized(width: Int, height: Int)
  /// The remote desktop is now called `name`.
  Renamed(name: String)
  /// The connection dropped or was closed. An owned connection is over; a
  /// supervised one keeps trying to reconnect.
  Disconnected(reason: Error)
  /// A supervised connection logged in again after `Disconnected`. The
  /// remote screen, pointer and held keys start afresh.
  Reconnected
}
