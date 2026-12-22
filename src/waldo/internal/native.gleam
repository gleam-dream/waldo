//// Typed bindings to `waldo_ffi`. Nothing here decides protocol behaviour.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Name, type Subject}
import gleam/option.{type Option}

pub type Socket

pub type Inflater

pub type SocketEvent {
  SocketData(BitArray)
  SocketClosed
  SocketFailed(String)
  Unrecognised
}

pub type CaSource {
  SystemCertificates
  CaCertificateFile(String)
}

pub type Verification {
  VerifyPeer(CaSource)
  VerifyNone
}

@external(erlang, "waldo_ffi", "connect")
pub fn connect(host: String, port: Int, timeout: Int) -> Result(Socket, String)

@external(erlang, "waldo_ffi", "send")
pub fn send(socket: Socket, data: BitArray) -> Result(Nil, String)

@external(erlang, "waldo_ffi", "recv")
pub fn recv(
  socket: Socket,
  length: Int,
  timeout: Int,
) -> Result(BitArray, String)

@external(erlang, "waldo_ffi", "activate")
pub fn activate(socket: Socket) -> Result(Nil, String)

@external(erlang, "waldo_ffi", "close")
pub fn close(socket: Socket) -> Nil

@external(erlang, "waldo_ffi", "upgrade_tls")
pub fn upgrade_tls(
  socket: Socket,
  verification: Verification,
  server_name: Option(String),
  anonymous: Bool,
  timeout: Int,
) -> Result(Socket, String)

@external(erlang, "waldo_ffi", "classify")
pub fn classify(message: Dynamic) -> SocketEvent

@external(erlang, "waldo_ffi", "inflate_open")
pub fn inflate_open() -> Inflater

@external(erlang, "waldo_ffi", "inflate")
pub fn inflate(inflater: Inflater, data: BitArray) -> Result(BitArray, String)

@external(erlang, "waldo_ffi", "inflate_close")
pub fn inflate_close(inflater: Inflater) -> Nil

@external(erlang, "waldo_ffi", "compress")
pub fn compress(data: BitArray) -> BitArray

@external(erlang, "waldo_ffi", "crc32")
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

@external(erlang, "waldo_ffi", "random_bytes")
pub fn random_bytes(count: Int) -> BitArray

@external(erlang, "waldo_ffi", "rgbx_to_rgba")
pub fn rgbx_to_rgba(pixels: BitArray) -> BitArray

@external(erlang, "waldo_ffi", "rgbx_to_rgb")
pub fn rgbx_to_rgb(pixels: BitArray) -> BitArray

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

@external(erlang, "waldo_ffi", "send_to_name")
fn send_to_name(name: Name(message), message: message) -> Result(Nil, Nil)
