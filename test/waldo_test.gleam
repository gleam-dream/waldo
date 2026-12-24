import gleam/bit_array
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit
import waldo
import waldo/config.{
  Account, Config, Disabled, NoCredentials, Opportunistic, Password, Required,
  SystemCertificates, Unverified,
}
import waldo/error
import waldo/event
import waldo/image.{Image}
import waldo/internal/handshake
import waldo/internal/native
import waldo/internal/protocol/decode
import waldo/internal/protocol/framebuffer
import waldo/internal/protocol/wire.{NeedMore, Parsed}
import waldo/internal/session
import waldo/key

pub fn main() -> Nil {
  gleeunit.main()
}

const red = <<255, 0, 0, 0>>

const green = <<0, 255, 0, 0>>

const blue = <<0, 0, 255, 0>>

// --- Client messages -------------------------------------------------------

pub fn pointer_event_clamps_coordinates_test() {
  assert wire.pointer_event(1, -5, 70_000) == <<5, 1, 0:16, 65_535:16>>
}

pub fn key_event_test() {
  assert wire.key_event(True, 0xff0d) == <<4, 1, 0:16, 0xff0d:32>>
  assert wire.key_event(False, 0x61) == <<4, 0, 0:16, 0x61:32>>
}

pub fn set_encodings_writes_signed_numbers_test() {
  assert wire.set_encodings([16, -223]) == <<2, 0, 2:16, 16:32, 0xffffff21:32>>
}

pub fn cut_text_replaces_characters_outside_latin1_test() {
  assert wire.client_cut_text("é€") == <<6, 0, 0, 0, 2:32, 0xe9, "?":utf8>>
}

pub fn set_desktop_size_test() {
  let screen = wire.Screen(id: 7, x: 0, y: 0, w: 1024, h: 768, flags: 0)
  assert wire.set_desktop_size(1024, 768, [screen])
    == <<
      251,
      0,
      1024:16,
      768:16,
      1,
      0,
      7:32,
      0:16,
      0:16,
      1024:16,
      768:16,
      0:32,
    >>
}

// --- Server messages -------------------------------------------------------

pub fn server_message_waits_for_whole_cut_text_test() {
  assert wire.server_message(<<3, 0, 0, 0, 5:32, "hel":utf8>>) == NeedMore
  assert wire.server_message(<<3, 0, 0, 0, 5:32, "hello":utf8, 2>>)
    == Parsed(wire.CutText("hello"), <<2>>)
}

pub fn server_message_reads_latin1_cut_text_test() {
  assert wire.server_message(<<3, 0, 0, 0, 1:32, 0xe9>>)
    == Parsed(wire.CutText("é"), <<>>)
}

pub fn server_message_skips_colour_map_test() {
  assert wire.server_message(<<1, 0, 0:16, 1:16, 1:48, 2>>)
    == Parsed(wire.ColourMapEntries, <<2>>)
}

pub fn server_message_rejects_unknown_type_test() {
  let assert wire.Invalid(_) = wire.server_message(<<99>>)
}

pub fn rectangle_header_reads_negative_encodings_test() {
  assert wire.rectangle_header(<<1:16, 2:16, 3:16, 4:16, 0xffffff21:32>>)
    == Parsed(wire.RectangleHeader(1, 2, 3, 4, -223), <<>>)
}

// --- Decoders --------------------------------------------------------------

pub fn raw_waits_for_all_pixels_test() {
  assert decode.raw(<<red:bits>>, 2, 1) == NeedMore
  assert decode.raw(<<red:bits, blue:bits, 9>>, 2, 1)
    == Parsed(<<red:bits, blue:bits>>, <<9>>)
}

pub fn screen_layout_test() {
  let first = <<2, 0:24, 1:32, 2:16, 3:16, 4:16, 5:16, 6:32>>
  let second = <<7:32, 8:16, 9:16, 10:16, 11:16, 12:32>>
  let screens = [
    wire.Screen(id: 1, x: 2, y: 3, w: 4, h: 5, flags: 6),
    wire.Screen(id: 7, x: 8, y: 9, w: 10, h: 11, flags: 12),
  ]
  assert wire.screens(<<first:bits, second:bits, 9>>) == Parsed(screens, <<9>>)
  assert wire.screens(first) == NeedMore
}

