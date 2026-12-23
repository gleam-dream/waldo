//// Typed bindings to `waldo_ffi` and to Erlang itself. Nothing here decides protocol behaviour.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Name, type Pid, type Subject}
import waldo/config.{type TlsVerification}

pub type Socket

pub type Inflater

pub type SocketEvent {
  SocketData(BitArray)
  SocketClosed
  SocketFailed(String)
  Unrecognised
}

/// How a TLS upgrade knows the server.
pub type Tls {
  /// Anonymous Diffie-Hellman, which authenticates no server.
  Anonymous
  Certificate(TlsVerification)
}

pub type SocketError {
  TimedOut
  Closed
  Failed(reason: String)
}

@external(erlang, "waldo_ffi", "connect")
pub fn connect(
  host: String,
  port: Int,
  timeout: Int,
) -> Result(Socket, SocketError)

@external(erlang, "waldo_ffi", "send")
pub fn send(socket: Socket, data: BitArray) -> Result(Nil, String)

/// Bytes sent that the network has not taken yet.
@external(erlang, "waldo_ffi", "unsent")
pub fn unsent(socket: Socket) -> Int

/// Lets a send fail after `timeout` milliseconds, and `close` drop what is
/// unsent instead of waiting for it.
@external(erlang, "waldo_ffi", "limit_sends")
pub fn limit_sends(socket: Socket, timeout: Int) -> Nil

/// Undoes `limit_sends`.
@external(erlang, "waldo_ffi", "unlimit_sends")
pub fn unlimit_sends(socket: Socket) -> Nil

@external(erlang, "waldo_ffi", "recv")
pub fn recv(
  socket: Socket,
  length: Int,
  timeout: Int,
) -> Result(BitArray, SocketError)

/// Stops the socket's messages, and answers the data of those not yet handled.
@external(erlang, "waldo_ffi", "pause")
pub fn pause(socket: Socket) -> BitArray

/// The next bytes of a paused socket, however many there are.
@external(erlang, "waldo_ffi", "read")
pub fn read(socket: Socket, timeout: Int) -> Result(BitArray, SocketError)

/// Ends a pause. `data`, read meanwhile, becomes the socket's next message.
@external(erlang, "waldo_ffi", "resume")
pub fn resume(socket: Socket, data: BitArray) -> Result(Nil, String)

@external(erlang, "waldo_ffi", "activate")
pub fn activate(socket: Socket) -> Result(Nil, String)

@external(erlang, "waldo_ffi", "close")
pub fn close(socket: Socket) -> Nil

/// Makes `owner` the process that receives from the socket and whose end
/// closes it.
@external(erlang, "waldo_ffi", "give")
pub fn give(socket: Socket, owner: Pid) -> Result(Nil, String)

@external(erlang, "waldo_ffi", "upgrade_tls")
pub fn upgrade_tls(
  socket: Socket,
  host: String,
  tls: Tls,
  timeout: Int,
) -> Result(Socket, SocketError)

@external(erlang, "waldo_ffi", "classify")
pub fn classify(message: Dynamic) -> SocketEvent

@external(erlang, "waldo_ffi", "inflate_open")
pub fn inflate_open() -> Inflater

@external(erlang, "waldo_ffi", "inflate")
pub fn inflate(inflater: Inflater, data: BitArray) -> Result(BitArray, String)

@external(erlang, "waldo_ffi", "inflate_close")
pub fn inflate_close(inflater: Inflater) -> Nil

@external(erlang, "zlib", "compress")
pub fn compress(data: BitArray) -> BitArray

@external(erlang, "erlang", "crc32")
pub fn crc32(data: BitArray) -> Int

/// `data` repeated `count` times; empty when `count` is not positive.
@external(erlang, "waldo_ffi", "repeat")
pub fn repeat(data: BitArray, count: Int) -> BitArray

@external(erlang, "waldo_ffi", "des_ecb_encrypt")
pub fn des_ecb_encrypt(key: BitArray, data: BitArray) -> BitArray

@external(erlang, "waldo_ffi", "aes_128_ecb_encrypt")
pub fn aes_128_ecb_encrypt(key: BitArray, data: BitArray) -> BitArray

@external(erlang, "waldo_ffi", "md5")
pub fn md5(data: BitArray) -> BitArray

@external(erlang, "waldo_ffi", "dh_generate")
pub fn dh_generate(
  prime: BitArray,
  generator: BitArray,
) -> #(BitArray, BitArray)

@external(erlang, "waldo_ffi", "dh_compute")
pub fn dh_compute(
  other_public: BitArray,
  private: BitArray,
  prime: BitArray,
  generator: BitArray,
) -> BitArray

@external(erlang, "crypto", "strong_rand_bytes")
pub fn random_bytes(count: Int) -> BitArray

@external(erlang, "waldo_ffi", "rgbx_to_rgba")
pub fn rgbx_to_rgba(pixels: BitArray) -> BitArray

@external(erlang, "waldo_ffi", "rgb_to_rgbx")
pub fn rgb_to_rgbx(pixels: BitArray) -> BitArray

@external(erlang, "waldo_ffi", "latin1_to_string")
pub fn latin1_to_string(data: BitArray) -> String

@external(erlang, "waldo_ffi", "monotonic_ms")
pub fn monotonic_ms() -> Int

/// Sends `message` to `subject`, or answers `Error(Nil)` when the subject is
/// a name nobody holds, where `process.send` raises.
pub fn try_send(
  subject: Subject(message),
  message: message,
) -> Result(Nil, Nil) {
  case process.subject_name(subject) {
    Ok(name) -> send_to_name(name, message)
    Error(Nil) -> Ok(process.send(subject, message))
  }
}

/// Whether a message to `subject`, which this process owns, waits in its
/// mailbox and passes `check`. The mailbox stays as it is.
@external(erlang, "waldo_ffi", "has_message")
pub fn has_message(
  subject: Subject(message),
  check: fn(message) -> Bool,
) -> Bool

/// Sends `message` for `subject` to `pid`, which was found to own it, even if
/// another process has taken its name since.
pub fn send_to(pid: Pid, subject: Subject(message), message: message) -> Nil {
  case process.subject_name(subject) {
    Ok(name) -> send_named(pid, name, message)
    Error(Nil) -> process.send(subject, message)
  }
}

@external(erlang, "waldo_ffi", "send_named")
fn send_named(pid: Pid, name: Name(message), message: message) -> Nil

@external(erlang, "waldo_ffi", "send_to_name")
fn send_to_name(name: Name(message), message: message) -> Result(Nil, Nil)
