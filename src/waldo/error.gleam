//// Why an operation failed.

import waldo/key

pub type Error {
  /// The TCP connection or the TLS upgrade failed.
  ConnectionFailed(reason: String)
  /// The server did not answer in time: within the timeout of the handle, set
  /// by `waldo.with_timeout`, or, for `waldo.connect`, within
  /// `Config.connect_timeout`. For input this says nothing about whether the
  /// server applied it.
  Timeout
  /// The server does not speak RFB 3, or not a VeNCrypt version waldo knows.
  UnsupportedServer(reason: String)
  /// None of the security types the server offers (RFB numbers) fits the
  /// credentials and the encryption setting.
  NoAcceptableSecurity(offered: List(Int))
  /// The server refused the login or the connection.
  AuthenticationFailed(reason: String)
  /// The server sent bytes that break the protocol; the connection is closed.
  ProtocolViolation(reason: String)
  /// The connection is closed: by `waldo.close`, by the server or by the
  /// network.
  Disconnected(reason: String)
  /// The server does not support the request.
  NotSupported(feature: String)
  /// The server refused to change the desktop size.
  ResizeRefused(reason: String)
  /// A key chord could not be parsed; nothing was sent.
  InvalidChord(reason: key.ChordError)
  /// The text holds this control character, which has no key; nothing was sent.
  /// Any other character is sent, whether or not the server can type it.
  CannotType(character: String)
}