pub fn copy_rect_test() {
  assert decode.copy_rect(<<1:16, 2:16, 9>>) == Parsed(#(1, 2), <<9>>)
  assert decode.copy_rect(<<1:16, 2>>) == NeedMore
}

pub fn rre_paints_subrectangles_test() {
  // 3 by 2 red, with a 1 by 2 blue column at x = 1.
  let data = <<1:32, red:bits, blue:bits, 1:16, 0:16, 1:16, 2:16>>
  assert decode.rre(data, 3, 2)
    == Parsed(bit_array.concat([red, blue, red, red, blue, red]), <<>>)
  let assert <<short:bytes-size(19), _:bits>> = data
  assert decode.rre(short, 3, 2) == NeedMore
}

pub fn hextile_keeps_background_across_tiles_test() {
  // 17 by 1: two tiles. The first sets a green background and paints one
  // blue pixel; the second inherits the green background.
  let data = <<14, green:bits, blue:bits, 1, 0x00, 0x00, 0>>
  let expected = bit_array.concat([blue, ..list.repeat(green, 16)])
  assert decode.hextile(data, 17, 1) == Parsed(expected, <<>>)
}

pub fn hextile_coloured_subrects_and_raw_tiles_test() {
  // 2 by 1 coloured subrect tile, then needs more data when truncated.
  let data = <<26, red:bits, 1, blue:bits, 0x10, 0x00>>
  assert decode.hextile(data, 2, 1)
    == Parsed(bit_array.concat([red, blue]), <<>>)
  assert decode.hextile(<<1, red:bits>>, 2, 1) == NeedMore
  assert decode.hextile(<<1, red:bits, blue:bits>>, 2, 1)
    == Parsed(bit_array.concat([red, blue]), <<>>)
}

pub fn hextile_walks_rows_of_tiles_and_carries_colours_test() {
  // 17 by 17: a red tile, one pixel wide green, then a row that inherits
  // green, and a raw blue corner.
  let data = <<2, red:bits, 2, green:bits, 0, 1, blue:bits, 9>>
  let expected =
    list.flatten([
      list.repeat(bit_array.concat([native.repeat(red, 16), green]), 16),
      [native.repeat(green, 16), blue],
    ])
  assert decode.hextile(data, 17, 17)
    == Parsed(bit_array.concat(expected), <<9>>)
  // Every shorter input asks for more.
  let assert <<short:bytes-size(14), _:bits>> = data
  assert decode.hextile(short, 17, 17) == NeedMore
}

pub fn zrle_walks_rows_of_tiles_test() {
  // 65 by 65: red, green, blue and a raw red corner.
  let data = <<1, 255, 0, 0, 1, 0, 255, 0, 1, 0, 0, 255, 0, 255, 0, 0>>
  let expected =
    list.flatten([
      list.repeat(bit_array.concat([native.repeat(red, 64), green]), 64),
      [native.repeat(blue, 64), red],
    ])
  assert decode.zrle(data, 65, 65) == Ok(bit_array.concat(expected))
}

pub fn zrle_refuses_what_does_not_fit_test() {
  let index = Error("ZRLE palette index outside the palette")
  let three = <<1, 1, 1, 2, 2, 2, 3, 3, 3>>
  // Packed two bits a pixel, the last index of three and one too many.
  assert decode.zrle(<<3, three:bits, 0b10000000>>, 1, 1) == Ok(<<3, 3, 3, 0>>)
  assert decode.zrle(<<3, three:bits, 0b11000000>>, 1, 1) == index
  // In runs, alone and repeated.
  assert decode.zrle(<<131, three:bits, 3>>, 1, 1) == index
  assert decode.zrle(<<131, three:bits, 0x83, 0>>, 1, 1) == index

  let run = Error("ZRLE run past the end of its tile")
  assert decode.zrle(<<128, 1, 1, 1, 1>>, 2, 1)
    == Ok(<<1, 1, 1, 0, 1, 1, 1, 0>>)
  assert decode.zrle(<<128, 1, 1, 1, 2>>, 2, 1) == run
  assert decode.zrle(<<131, three:bits, 0, 0x81, 1>>, 2, 1) == run
}

pub fn zrle_errors_test() {
  let truncated = Error("truncated ZRLE tile")
  assert decode.zrle(<<>>, 1, 1) == truncated
  assert decode.zrle(<<0, 1, 2>>, 2, 1) == truncated
  assert decode.zrle(<<2, 1, 1, 1>>, 2, 1) == truncated
  assert decode.zrle(<<2, 1, 1, 1, 2, 2, 2>>, 2, 1) == truncated
  assert decode.zrle(<<128, 1, 1, 1, 255>>, 2, 1) == truncated
  assert decode.zrle(<<130, 1, 1, 1, 2, 2, 2, 0x81>>, 2, 1) == truncated
  assert decode.zrle(<<17>>, 1, 1) == Error("unsupported ZRLE subencoding 17")
  assert decode.zrle(<<129>>, 1, 1) == Error("unsupported ZRLE subencoding 129")
}

pub fn zrle_solid_and_raw_tiles_test() {
  // 65 by 1: a solid 64-pixel tile, then a raw 1-pixel tile.
  let data = <<1, 0, 255, 0, 0, 0, 0, 255>>
  let assert Ok(pixels) = decode.zrle(data, 65, 1)
  assert pixels == bit_array.concat([native.repeat(green, 64), blue])
}

pub fn zrle_packed_palette_test() {
  // 4 by 1 with a two-colour palette: indices 0 1 1 0 in one byte.
  let data = <<2, 255, 0, 0, 0, 0, 255, 0b01100000>>
  assert decode.zrle(data, 4, 1) == Ok(bit_array.concat([red, blue, blue, red]))
}

pub fn zrle_plain_rle_test() {
  // One 64 by 5 tile: a run of 319 red (1 + 255 + 63) then one blue.
  let data = <<128, 255, 0, 0, 255, 63, 0, 0, 255, 0>>
  let assert Ok(pixels) = decode.zrle(data, 64, 5)
  assert pixels == bit_array.concat([native.repeat(red, 319), blue])
}

pub fn zrle_palette_rle_test() {
  // Palette red, blue: a single red, then blue run of 3.
  let data = <<130, 255, 0, 0, 0, 0, 255, 0, 0x81, 2>>
  assert decode.zrle(data, 4, 1)
    == Ok(bit_array.concat([red, blue, blue, blue]))
}

pub fn zrle_reports_truncation_test() {
  let assert Error(_) = decode.zrle(<<0, 1, 2>>, 2, 1)
}

// --- Framebuffer -----------------------------------------------------------

pub fn framebuffer_put_clips_to_the_screen_test() {
  let fb =
    framebuffer.new(2, 2)
    |> framebuffer.put(1, 1, 2, 2, bit_array.concat([red, red, red, red]))
  assert framebuffer.pixels(fb)
    == bit_array.concat([<<0:32>>, <<0:32>>, <<0:32>>, red])
}

pub fn framebuffer_put_below_the_screen_changes_nothing_test() {
  let fb = framebuffer.filled(1, 2, green)
  assert framebuffer.put(fb, 0, 2, 1, 1, red) == fb
  assert framebuffer.put(fb, 0, 9, 1, 3, bit_array.concat([red, red, red]))
    == fb
}

/// Every way to paint a row of four pixels in three goes.
pub fn framebuffer_is_painted_once_every_pixel_is_test() {
  let columns = [0, 1, 2, 3]
  let spans =
    list.flat_map(columns, fn(from) {
      list.filter(columns, fn(to) { to >= from })
      |> list.map(fn(to) { #(from, to) })
    })
  let blank = framebuffer.new(4, 1) |> framebuffer.expect_all
  use first <- list.each(spans)
  use second <- list.each(spans)
  use third <- list.each(spans)
  let goes = [first, second, third]
  let fb =
    list.fold(goes, blank, fn(fb, span) {
      let w = span.1 - span.0 + 1
      framebuffer.put(fb, span.0, 0, w, 1, <<0:size(w)-unit(32)>>)
    })
  let whole =
    list.all(columns, fn(column) {
      list.any(goes, fn(span) { span.0 <= column && column <= span.1 })
    })
  assert framebuffer.is_painted(fb) == whole
}

pub fn framebuffer_copy_test() {
  let assert Ok(fb) =
    framebuffer.new(3, 1)
    |> framebuffer.put(0, 0, 1, 1, blue)
    |> framebuffer.copy(0, 0, 2, 0, 1, 1)
  assert framebuffer.pixels(fb) == bit_array.concat([blue, <<0:32>>, blue])
}

pub fn framebuffer_resize_keeps_overlap_test() {
  let fb =
    framebuffer.filled(2, 1, green)
    |> framebuffer.resize(3, 1)
  assert framebuffer.pixels(fb) == bit_array.concat([green, green, <<0:32>>])
}

// --- Keys ------------------------------------------------------------------

pub fn text_becomes_keys_test() {
  let keysyms = fn(text) {
    key.text(text) |> result.map(list.map(_, key.keysym))
  }
  assert keysyms("aé€\n") == Ok([0x61, 0xe9, 0x010020ac, 0xff0d])
  assert keysyms("") == Ok([])
  // Characters up to U+00FF are their own number.
  assert keysyms("\u{a0}\u{ff}\u{100}") == Ok([0xa0, 0xff, 0x01000100])
  // A Windows line end is one Enter; an accent of its own is a key of its own.
  assert keysyms("\r\n\r\t") == Ok([0xff0d, 0xff0d, 0xff09])
  assert keysyms("e\u{301}") == Ok([0x65, 0x01000301])
  // Whether the server can type these is not known here.
  assert keysyms("👍\u{200b}") == Ok([0x0101f44d, 0x0100200b])
  assert key.text("a\u{1}b\u{2}") == Error("\u{1}")
}

pub fn parse_chords_test() {
  let assert Ok(t) = key.character("t")
  let assert Ok(upper_c) = key.character("C")
  let assert Ok(plus) = key.character("+")
  let assert Ok(f) = key.character("f")
  assert key.parse("ctrl+shift+t") == Ok([key.control, key.shift, t])
  assert key.parse("Cmd+C") == Ok([key.super, upper_c])
  assert key.parse("alt+F4") == Ok([key.alt, key.f4])
  assert key.parse("ctrl+plus") == Ok([key.control, plus])
  assert key.parse("+") == Ok([plus])
  assert key.parse("f") == Ok([f])
  // The order written is the order pressed.
  let assert Ok(c) = key.character("c")
  assert key.parse("c+ctrl") == Ok([c, key.control])
}

/// `+` separates the keys and is a key itself.
pub fn a_plus_at_the_end_of_a_chord_is_a_key_test() {
  let assert Ok(plus) = key.character("+")
  assert key.parse("ctrl++") == Ok([key.control, plus])
  assert key.parse(" ctrl + + ") == Ok([key.control, plus])
}

pub fn a_chord_that_names_no_key_says_why_test() {
  assert key.parse("ctrl+ Banana") == Error(key.UnknownKey("Banana"))
  assert key.parse("F0") == Error(key.UnknownKey("F0"))
  assert key.parse("F36") == Error(key.UnknownKey("F36"))
  list.each(["", "  ", "ctrl+", "+ctrl", "ctrl++c", "++"], fn(chord) {
    assert key.parse(chord) == Error(key.EmptyChord)
  })
}

/// The numbers are those of X11's keysymdef.h.
pub fn every_named_key_has_its_number_test() {
  [
    #(key.enter, ["enter", "return"], 0xff0d),
    #(key.tab, ["tab"], 0xff09),
    #(key.escape, ["escape", "esc"], 0xff1b),
    #(key.backspace, ["backspace"], 0xff08),
    #(key.delete, ["delete", "del"], 0xffff),
    #(key.insert, ["insert", "ins"], 0xff63),
    #(key.space, ["space"], 0x20),
    #(key.home, ["home"], 0xff50),
    #(key.end, ["end"], 0xff57),
    #(key.page_up, ["pageup", "pgup"], 0xff55),
    #(key.page_down, ["pagedown", "pgdn"], 0xff56),
    #(key.up, ["up"], 0xff52),
    #(key.down, ["down"], 0xff54),
    #(key.left, ["left"], 0xff51),
    #(key.right, ["right"], 0xff53),
    #(key.shift, ["shift"], 0xffe1),
    #(key.control, ["control", "ctrl"], 0xffe3),
    #(key.alt, ["alt", "option", "opt"], 0xffe9),
    #(key.super, ["super", "win", "windows", "cmd", "command"], 0xffeb),
    #(key.meta, ["meta"], 0xffe7),
    #(key.caps_lock, ["capslock"], 0xffe5),
    #(key.print_screen, ["printscreen", "print"], 0xff61),
    #(key.menu, ["menu"], 0xff67),
    #(key.f1, ["f1"], 0xffbe),
    #(key.f2, ["f2"], 0xffbf),
    #(key.f3, ["f3"], 0xffc0),
    #(key.f4, ["f4"], 0xffc1),
    #(key.f5, ["f5"], 0xffc2),
    #(key.f6, ["f6"], 0xffc3),
    #(key.f7, ["f7"], 0xffc4),
    #(key.f8, ["f8"], 0xffc5),
    #(key.f9, ["f9"], 0xffc6),
    #(key.f10, ["f10"], 0xffc7),
    #(key.f11, ["f11"], 0xffc8),
    #(key.f12, ["f12"], 0xffc9),
  ]
  |> list.each(fn(row) {
    let #(named, names, number) = row
    assert key.keysym(named) == number
    list.each(names, fn(name) {
      assert key.parse(name) == Ok([named])
      assert key.parse(string.uppercase(name)) == Ok([named])
    })
  })
}

/// Few keyboards have these, so they have no constants.
pub fn a_chord_can_name_the_keys_f13_to_f35_test() {
  let keysyms =
    list.map(["F13", "f24", "F35"], fn(name) {
      key.parse(name) |> result.map(list.map(_, key.keysym))
    })
  assert keysyms == [Ok([0xffca]), Ok([0xffd5]), Ok([0xffe0])]
}

pub fn a_character_key_is_one_character_test() {
  assert key.character("é") |> result.map(key.keysym) == Ok(0xe9)
  assert key.character("") == Error(Nil)
  assert key.character("ab") == Error(Nil)
  assert key.character("\r\n") == Error(Nil)
  assert key.character("e\u{301}") == Error(Nil)
}

/// However a key is made, it is the same value.
pub fn one_key_is_one_value_test() {
  assert key.character("\n") == Ok(key.enter)
  assert key.character("\r") == Ok(key.enter)
  assert key.character("\t") == Ok(key.tab)
  assert key.character("\u{8}") == Ok(key.backspace)
  assert key.character("\u{1b}") == Ok(key.escape)
  assert key.character("\u{7f}") == Ok(key.delete)
  assert key.character(" ") == Ok(key.space)
  assert key.from_keysym(0xff0d) == Ok(key.enter)
  assert key.from_keysym(0x61) == key.character("a")
  assert key.from_keysym(0x010020ac) == key.character("€")
}

pub fn a_control_character_without_a_key_is_refused_test() {
  list.each([0x00, 0x01, 0x07, 0x0b, 0x1f, 0x80, 0x9f], fn(value) {
    let assert Ok(codepoint) = string.utf_codepoint(value)
    assert key.character(string.from_utf_codepoints([codepoint])) == Error(Nil)
  })
}

/// The ranges are checked, not whether X11 names a key there.
pub fn a_number_outside_the_keysym_ranges_is_refused_test() {
  let refused = [
    -1, 0, 0x1f, 0x7f, 0x9f, 0x10000, 0xffffff, 0x01000000, 0x010000ff,
    0x0100d800, 0x0100dfff, 0x01110000, 0x01ffffff, 0x02000000, 0x0fffffff,
    0x20000000,
  ]
  list.each(refused, fn(value) {
    assert key.from_keysym(value) == Error(Nil)
  })
  let accepted = [
    0x20, 0x7e, 0xa0, 0xffff, 0x01000100, 0x0100d7ff, 0x0100e000, 0x0110ffff,
    0x10000000, 0x1008ff13, 0x1fffffff,
  ]
  list.each(accepted, fn(value) {
    assert key.from_keysym(value) |> result.map(key.keysym) == Ok(value)
  })
}

// --- Security choice -------------------------------------------------------

pub fn choose_types_prefers_vencrypt_when_opportunistic_test() {
  assert handshake.choose_types([1, 2, 19], Password("x"), Opportunistic)
    == [19, 2, 1]
}

pub fn choose_types_uses_apple_for_accounts_test() {
  assert handshake.choose_types([2, 30], Account("u", "p"), Opportunistic)
    == [30, 2]
  assert handshake.choose_types([2, 30], Password("p"), Opportunistic) == [2]
}

pub fn choose_types_required_takes_only_vencrypt_test() {
  assert handshake.choose_types([1, 2, 30], Password("x"), Required(Unverified))
    == []
}

pub fn choose_types_without_credentials_needs_none_test() {
  assert handshake.choose_types([2], NoCredentials, Opportunistic) == []
}

pub fn choose_subtypes_test() {
  let offered = [1, 2, 256, 257, 258, 259, 260, 261, 262]
  assert handshake.choose_subtypes(offered, Password("x"), Opportunistic)
    == [261, 258, 2]
  assert handshake.choose_subtypes(offered, Password("x"), Disabled) == [2]
  assert handshake.choose_subtypes(
      offered,
      Account("u", "p"),
      Required(SystemCertificates),
    )
    == [262, 261]
  assert handshake.choose_subtypes(offered, NoCredentials, Required(Unverified))
    == [260, 257]
}

pub fn vnc_response_reverses_key_bits_test() {
  // The key for "a" (0x61 = 0b01100001) is 0b10000110 = 0x86, zero-padded.
  let challenge = <<0:128>>
  assert handshake.vnc_response("a", challenge)
    == native.des_ecb_encrypt(<<0x86, 0:56>>, challenge)
  assert handshake.vnc_response("abcdefghij", challenge)
    == handshake.vnc_response("abcdefgh", challenge)
}

// --- Images ----------------------------------------------------------------

pub fn png_has_signature_and_header_test() {
  let png = image.to_png(Image(1, 1, <<1, 2, 3, 255>>))
  let assert <<
    137,
    80,
    78,
    71,
    13,
    10,
    26,
    10,
    13:32,
    "IHDR":utf8,
    1:32,
    1:32,
    8,
    6,
    0,
    0,
    0,
    _crc:32,
    _:bits,
  >> = png
}

pub fn crop_and_pixel_test() {
  let picture =
    Image(2, 2, <<1, 1, 1, 255, 2, 2, 2, 255, 3, 3, 3, 255, 4, 4, 4, 255>>)
  assert image.crop(picture, 1, 1, 1, 1) == Ok(Image(1, 1, <<4, 4, 4, 255>>))
  assert image.crop(picture, 1, 1, 2, 1) == Error(Nil)
  assert image.pixel(picture, 0, 1) == Ok(#(3, 3, 3))
}

// --- Still-screen waits ----------------------------------------------------

pub fn still_verdict_test() {
  // Still once the quiet period passed before the deadline, even when the
  // check runs late.
  assert session.still_verdict(Some(0), 300, 5000, 300) == Some(True)
  assert session.still_verdict(Some(0), 300, 5000, 9000) == Some(True)
  // Waiting while neither is due.
  assert session.still_verdict(Some(0), 300, 5000, 299) == None
  // The deadline comes first: kept changing, however late the check.
  assert session.still_verdict(Some(0), 301, 300, 300) == Some(False)
  assert session.still_verdict(Some(0), 301, 300, 302) == Some(False)
  // A recent change moves the quiet period past the deadline.
  assert session.still_verdict(Some(4900), 300, 5000, 5000) == Some(False)
  // Never still while something is to come, not even for no time at all.
  assert session.still_verdict(None, 0, 5000, 300) == None
  assert session.still_verdict(None, 0, 5000, 5000) == Some(False)
}

@external(erlang, "scripted_server_ffi", "split_update")
fn serve_split_update(before: Int, between: Int) -> Int

pub fn a_rectangle_restarts_the_quiet_period_before_its_update_ends_test() {
  // The first rectangle lands 700 ms into a 1200 ms quiet period and the
  // second 700 ms after it, so the screen is never quiet for 1200 ms before
  // the update ends. Either may be 500 ms late on a busy machine.
  let port = serve_split_update(700, 700)
  let assert Ok(desktop) =
    waldo.connect(Config(..config.new("127.0.0.1"), port:))
  let start = native.monotonic_ms()
  assert waldo.wait_until_still(desktop, 1200, 4500) == Ok(waldo.Still)
  assert native.monotonic_ms() - start >= 2600
  waldo.close(desktop)
}

// --- Connections -----------------------------------------------------------

@external(erlang, "scripted_server_ffi", "idle")
fn serve_idle() -> Int

@external(erlang, "scripted_server_ffi", "bells")
fn serve_bells(count: Int) -> Int

@external(erlang, "scripted_server_ffi", "stalled_tls")
fn serve_stalled_tls() -> Int

pub fn a_tcp_connect_that_runs_out_of_time_is_a_timeout_test() {
  let port = serve_idle()
  assert waldo.connect(
      Config(..config.new("127.0.0.1"), port:, connect_timeout: 0),
    )
    == Error(error.Timeout)
}

pub fn the_connect_timeout_covers_the_tls_handshake_test() {
  let port = serve_stalled_tls()
  let start = native.monotonic_ms()
  assert waldo.connect(
      Config(..config.new("127.0.0.1"), port:, connect_timeout: 300),
    )
    == Error(error.Timeout)
  // Starting the connection process is given up 1000 ms after the connect
  // timeout, so a login that ends by itself ends before that.
  assert native.monotonic_ms() - start < 1000
}

pub fn a_named_subscriber_that_exited_is_forgotten_test() {
  let port = serve_idle()
  let assert Ok(desktop) =
    waldo.connect(Config(..config.new("127.0.0.1"), port:))
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)

  let subscribed = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let name = process.new_name("waldo_subscriber")
      let assert Ok(Nil) = process.register(process.self(), name)
      let assert Ok(Nil) = waldo.subscribe(desktop, process.named_subject(name))
      process.send(subscribed, Nil)
    })
  let monitor = process.monitor(pid)
  let assert Ok(Nil) = process.receive(subscribed, 1000)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)

  // The newest subscriber is told first; the one still there hears of the
  // close only if the connection survives telling the other.
  waldo.close(desktop)
  let assert Ok(event.Disconnected(_)) = process.receive(events, 1000)
}

