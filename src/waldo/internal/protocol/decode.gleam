//// Rectangle decoders. Each returns the rectangle's pixels, row-major,
//// four bytes per pixel (R G B X), ready for `framebuffer.put`.

import gleam/bit_array
import gleam/dict
import gleam/int
import gleam/list
import waldo/internal/native
import waldo/internal/protocol/framebuffer
import waldo/internal/protocol/range
import waldo/internal/protocol/wire.{type Parse, Invalid, NeedMore, Parsed}

const bpp = framebuffer.bytes_per_pixel

// --- Raw -------------------------------------------------------------------

pub fn raw(data: BitArray, w: Int, h: Int) -> Parse(BitArray) {
  let size = w * h * bpp
  case data {
    <<pixels:bytes-size(size), rest:bits>> -> Parsed(pixels, rest)
    _ -> NeedMore
  }
}

// --- CopyRect --------------------------------------------------------------

pub fn copy_rect(data: BitArray) -> Parse(#(Int, Int)) {
  case data {
    <<x:16, y:16, rest:bits>> -> Parsed(#(x, y), rest)
    _ -> NeedMore
  }
}

// --- RRE -------------------------------------------------------------------

pub fn rre(data: BitArray, w: Int, h: Int) -> Parse(BitArray) {
  case data {
    <<count:32, background:bytes-size(4), rest:bits>> -> {
      let canvas = framebuffer.filled(w, h, background)
      rre_subrects(rest, count, canvas)
    }
    _ -> NeedMore
  }
}

fn rre_subrects(
  data: BitArray,
  remaining: Int,
  canvas: framebuffer.Framebuffer,
) -> Parse(BitArray) {
  case remaining, data {
    0, _ -> Parsed(framebuffer.pixels(canvas), data)
    _, <<pixel:bytes-size(4), x:16, y:16, sw:16, sh:16, rest:bits>> ->
      rre_subrects(
        rest,
        remaining - 1,
        framebuffer.fill(canvas, x, y, sw, sh, pixel),
      )
    _, _ -> NeedMore
  }
}

// --- Hextile ---------------------------------------------------------------

const hextile_raw = 1

const hextile_background = 2

const hextile_foreground = 4

const hextile_any_subrects = 8

const hextile_subrects_coloured = 16

type Tile {
  Tile(w: Int, h: Int, pixels: BitArray)
}

pub fn hextile(data: BitArray, w: Int, h: Int) -> Parse(BitArray) {
  hextile_bands(data, w, h, 0, <<0, 0, 0, 0>>, <<0, 0, 0, 0>>, [])
}

fn hextile_bands(
  data: BitArray,
  w: Int,
  h: Int,
  y: Int,
  background: BitArray,
  foreground: BitArray,
  bands: List(BitArray),
) -> Parse(BitArray) {
  case y >= h {
    True -> Parsed(bit_array.concat(list.reverse(bands)), data)
    False -> {
      let th = int.min(16, h - y)
      case hextile_band(data, w, th, 0, background, foreground, []) {
        Parsed(#(band, background, foreground), rest) ->
          hextile_bands(rest, w, h, y + 16, background, foreground, [
            band,
            ..bands
          ])
        NeedMore -> NeedMore
        Invalid(reason) -> Invalid(reason)
      }
    }
  }
}

fn hextile_band(
  data: BitArray,
  w: Int,
  th: Int,
  x: Int,
  background: BitArray,
  foreground: BitArray,
  tiles: List(Tile),
) -> Parse(#(BitArray, BitArray, BitArray)) {
  case x >= w {
    True ->
      Parsed(
        #(join_band(list.reverse(tiles), th), background, foreground),
        data,
      )
    False -> {
      let tw = int.min(16, w - x)
      case hextile_tile(data, tw, th, background, foreground) {
        Parsed(#(tile, background, foreground), rest) ->
          hextile_band(rest, w, th, x + 16, background, foreground, [
            tile,
            ..tiles
          ])
        NeedMore -> NeedMore
        Invalid(reason) -> Invalid(reason)
      }
    }
  }
}

fn hextile_tile(
  data: BitArray,
  tw: Int,
  th: Int,
  background: BitArray,
  foreground: BitArray,
) -> Parse(#(Tile, BitArray, BitArray)) {
  case data {
    <<kind, rest:bits>> ->
      case int.bitwise_and(kind, hextile_raw) != 0 {
        True ->
          case raw(rest, tw, th) {
            Parsed(pixels, rest) ->
              Parsed(#(Tile(tw, th, pixels), background, foreground), rest)
            NeedMore -> NeedMore
            Invalid(reason) -> Invalid(reason)
          }
        False -> hextile_painted(rest, kind, tw, th, background, foreground)
      }
    _ -> NeedMore
  }
}

fn hextile_painted(
  data: BitArray,
  kind: Int,
  tw: Int,
  th: Int,
  background: BitArray,
  foreground: BitArray,
) -> Parse(#(Tile, BitArray, BitArray)) {
  let has = fn(bit) { int.bitwise_and(kind, bit) != 0 }
  let pixel = fn(data, present, current) {
    case present, data {
      False, _ -> Ok(#(current, data))
      True, <<value:bytes-size(4), rest:bits>> -> Ok(#(value, rest))
      True, _ -> Error(Nil)
    }
  }
  case pixel(data, has(hextile_background), background) {
    Error(Nil) -> NeedMore
    Ok(#(background, data)) ->
      case pixel(data, has(hextile_foreground), foreground) {
        Error(Nil) -> NeedMore
        Ok(#(foreground, data)) -> {
          let canvas = framebuffer.filled(tw, th, background)
          case has(hextile_any_subrects), data {
            False, _ ->
              Parsed(
                #(
                  Tile(tw, th, framebuffer.pixels(canvas)),
                  background,
                  foreground,
                ),
                data,
              )
            True, <<count, rest:bits>> ->
              case
                hextile_subrects(
                  rest,
                  count,
                  has(hextile_subrects_coloured),
                  foreground,
                  canvas,
                )
              {
                Parsed(canvas, rest) ->
                  Parsed(
                    #(
                      Tile(tw, th, framebuffer.pixels(canvas)),
                      background,
                      foreground,
                    ),
                    rest,
                  )
                NeedMore -> NeedMore
                Invalid(reason) -> Invalid(reason)
              }
            True, _ -> NeedMore
          }
        }
      }
  }
}

fn hextile_subrects(
  data: BitArray,
  remaining: Int,
  coloured: Bool,
  foreground: BitArray,
  canvas: framebuffer.Framebuffer,
) -> Parse(framebuffer.Framebuffer) {
  case remaining, coloured, data {
    0, _, _ -> Parsed(canvas, data)
    _, True, <<colour:bytes-size(4), x:4, y:4, sw:4, sh:4, rest:bits>> ->
      hextile_subrects(
        rest,
        remaining - 1,
        coloured,
        foreground,
        framebuffer.fill(canvas, x, y, sw + 1, sh + 1, colour),
      )
    _, False, <<x:4, y:4, sw:4, sh:4, rest:bits>> ->
      hextile_subrects(
        rest,
        remaining - 1,
        coloured,
        foreground,
        framebuffer.fill(canvas, x, y, sw + 1, sh + 1, foreground),
      )
    _, _, _ -> NeedMore
  }
}

/// Joins tiles of one band, all `th` rows high, into row-major pixels.
fn join_band(tiles: List(Tile), th: Int) -> BitArray {
  range.fold(0, th, [], fn(acc, row) {
    list.fold(tiles, acc, fn(acc, tile) {
      case bit_array.slice(tile.pixels, row * tile.w * bpp, tile.w * bpp) {
        Ok(segment) -> [segment, ..acc]
        Error(Nil) -> acc
      }
    })
  })
  |> list.reverse
  |> bit_array.concat
}

// --- ZRLE ------------------------------------------------------------------

/// Decodes inflated ZRLE data covering a `w` by `h` rectangle in 64-pixel
/// tiles. The input is complete, so a shortfall is an error.
pub fn zrle(data: BitArray, w: Int, h: Int) -> Result(BitArray, String) {
  zrle_bands(data, w, h, 0, [])
}

fn zrle_bands(
  data: BitArray,
  w: Int,
  h: Int,
  y: Int,
  bands: List(BitArray),
) -> Result(BitArray, String) {
  case y >= h {
    True -> Ok(bit_array.concat(list.reverse(bands)))
    False -> {
      let th = int.min(64, h - y)
      case zrle_band(data, w, th, 0, []) {
        Ok(#(band, rest)) -> zrle_bands(rest, w, h, y + 64, [band, ..bands])
        Error(reason) -> Error(reason)
      }
    }
  }
}

fn zrle_band(
  data: BitArray,
  w: Int,
  th: Int,
  x: Int,
  tiles: List(Tile),
) -> Result(#(BitArray, BitArray), String) {
  case x >= w {
    True -> Ok(#(join_band(list.reverse(tiles), th), data))
    False -> {
      let tw = int.min(64, w - x)
      case zrle_tile(data, tw, th) {
        Ok(#(pixels, rest)) ->
          zrle_band(rest, w, th, x + 64, [Tile(tw, th, pixels), ..tiles])
        Error(reason) -> Error(reason)
      }
    }
  }
}

const truncated = "truncated ZRLE tile"

fn zrle_tile(
  data: BitArray,
  tw: Int,
  th: Int,
) -> Result(#(BitArray, BitArray), String) {
  let count = tw * th
  case data {
    <<0, rest:bits>> -> {
      let size = count * 3
      case rest {
        <<pixels:bytes-size(size), rest:bits>> ->
          Ok(#(native.rgb_to_rgbx(pixels), rest))
        _ -> Error(truncated)
      }
    }
    <<1, r, g, b, rest:bits>> ->
      Ok(#(native.repeat(<<r, g, b, 0>>, count), rest))
    <<kind, rest:bits>> if kind >= 2 && kind <= 16 ->
      case palette(rest, kind, []) {
        Ok(#(colours, rest)) -> packed(rest, colours, kind, tw, th)
        Error(reason) -> Error(reason)
      }
    <<128, rest:bits>> -> plain_rle(rest, count, [])
    <<kind, rest:bits>> if kind >= 130 ->
      case palette(rest, kind - 128, []) {
        Ok(#(colours, rest)) -> palette_rle(rest, colours, count, [])
        Error(reason) -> Error(reason)
      }
    <<kind, _:bits>> ->
      Error("unsupported ZRLE subencoding " <> int.to_string(kind))
    _ -> Error(truncated)
  }
}

fn palette(
  data: BitArray,
  remaining: Int,
  acc: List(BitArray),
) -> Result(#(List(BitArray), BitArray), String) {
  case remaining, data {
    0, _ -> Ok(#(list.reverse(acc), data))
    _, <<r, g, b, rest:bits>> ->
      palette(rest, remaining - 1, [<<r, g, b, 0>>, ..acc])
    _, _ -> Error(truncated)
  }
}

fn packed(
  data: BitArray,
  colours: List(BitArray),
  size: Int,
  tw: Int,
  th: Int,
) -> Result(#(BitArray, BitArray), String) {
  let bits = case size {
    2 -> 1
    _ if size <= 4 -> 2
    _ -> 4
  }
  let row_bytes = { tw * bits + 7 } / 8
  let lookup = index(colours)
  range.fold(0, th, Ok(#([], data)), fn(state, _row) {
    case state {
      Error(reason) -> Error(reason)
      Ok(#(acc, data)) ->
        case data {
          <<line:bytes-size(row_bytes), rest:bits>> ->
            Ok(#(unpack(line, bits, tw, lookup, acc), rest))
          _ -> Error(truncated)
        }
    }
  })
  |> result_map(fn(pair) { #(bit_array.concat(list.reverse(pair.0)), pair.1) })
}

fn unpack(
  line: BitArray,
  bits: Int,
  remaining: Int,
  lookup: fn(Int) -> BitArray,
  acc: List(BitArray),
) -> List(BitArray) {
  case remaining, line {
    0, _ -> acc
    _, <<value:size(bits), rest:bits>> ->
      unpack(rest, bits, remaining - 1, lookup, [lookup(value), ..acc])
    _, _ -> acc
  }
}

fn plain_rle(
  data: BitArray,
  remaining: Int,
  acc: List(BitArray),
) -> Result(#(BitArray, BitArray), String) {
  case remaining <= 0, data {
    True, _ -> Ok(#(bit_array.concat(list.reverse(acc)), data))
    False, <<r, g, b, rest:bits>> ->
      case run_length(rest, 1) {
        Ok(#(length, rest)) ->
          plain_rle(rest, remaining - length, [
            native.repeat(<<r, g, b, 0>>, int.min(length, remaining)),
            ..acc
          ])
        Error(reason) -> Error(reason)
      }
    False, _ -> Error(truncated)
  }
}

fn palette_rle(
  data: BitArray,
  colours: List(BitArray),
  remaining: Int,
  acc: List(BitArray),
) -> Result(#(BitArray, BitArray), String) {
  let lookup = index(colours)
  palette_rle_loop(data, lookup, remaining, acc)
}

fn palette_rle_loop(
  data: BitArray,
  lookup: fn(Int) -> BitArray,
  remaining: Int,
  acc: List(BitArray),
) -> Result(#(BitArray, BitArray), String) {
  case remaining <= 0, data {
    True, _ -> Ok(#(bit_array.concat(list.reverse(acc)), data))
    False, <<0:1, value:7, rest:bits>> ->
      palette_rle_loop(rest, lookup, remaining - 1, [lookup(value), ..acc])
    False, <<1:1, value:7, rest:bits>> ->
      case run_length(rest, 1) {
        Ok(#(length, rest)) ->
          palette_rle_loop(rest, lookup, remaining - length, [
            native.repeat(lookup(value), int.min(length, remaining)),
            ..acc
          ])
        Error(reason) -> Error(reason)
      }
    False, _ -> Error(truncated)
  }
}

/// Run lengths are one plus the sum of bytes up to the first byte below 255.
fn run_length(data: BitArray, total: Int) -> Result(#(Int, BitArray), String) {
  case data {
    <<255, rest:bits>> -> run_length(rest, total + 255)
    <<value, rest:bits>> -> Ok(#(total + value, rest))
    _ -> Error(truncated)
  }
}

fn index(colours: List(BitArray)) -> fn(Int) -> BitArray {
  let table =
    list.index_map(colours, fn(colour, i) { #(i, colour) }) |> dict.from_list
  fn(i) {
    case dict.get(table, i) {
      Ok(colour) -> colour
      Error(Nil) -> <<0, 0, 0, 0>>
    }
  }
}

fn result_map(result: Result(a, e), with: fn(a) -> b) -> Result(b, e) {
  case result {
    Ok(value) -> Ok(with(value))
    Error(error) -> Error(error)
  }
}
