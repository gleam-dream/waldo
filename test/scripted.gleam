//// Scripted RFB servers for what the real ones in `dev/live` do not offer:
//// rare logins, refusals and exact orders of messages.

import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/list
import waldo/config.{type Config, Config}

pub type Step {
  Send(BitArray)
  /// The client's next bytes are exactly these.
  Receive(BitArray)
  /// The client's next `size` bytes satisfy `check`.
  Check(size: Int, check: fn(BitArray) -> Bool)
  /// Skips what the client sends up to and including these bytes.
  Await(BitArray)
  StartTls(with_certificate: Bool)
  Tell(Subject(Nil))
  /// Reads nothing for this many milliseconds.
  Sleep(Int)
  /// The client's next bytes are exactly these, read at 4 MB a second.
  ReceiveSlowly(BitArray)
  /// Goes on once this process has ended.
  Outlive(process.Pid)
  /// The client closes its connection.
  Closed
  /// Skips to `bytes`, then plays `asked` if `request` was among what it
  /// skipped and `otherwise` if not.
  AwaitUnless(
    bytes: BitArray,
    request: BitArray,
    asked: List(Step),
    otherwise: List(Step),
  )
  Drop
}

/// Serves one connection per script on the returned port.
@external(erlang, "scripted_ffi", "serve")
pub fn serve(scripts: List(List(Step))) -> Int

pub fn config(scripts: List(List(Step))) -> Config {
  Config(..config.new("127.0.0.1"), port: serve(scripts))
}

pub const full_request = <<3, 0, 0:32, 4:16, 4:16>>

pub const incremental_request = <<3, 1, 0:32, 4:16, 4:16>>

/// Greets the client as RFB `minor` and expects the same version back.
pub fn version(minor: String) -> List(Step) {
  let banner = <<"RFB 003.":utf8, minor:utf8, "\n":utf8>>
  [Send(banner), Receive(banner)]
}

pub fn log_in() -> List(Step) {
  list.flatten([
    version("008"),
    [Send(<<1, 1>>), Receive(<<1>>), Send(<<0:32>>)],
    enter(),
  ])
}

/// Agrees on VeNCrypt 0.2 and `subtype`, the only one offered.
pub fn vencrypt(subtype: Int) -> List(Step) {
  [
    Send(<<1, 19>>),
    Receive(<<19>>),
    Send(<<0, 2>>),
    Receive(<<0, 2>>),
    Send(<<0>>),
    Send(<<1, subtype:32>>),
    Receive(<<subtype:32>>),
  ]
}

/// Describes a 4 by 4 desktop, which completes the login.
pub const server_init = <<
  4:16, 4:16, 32, 24, 0, 1, 255:16, 255:16, 255:16, 0, 8, 16, 0:24, 4:32,
  "test":utf8,
>>

/// From ClientInit to the client's first request.
pub fn enter() -> List(Step) {
  [Receive(<<1>>), Send(server_init), Await(full_request)]
}

pub fn update(rectangles: List(BitArray)) -> BitArray {
  bit_array.concat([<<0, 0, list.length(rectangles):16>>, ..rectangles])
}

/// A raw rectangle at the top left, `size` by `size`, of one colour.
pub fn square(size: Int, pixel: BitArray) -> BitArray {
  bit_array.concat([
    <<0:32, size:16, size:16, 0:32>>,
    ..list.repeat(pixel, size * size)
  ])
}

/// An ExtendedDesktopSize rectangle with one screen.
pub fn desktop_size(reason: Int, status: Int, w: Int, h: Int) -> BitArray {
  <<
    reason:16, status:16, w:16, h:16, -308:32, 1, 0:24, 7:32, 0:32, w:16, h:16,
    9:32,
  >>
}

/// A DesktopName rectangle.
pub fn desktop_name(name: BitArray) -> BitArray {
  <<0:64, -307:32, bit_array.byte_size(name):32, name:bits>>
}

/// Runs `call` in a process of its own; its answer arrives on the subject.
/// Returns once the call waits for that answer, so that a connection has its
/// request before anything the caller sends next.
pub fn in_background(call: fn() -> a) -> Subject(a) {
  let answers = process.new_subject()
  await_waiting(process.spawn(fn() { process.send(answers, call()) }))
  answers
}

@external(erlang, "scripted_ffi", "await_waiting")
fn await_waiting(pid: process.Pid) -> Nil