// --- Names that come and go -------------------------------------------------

// A name can be released between finding its process and sending to it. One
// process releases and retakes the name without pause, so that thousands of
// sends are sure to meet the gap.
const sends = 2000

pub fn an_event_for_a_name_released_before_the_send_is_dropped_test() {
  let port = serve_bells(sends)
  let assert Ok(desktop) =
    waldo.connect(Config(..config.new("127.0.0.1"), port:))
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let name = process.new_name("waldo_flickering_subscriber")
  use <- while_flickering(name, fn() {
    let assert Ok(Nil) = waldo.subscribe(desktop, process.named_subject(name))
    Nil
  })

  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert count_bells(events, 0) == sends
  waldo.close(desktop)
}

pub fn a_call_to_a_name_released_before_the_send_is_disconnected_test() {
  let name = process.new_name("waldo_flickering_connection")
  use <- while_flickering(name, fn() { Nil })
  use <- repeat(sends)
  // Found, the process never answers.
  case waldo.info(waldo.with_timeout(waldo.named(name), 0)) {
    Error(error.Timeout) -> Nil
    other -> {
      assert other == Error(error.Disconnected("the connection is not running"))
      Nil
    }
  }
}

pub fn unsubscribing_from_a_name_released_before_the_send_does_nothing_test() {
  let name = process.new_name("waldo_flickering_connection")
  let events = process.new_subject()
  use <- while_flickering(name, fn() { Nil })
  use <- repeat(sends)
  waldo.unsubscribe(waldo.with_timeout(waldo.named(name), 0), events)
}

