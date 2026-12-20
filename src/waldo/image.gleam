//// Screenshots: RGBA pixels, PNG encoding and cropping.

import gleam/bit_array
import gleam/list
import waldo/internal/native
import waldo/internal/protocol/range

/// `pixels` holds `width * height` pixels, row-major with no padding, four
/// bytes each: red, green, blue and alpha (always 255). That is the plain
/// 8-bit RGBA layout image libraries take as raw input, so shrinking or
/// converting a screenshot belongs to them: for example libvips (the
/// `image` and `vix` Hex packages) reads it with
/// `Vix.Vips.Image.new_from_binary(pixels, width, height, 4, :VIPS_FORMAT_UCHAR)`.
///
/// A point `#(x, y)` on a copy shrunk to `small_width` by `small_height` is
/// at `#(x * width / small_width, y * height / small_height)` on the screen.
pub type Image {
  Image(width: Int, height: Int, pixels: BitArray)
}

/// The image as a PNG file (8-bit RGBA, no interlacing).
pub fn to_png(image: Image) -> BitArray {
  let stride = image.width * 4
  let scanlines =
    range.fold(0, image.height, [], fn(acc, row) {
      case bit_array.slice(image.pixels, row * stride, stride) {
        Ok(line) -> [line, <<0>>, ..acc]
        Error(Nil) -> acc
      }
    })
    |> list.reverse
    |> bit_array.concat
  bit_array.concat([
    <<137, 80, 78, 71, 13, 10, 26, 10>>,
    chunk("IHDR", <<image.width:32, image.height:32, 8, 6, 0, 0, 0>>),
    chunk("IDAT", native.compress(scanlines)),
    chunk("IEND", <<>>),
  ])
}

fn chunk(kind: String, data: BitArray) -> BitArray {
  let typed = bit_array.concat([bit_array.from_string(kind), data])
  bit_array.concat([
    <<bit_array.byte_size(data):32>>,
    typed,
    <<native.crc32(typed):32>>,
  ])
}

/// The `w` by `h` area at `x`, `y`; an error when it does not lie wholly
/// inside the image or is empty.
pub fn crop(
  image: Image,
  x: Int,
  y: Int,
  w: Int,
  h: Int,
) -> Result(Image, Nil) {
  case
    x < 0
    || y < 0
    || w <= 0
    || h <= 0
    || x + w > image.width
    || y + h > image.height
  {
    True -> Error(Nil)
    False -> {
      let stride = image.width * 4
      let pixels =
        range.fold(y, y + h, [], fn(acc, row) {
          case bit_array.slice(image.pixels, row * stride + x * 4, w * 4) {
            Ok(segment) -> [segment, ..acc]
            Error(Nil) -> acc
          }
        })
        |> list.reverse
        |> bit_array.concat
      Ok(Image(width: w, height: h, pixels:))
    }
  }
}

/// The red, green and blue values at `x`, `y`.
pub fn pixel(image: Image, x: Int, y: Int) -> Result(#(Int, Int, Int), Nil) {
  case x < 0 || y < 0 || x >= image.width || y >= image.height {
    True -> Error(Nil)
    False ->
      case bit_array.slice(image.pixels, { y * image.width + x } * 4, 4) {
        Ok(<<r, g, b, _>>) -> Ok(#(r, g, b))
        _ -> Error(Nil)
      }
  }
}
