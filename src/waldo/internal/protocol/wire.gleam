//// RFB (RFC 6143) wire format: client message encoders and incremental
//// server message parsers. Pure: no sockets, no processes.
////
//// Parsers take the bytes received so far and return `NeedMore` until a
//// whole item is present, so the caller keeps unconsumed bytes and retries
//// when more arrive.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/string
import waldo/internal/native

pub type Parse(a) {
  Parsed(value: a, rest: BitArray)
  NeedMore
  Invalid(reason: String)
}

/// Goes on parsing what follows a parsed value.
pub fn then(parse: Parse(a), next: fn(a, BitArray) -> Parse(b)) -> Parse(b) {
  case parse {
    Parsed(value, rest) -> next(value, rest)
    NeedMore -> NeedMore
    Invalid(reason) -> Invalid(reason)
  }
}

// Encodings. Pseudo-encodings announce capabilities.

pub const encoding_raw = 0

pub const encoding_copy_rect = 1

pub const encoding_rre = 2

pub const encoding_hextile = 5

pub const encoding_zlib = 6

pub const encoding_zrle = 16

pub const pseudo_desktop_size = -223

pub const pseudo_last_rect = -224

pub const pseudo_desktop_name = -307

pub const pseudo_extended_desktop_size = -308

pub fn preferred_encodings() -> List(Int) {
  [
    encoding_zrle,
    encoding_zlib,
    encoding_hextile,
    encoding_rre,
    encoding_copy_rect,
    encoding_raw,
    pseudo_extended_desktop_size,
    pseudo_desktop_size,
    pseudo_last_rect,
    pseudo_desktop_name,
  ]
}

// --- Client messages -------------------------------------------------------

/// 32 bits per pixel, depth 24, little-endian true colour with red in the
/// lowest byte: pixels arrive as R G B X bytes.
pub fn set_pixel_format() -> BitArray {
  <<
    0, 0, 0, 0,
    // bits per pixel, depth, big-endian, true colour
    32, 24, 0, 1,
    // red, green, blue maximum
    255:16, 255:16, 255:16,
    // red, green, blue shift
    0, 8, 16, 0, 0, 0,
  >>
}

pub fn set_encodings(encodings: List(Int)) -> BitArray {
  let body =
    list.map(encodings, fn(encoding) { <<encoding:32>> })
    |> bit_array.concat
  <<2, 0, list.length(encodings):16, body:bits>>
}

/// Asks for the whole `w` by `h` screen.
pub fn framebuffer_update_request(
  incremental: Bool,
  w: Int,
  h: Int,
) -> BitArray {
  <<3, flag(incremental), 0:16, 0:16, w:16, h:16>>
}

pub fn key_event(down: Bool, keysym: Int) -> BitArray {
  <<4, flag(down), 0:16, keysym:32>>
}

pub fn pointer_event(buttons: Int, x: Int, y: Int) -> BitArray {
  <<5, buttons, clamp16(x):16, clamp16(y):16>>
}

/// Latin-1 text; characters outside Latin-1 become `?`, as RFB 3.8 allows
/// only Latin-1 in cut text.
pub fn client_cut_text(text: String) -> BitArray {
  let bytes = latin1(text)
  <<6, 0, 0, 0, bit_array.byte_size(bytes):32, bytes:bits>>
}

pub type Screen {
  Screen(id: Int, x: Int, y: Int, w: Int, h: Int, flags: Int)
}

pub fn set_desktop_size(w: Int, h: Int, screens: List(Screen)) -> BitArray {
  let body =
    list.map(screens, fn(s) {
      <<s.id:32, s.x:16, s.y:16, s.w:16, s.h:16, s.flags:32>>
    })
    |> bit_array.concat
  <<251, 0, w:16, h:16, list.length(screens), 0, body:bits>>
}

pub fn flag(value: Bool) -> Int {
  case value {
    True -> 1
    False -> 0
  }
}

fn clamp16(value: Int) -> Int {
  int.clamp(value, 0, 65_535)
}

fn latin1(text: String) -> BitArray {
  string.to_utf_codepoints(text)
  |> list.map(fn(codepoint) {
    case string.utf_codepoint_to_int(codepoint) {
      value if value < 256 -> <<value>>
      _ -> <<"?":utf8>>
    }
  })
  |> bit_array.concat
}

// --- Server messages -------------------------------------------------------

pub type ServerMessage {
  /// The header of an update; `rectangles` follow, 65535 meaning "until a
  /// last-rectangle marker".
  UpdateStarted(rectangles: Int)
  ColourMapEntries
  Bell
  CutText(text: String)
}

pub fn server_message(data: BitArray) -> Parse(ServerMessage) {
  case data {
    <<0, _, count:16, rest:bits>> -> Parsed(UpdateStarted(count), rest)
    <<0, _:bits>> -> NeedMore
    <<1, _, _first:16, count:16, rest:bits>> ->
      skip(rest, count * 6, ColourMapEntries)
    <<1, _:bits>> -> NeedMore
    <<2, rest:bits>> -> Parsed(Bell, rest)
    <<3, _, _, _, length:32, rest:bits>> ->
      case rest {
        <<bytes:bytes-size(length), rest:bits>> ->
          Parsed(CutText(text(bytes)), rest)
        _ -> NeedMore
      }
    <<3, _:bits>> -> NeedMore
    <<>> -> NeedMore
    <<kind, _:bits>> ->
      Invalid("unexpected server message type " <> int.to_string(kind))
    _ -> NeedMore
  }
}

/// Text from the server. RFB says Latin-1, but many servers send UTF-8;
/// either is accepted.
pub fn text(bytes: BitArray) -> String {
  case bit_array.to_string(bytes) {
    Ok(text) -> text
    Error(Nil) -> native.latin1_to_string(bytes)
  }
}

fn skip(data: BitArray, length: Int, value: a) -> Parse(a) {
  case data {
    <<_:bytes-size(length), rest:bits>> -> Parsed(value, rest)
    _ -> NeedMore
  }
}

pub type RectangleHeader {
  RectangleHeader(x: Int, y: Int, w: Int, h: Int, encoding: Int)
}

pub fn rectangle_header(data: BitArray) -> Parse(RectangleHeader) {
  case data {
    <<x:16, y:16, w:16, h:16, encoding:32-signed, rest:bits>> ->
      Parsed(RectangleHeader(x:, y:, w:, h:, encoding:), rest)
    _ -> NeedMore
  }
}

/// A length-prefixed payload: four bytes of length, then the bytes.
pub fn length_prefixed(data: BitArray) -> Parse(BitArray) {
  case data {
    <<length:32, payload:bytes-size(length), rest:bits>> ->
      Parsed(payload, rest)
    _ -> NeedMore
  }
}

pub fn screens(data: BitArray) -> Parse(List(Screen)) {
  case data {
    <<count, _, _, _, rest:bits>> -> screen_list(rest, count, [])
    _ -> NeedMore
  }
}

fn screen_list(
  data: BitArray,
  remaining: Int,
  acc: List(Screen),
) -> Parse(List(Screen)) {
  case remaining, data {
    0, _ -> Parsed(list.reverse(acc), data)
    _, <<id:32, x:16, y:16, w:16, h:16, flags:32, rest:bits>> ->
      screen_list(rest, remaining - 1, [
        Screen(id:, x:, y:, w:, h:, flags:),
        ..acc
      ])
    _, _ -> NeedMore
  }
}