pub fn every_handle_starts_with_ten_seconds_test() {
  let name = process.new_name("waldo_default_timeout")
  let desktop = waldo.named(name)
  assert desktop == waldo.with_timeout(desktop, 10_000)

  // Nothing listens on this port; the process starts and tries again later.
  let config = Config(..config.new("127.0.0.1"), port: 1)
  let assert Ok(started) = waldo.supervised(config, name).start()
  process.unlink(started.pid)
  assert started.data == desktop
  waldo.close(desktop)
}

pub fn a_handle_waits_for_its_own_timeout_test() {
  let name = process.new_name("waldo_silent")
  let silent = process.spawn_unlinked(fn() { process.sleep_forever() })
  let assert Ok(Nil) = process.register(silent, name)
  let desktop = waldo.named(name) |> waldo.with_timeout(200)

  let start = native.monotonic_ms()
  assert waldo.wait_until_still(desktop, 10, 100) == Error(error.Timeout)
  let waited = native.monotonic_ms() - start
  assert waited >= 300 && waited < 5000

  // A negative timeout does not wait, and does not crash the caller.
  assert waldo.info(waldo.with_timeout(desktop, -1)) == Error(error.Timeout)
  process.kill(silent)
}

/// Runs `body` while a process that ran `prepare` under `name` keeps
/// releasing and retaking it.
fn while_flickering(
  name: process.Name(message),
  prepare: fn() -> Nil,
  body: fn() -> Nil,
) -> Nil {
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let assert Ok(Nil) = process.register(process.self(), name)
      prepare()
      process.send(ready, Nil)
      flicker(name)
    })
  let assert Ok(Nil) = process.receive(ready, 1000)
  body()
  process.kill(pid)
}

