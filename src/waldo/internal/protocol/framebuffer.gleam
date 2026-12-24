//// The client's copy of the remote screen.
////
//// Pixels are four bytes, R G B X, row-major. Rows are stored apart so that
//// a rectangle update copies only the rows it touches; decoders build a whole
//// rectangle before it is written, so one update copies each row once.

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import waldo/internal/native

pub const bytes_per_pixel = 4

pub opaque type Framebuffer {
  Framebuffer(
    width: Int,
    height: Int,
    rows: Dict(Int, BitArray),
    /// The spans of each row, from a column up to another, that are still to be
    /// painted. A row without any has no entry.
    unpainted: Dict(Int, List(#(Int, Int))),
  )
}

pub fn new(width: Int, height: Int) -> Framebuffer {
  filled(width, height, <<0, 0, 0, 0>>)
}

pub fn width(framebuffer: Framebuffer) -> Int {
  framebuffer.width
}

pub fn height(framebuffer: Framebuffer) -> Int {
  framebuffer.height
}

/// Writes `pixels` (row-major, `w` by `h`) at `x`, `y`. Parts outside the
/// framebuffer are dropped, so a misbehaving server cannot grow it.
pub fn put(
  framebuffer: Framebuffer,
  x: Int,
  y: Int,
  w: Int,
  h: Int,
  pixels: BitArray,
) -> Framebuffer {
  let clipped_w = int.min(w, framebuffer.width - x)
  let last = int.min(y + h, framebuffer.height)
  case x < 0 || y < 0 || clipped_w <= 0 || last <= y {
    True -> framebuffer
    False -> {
      let stride = w * bytes_per_pixel
      let rows =
        int.range(y, last, framebuffer.rows, fn(rows, row) {
          case
            dict.get(rows, row),
            bit_array.slice(
              pixels,
              { row - y } * stride,
              clipped_w * bytes_per_pixel,
            )
          {
            Ok(current), Ok(segment) ->
              dict.insert(rows, row, splice(current, x, clipped_w, segment))
            _, _ -> rows
          }
        })
      let unpainted =
        int.range(y, last, framebuffer.unpainted, fn(unpainted, row) {
          case dict.get(unpainted, row) {
            Error(Nil) -> unpainted
            Ok(spans) ->
              case without(spans, x, x + clipped_w) {
                [] -> dict.delete(unpainted, row)
                spans -> dict.insert(unpainted, row, spans)
              }
          }
        })
      Framebuffer(..framebuffer, rows:, unpainted:)
    }
  }
}

/// What is left of `spans`, which are in order, without the columns `from` up
/// to `to`.
fn without(spans: List(#(Int, Int)), from: Int, to: Int) -> List(#(Int, Int)) {
  case spans {
    [] -> []
    [#(start, _), ..] if start >= to -> spans
    [#(_, end) as span, ..rest] if end <= from -> [
      span,
      ..without(rest, from, to)
    ]
    [#(start, end), ..rest] -> {
      let rest = case end > to {
        True -> [#(to, end), ..rest]
        False -> without(rest, from, to)
      }
      case start < from {
        True -> [#(start, from), ..rest]
        False -> rest
      }
    }
  }
}

/// Counts every pixel as unpainted from now on; the picture stays.
pub fn expect_all(framebuffer: Framebuffer) -> Framebuffer {
  let unpainted = case framebuffer.width {
    0 -> dict.new()
    width -> dict.map_values(framebuffer.rows, fn(_, _) { [#(0, width)] })
  }
  Framebuffer(..framebuffer, unpainted:)
}

/// Whether every pixel has been painted since `expect_all` or `resize`.
pub fn is_painted(framebuffer: Framebuffer) -> Bool {
  dict.is_empty(framebuffer.unpainted)
}

/// Copies the `w` by `h` area at `source_x`, `source_y` to `x`, `y`.
/// Fails when part of that area is outside the framebuffer.
pub fn copy(
  framebuffer: Framebuffer,
  source_x: Int,
  source_y: Int,
  x: Int,
  y: Int,
  w: Int,
  h: Int,
) -> Result(Framebuffer, Nil) {
  case source_x + w <= framebuffer.width && source_y + h <= framebuffer.height {
    True ->
      region(framebuffer, source_x, source_y, w, h)
      |> put(framebuffer, x, y, w, h, _)
      |> Ok
    False -> Error(Nil)
  }
}

/// Reads the `w` by `h` area at `x`, `y`; the area must lie inside.
pub fn region(
  framebuffer: Framebuffer,
  x: Int,
  y: Int,
  w: Int,
  h: Int,
) -> BitArray {
  int.range(y, y + h, [], fn(acc, row) {
    case dict.get(framebuffer.rows, row) {
      Ok(line) ->
        case bit_array.slice(line, x * bytes_per_pixel, w * bytes_per_pixel) {
          Ok(segment) -> [segment, ..acc]
          Error(Nil) -> acc
        }
      Error(Nil) -> acc
    }
  })
  |> list.reverse
  |> bit_array.concat
}

/// All pixels, row-major.
pub fn pixels(framebuffer: Framebuffer) -> BitArray {
  region(framebuffer, 0, 0, framebuffer.width, framebuffer.height)
}

/// Keeps the overlapping area and clears the rest. All of it counts as
/// unpainted.
pub fn resize(
  framebuffer: Framebuffer,
  width: Int,
  height: Int,
) -> Framebuffer {
  let keep_w = int.min(width, framebuffer.width)
  let keep_h = int.min(height, framebuffer.height)
  let kept = region(framebuffer, 0, 0, keep_w, keep_h)
  new(width, height) |> put(0, 0, keep_w, keep_h, kept) |> expect_all
}

fn splice(line: BitArray, x: Int, w: Int, segment: BitArray) -> BitArray {
  let start = x * bytes_per_pixel
  let length = w * bytes_per_pixel
  let total = bit_array.byte_size(line)
  case
    bit_array.slice(line, 0, start),
    bit_array.slice(line, start + length, total - start - length)
  {
    Ok(before), Ok(after) -> bit_array.concat([before, segment, after])
    _, _ -> line
  }
}

/// A `width` by `height` framebuffer of one colour.
pub fn filled(width: Int, height: Int, pixel: BitArray) -> Framebuffer {
  let width = int.max(width, 0)
  let height = int.max(height, 0)
  let line = native.repeat(pixel, width)
  let rows =
    int.range(0, height, dict.new(), fn(rows, y) { dict.insert(rows, y, line) })
  Framebuffer(width:, height:, rows:, unpainted: dict.new())
}

/// Paints the `w` by `h` area at `x`, `y` with one colour.
pub fn fill(
  framebuffer: Framebuffer,
  x: Int,
  y: Int,
  w: Int,
  h: Int,
  pixel: BitArray,
) -> Framebuffer {
  let w = int.min(w, framebuffer.width - x)
  case w <= 0 || h <= 0 {
    True -> framebuffer
    False -> put(framebuffer, x, y, w, h, native.repeat(pixel, w * h))
  }
}
