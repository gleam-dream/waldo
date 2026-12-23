//// Rectangle decoders. Each returns the rectangle's pixels, row-major,
//// four bytes per pixel (R G B X), ready for `framebuffer.put`.

import gleam/bit_array
import gleam/dict
import gleam/int
import gleam/list
import waldo/internal/native
import waldo/internal/protocol/framebuffer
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

// --- Tiles -----------------------------------------------------------------

type Tile {
  Tile(w: Int, pixels: BitArray)
}

/// Decodes a `w` by `h` rectangle sent as tiles of at most `size` by `size`,
/// left to right and top to bottom. `tile` decodes one of the given width
/// and height, taking and returning what it carries over to the next.
fn tiles(
  data: BitArray,
  w: Int,
  h: Int,
  size: Int,
  carried: carried,
  tile: fn(BitArray, Int, Int, carried) -> Parse(#(BitArray, carried)),
) -> Parse(BitArray) {
  tile_rows(data, w, h, size, carried, tile, [])
}

fn tile_rows(
  data: BitArray,
  w: Int,
  h: Int,
  size: Int,
  carried: carried,
  tile: fn(BitArray, Int, Int, carried) -> Parse(#(BitArray, carried)),
  rows: List(BitArray),
) -> Parse(BitArray) {
  case h <= 0 {
    True -> Parsed(bit_array.concat(list.reverse(rows)), data)
    False -> {
      let th = int.min(size, h)
      use #(row, carried), data <- wire.then(
        tile_row(data, w, th, size, carried, tile, []),
      )
      tile_rows(data, w, h - size, size, carried, tile, [row, ..rows])
    }
  }
}

fn tile_row(
  data: BitArray,
  w: Int,
  th: Int,
  size: Int,
  carried: carried,
  tile: fn(BitArray, Int, Int, carried) -> Parse(#(BitArray, carried)),
  done: List(Tile),
) -> Parse(#(BitArray, carried)) {
  case w <= 0 {
    True -> Parsed(#(join_tiles(list.reverse(done), th), carried), data)
    False -> {
      let tw = int.min(size, w)
      use #(pixels, carried), data <- wire.then(tile(data, tw, th, carried))
      let done = [Tile(tw, pixels), ..done]
      tile_row(data, w - size, th, size, carried, tile, done)
    }
  }
}

/// Joins tiles of one row, all `th` pixels high, into row-major pixels.
fn join_tiles(tiles: List(Tile), th: Int) -> BitArray {
  int.range(0, th, [], fn(acc, row) {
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

// --- Hextile ---------------------------------------------------------------

const hextile_raw = 1

const hextile_background = 2

const hextile_foreground = 4

const hextile_any_subrects = 8

const hextile_subrects_coloured = 16

/// The colours a tile inherits when it does not set its own.
type Colours {
  Colours(background: BitArray, foreground: BitArray)
}

pub fn hextile(data: BitArray, w: Int, h: Int) -> Parse(BitArray) {
  let black = <<0, 0, 0, 0>>
  tiles(data, w, h, 16, Colours(black, black), hextile_tile)
}

fn hextile_tile(
  data: BitArray,
  tw: Int,
  th: Int,
  colours: Colours,
) -> Parse(#(BitArray, Colours)) {
  case data {
    <<kind, rest:bits>> ->
      case int.bitwise_and(kind, hextile_raw) != 0 {
        True -> {
          use pixels, rest <- wire.then(raw(rest, tw, th))
          Parsed(#(pixels, colours), rest)
        }
        False -> hextile_painted(rest, kind, tw, th, colours)
      }
    _ -> NeedMore
  }
}

fn hextile_painted(
  data: BitArray,
  kind: Int,
  tw: Int,
  th: Int,
  colours: Colours,
) -> Parse(#(BitArray, Colours)) {
  let has = fn(bit) { int.bitwise_and(kind, bit) != 0 }
  let pixel = fn(data, present, inherited) {
    case present, data {
      False, _ -> Parsed(inherited, data)
      True, <<value:bytes-size(4), rest:bits>> -> Parsed(value, rest)
      True, _ -> NeedMore
    }
  }
  use background, data <- wire.then(pixel(
    data,
    has(hextile_background),
    colours.background,
  ))
  use foreground, data <- wire.then(pixel(
    data,
    has(hextile_foreground),
    colours.foreground,
  ))
  let canvas = framebuffer.filled(tw, th, background)
  use canvas, data <- wire.then(case has(hextile_any_subrects), data {
    False, _ -> Parsed(canvas, data)
    True, <<count, rest:bits>> -> {
      let coloured = has(hextile_subrects_coloured)
      hextile_subrects(rest, count, coloured, foreground, canvas)
    }
    True, _ -> NeedMore
  })
  let colours = Colours(background:, foreground:)
  Parsed(#(framebuffer.pixels(canvas), colours), data)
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

// --- ZRLE ------------------------------------------------------------------

/// Decodes inflated ZRLE data covering a `w` by `h` rectangle in 64-pixel
/// tiles. The input is complete, so a shortfall is an error.
pub fn zrle(data: BitArray, w: Int, h: Int) -> Result(BitArray, String) {
  let tile = fn(data, tw, th, _carried) {
    use pixels, rest <- wire.then(zrle_tile(data, tw, th))
    Parsed(#(pixels, Nil), rest)
  }
  case tiles(data, w, h, 64, Nil, tile) {
    Parsed(pixels, _) -> Ok(pixels)
    NeedMore -> Error("truncated ZRLE tile")
    Invalid(reason) -> Error(reason)
  }
}

fn zrle_tile(data: BitArray, tw: Int, th: Int) -> Parse(BitArray) {
  let count = tw * th
  case data {
    <<0, rest:bits>> -> {
      let size = count * 3
      case rest {
        <<pixels:bytes-size(size), rest:bits>> ->
          Parsed(native.rgb_to_rgbx(pixels), rest)
        _ -> NeedMore
      }
    }
    <<1, r, g, b, rest:bits>> ->
      Parsed(native.repeat(<<r, g, b, 0>>, count), rest)
    <<kind, rest:bits>> if kind >= 2 && kind <= 16 -> {
      use colours, rest <- wire.then(palette(rest, kind, []))
      let bits = case kind {
        2 -> 1
        _ if kind <= 4 -> 2
        _ -> 4
      }
      packed(rest, index(colours), bits, tw, th, [])
    }
    <<128, rest:bits>> -> plain_rle(rest, count, [])
    <<kind, rest:bits>> if kind >= 130 -> {
      use colours, rest <- wire.then(palette(rest, kind - 128, []))
      palette_rle(rest, index(colours), count, [])
    }
    <<kind, _:bits>> ->
      Invalid("unsupported ZRLE subencoding " <> int.to_string(kind))
    _ -> NeedMore
  }
}

fn palette(
  data: BitArray,
  remaining: Int,
  acc: List(BitArray),
) -> Parse(List(BitArray)) {
  case remaining, data {
    0, _ -> Parsed(list.reverse(acc), data)
    _, <<r, g, b, rest:bits>> ->
      palette(rest, remaining - 1, [<<r, g, b, 0>>, ..acc])
    _, _ -> NeedMore
  }
}

/// `rows` rows of `tw` palette indices, each row padded to a whole byte.
fn packed(
  data: BitArray,
  lookup: fn(Int) -> Result(BitArray, Nil),
  bits: Int,
  tw: Int,
  rows: Int,
  acc: List(BitArray),
) -> Parse(BitArray) {
  let row_bytes = { tw * bits + 7 } / 8
  case rows, data {
    0, _ -> Parsed(bit_array.concat(list.reverse(acc)), data)
    _, <<line:bytes-size(row_bytes), rest:bits>> ->
      case unpack(line, bits, tw, lookup, acc) {
        Ok(acc) -> packed(rest, lookup, bits, tw, rows - 1, acc)
        Error(Nil) -> Invalid(outside_palette)
      }
    _, _ -> NeedMore
  }
}

fn unpack(
  line: BitArray,
  bits: Int,
  remaining: Int,
  lookup: fn(Int) -> Result(BitArray, Nil),
  acc: List(BitArray),
) -> Result(List(BitArray), Nil) {
  case remaining, line {
    0, _ -> Ok(acc)
    _, <<value:size(bits), rest:bits>> ->
      case lookup(value) {
        Ok(colour) -> unpack(rest, bits, remaining - 1, lookup, [colour, ..acc])
        Error(Nil) -> Error(Nil)
      }
    _, _ -> Ok(acc)
  }
}

fn plain_rle(
  data: BitArray,
  remaining: Int,
  acc: List(BitArray),
) -> Parse(BitArray) {
  case remaining <= 0, data {
    True, _ -> Parsed(bit_array.concat(list.reverse(acc)), data)
    False, <<r, g, b, rest:bits>> -> {
      use length, rest <- wire.then(run_length(rest, 1, remaining))
      let run = native.repeat(<<r, g, b, 0>>, length)
      plain_rle(rest, remaining - length, [run, ..acc])
    }
    False, _ -> NeedMore
  }
}

fn palette_rle(
  data: BitArray,
  lookup: fn(Int) -> Result(BitArray, Nil),
  remaining: Int,
  acc: List(BitArray),
) -> Parse(BitArray) {
  case remaining <= 0, data {
    True, _ -> Parsed(bit_array.concat(list.reverse(acc)), data)
    False, <<repeated:1, value:7, rest:bits>> ->
      case lookup(value), repeated {
        Error(Nil), _ -> Invalid(outside_palette)
        Ok(colour), 0 ->
          palette_rle(rest, lookup, remaining - 1, [colour, ..acc])
        Ok(colour), _ -> {
          use length, rest <- wire.then(run_length(rest, 1, remaining))
          let run = native.repeat(colour, length)
          palette_rle(rest, lookup, remaining - length, [run, ..acc])
        }
      }
    False, _ -> NeedMore
  }
}

/// Run lengths are one plus the sum of bytes up to the first byte below 255.
/// A run ends within the `room` left in its tile.
fn run_length(data: BitArray, total: Int, room: Int) -> Parse(Int) {
  case data {
    <<255, rest:bits>> -> run_length(rest, total + 255, room)
    <<value, _:bits>> if total + value > room ->
      Invalid("ZRLE run past the end of its tile")
    <<value, rest:bits>> -> Parsed(total + value, rest)
    _ -> NeedMore
  }
}

const outside_palette = "ZRLE palette index outside the palette"

fn index(colours: List(BitArray)) -> fn(Int) -> Result(BitArray, Nil) {
  let table =
    list.index_map(colours, fn(colour, i) { #(i, colour) }) |> dict.from_list
  dict.get(table, _)
}