fn flicker(name: process.Name(message)) -> Nil {
  let assert Ok(Nil) = process.unregister(name)
  let assert Ok(Nil) = process.register(process.self(), name)
  flicker(name)
}

fn repeat(times: Int, body: fn() -> Nil) -> Nil {
  case times {
    0 -> Nil
    _ -> {
      body()
      repeat(times - 1, body)
    }
  }
}

fn count_bells(events: process.Subject(event.Event), seen: Int) -> Int {
  // Once all are in, only looks for one too many.
  let wait = case seen < sends {
    True -> 5000
    False -> 100
  }
  case process.receive(events, wait) {
    Ok(event.Bell) -> count_bells(events, seen + 1)
    _ -> seen
  }
}

pub fn a_call_reaches_only_the_process_found_test() {
  let name = process.new_name("waldo_replaced")
  let subject = process.named_subject(name)
  let found = process.spawn_unlinked(fn() { process.sleep_forever() })
  let assert Ok(Nil) = process.register(process.self(), name)

  // This process holds the name now, but the call had found another one.
  native.send_to(found, subject, Nil)
  assert process.receive(subject, 50) == Error(Nil)

  native.send_to(process.self(), subject, Nil)
  assert process.receive(subject, 50) == Ok(Nil)
  let assert Ok(Nil) = process.unregister(name)
  process.kill(found)
}
