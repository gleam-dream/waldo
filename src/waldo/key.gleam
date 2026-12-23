//// Keys, as the X11 keysyms that RFB sends. Compare keys with `==`; two are
//// equal exactly when the server receives the same number for both.

import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// One key. The constants here, `character`, `parse` and `from_keysym` make
/// them.
pub opaque type Key {
  Key(keysym: Int)
}

pub const enter = Key(0xff0d)

pub const tab = Key(0xff09)

pub const escape = Key(0xff1b)

pub const backspace = Key(0xff08)

pub const delete = Key(0xffff)

pub const insert = Key(0xff63)

pub const space = Key(0x20)

pub const home = Key(0xff50)

pub const end = Key(0xff57)

pub const page_up = Key(0xff55)

pub const page_down = Key(0xff56)

pub const up = Key(0xff52)

pub const down = Key(0xff54)

pub const left = Key(0xff51)

pub const right = Key(0xff53)

pub const shift = Key(0xffe1)

pub const control = Key(0xffe3)

pub const alt = Key(0xffe9)

/// The Windows key; macOS servers usually map it to Command.
pub const super = Key(0xffeb)

pub const meta = Key(0xffe7)

pub const caps_lock = Key(0xffe5)

pub const print_screen = Key(0xff61)

pub const menu = Key(0xff67)

pub const f1 = Key(0xffbe)

pub const f2 = Key(0xffbf)

pub const f3 = Key(0xffc0)

pub const f4 = Key(0xffc1)

pub const f5 = Key(0xffc2)

pub const f6 = Key(0xffc3)

pub const f7 = Key(0xffc4)

pub const f8 = Key(0xffc5)

pub const f9 = Key(0xffc6)

pub const f10 = Key(0xffc7)

pub const f11 = Key(0xffc8)

pub const f12 = Key(0xffc9)

/// The key of one character as typed, such as `"a"`, `"A"`, `"é"` or `"€"`.
/// Servers apply Shift themselves for upper-case letters and symbols.
///
/// A line feed or carriage return is `enter`; a tab, backspace, escape or
/// delete character is the key of that name. An error for any other control
/// character, which has no key, and unless `text` is exactly one code point:
/// an accented letter can be two.
pub fn character(text: String) -> Result(Key, Nil) {
  case string.to_utf_codepoints(text) {
    [codepoint] -> from_codepoint(codepoint)
    _ -> Error(Nil)
  }
}

fn from_codepoint(codepoint: UtfCodepoint) -> Result(Key, Nil) {
  case string.utf_codepoint_to_int(codepoint) {
    0x0a | 0x0d -> Ok(enter)
    0x09 -> Ok(tab)
    0x08 -> Ok(backspace)
    0x1b -> Ok(escape)
    0x7f -> Ok(delete)
    value if value < 0x20 || value > 0x7f && value < 0xa0 -> Error(Nil)
    value if value <= 0xff -> Ok(Key(value))
    value -> Ok(Key(unicode + value))
  }
}

/// Where X11 numbers the characters from U+0100 on, by code point.
const unicode = 0x01000000

/// The key of any other X11 keysym, such as `0x1008ff13`, which raises the
/// volume.
///
/// An error for a number outside the ranges that X11 has for keysyms:
///
/// - `0x20` to `0xffff`, without the control characters `0x7f` to `0x9f`
/// - `0x01000100` to `0x0110ffff`, the characters from U+0100 on
/// - `0x10000000` to `0x1fffffff`, the keys that vendors added
///
/// Whether X11 names a key at a number inside them is not checked.
///
/// X11 has older numbers for some characters: `from_keysym(0x20ac)` and
/// `character("€")` are different keys, because the server receives different
/// numbers.
pub fn from_keysym(value: Int) -> Result(Key, Nil) {
  let is_keysym = case value {
    _ if value < 0x20 || value >= 0x7f && value <= 0x9f -> False
    _ if value <= 0xffff -> True
    _ if value >= 0x01000100 && value <= 0x0110ffff ->
      string.utf_codepoint(value - unicode) |> result.is_ok
    _ -> value >= 0x10000000 && value <= 0x1fffffff
  }
  case is_keysym {
    True -> Ok(Key(value))
    False -> Error(Nil)
  }
}

/// The X11 keysym RFB sends for `key`.
pub fn keysym(key: Key) -> Int {
  key.keysym
}

/// The keys that type `text`, one per code point, with a line end (`"\n"`,
/// `"\r\n"` or `"\r"`) as one Enter. The error is the first control
/// character without a key.
@internal
pub fn text(text: String) -> Result(List(Key), String) {
  string.replace(text, "\r\n", "\n")
  |> string.to_utf_codepoints
  |> list.try_map(fn(codepoint) {
    from_codepoint(codepoint)
    |> result.replace_error(string.from_utf_codepoints([codepoint]))
  })
}

/// Why a chord could not be parsed.
pub type ChordError {
  /// The chord is empty, or a `+` in it has no key on one side.
  EmptyChord
  /// No key has this name.
  UnknownKey(name: String)
}

/// Parses a chord such as `"ctrl+shift+t"`, `"cmd+c"`, `"alt+F4"` or
/// `"Enter"` into its keys, in the order written. `waldo.press` presses them
/// in that order, so write modifiers first.
///
/// Names are case-insensitive, and the function keys go up to `"F35"`. A single
/// character names itself. Spaces, tabs and line ends around a name are ignored,
/// so write those keys as `"space"`, `"tab"` and `"enter"`. `+` can also be
/// written `"plus"`, and `"ctrl++"` is Control with `+`.
///
/// A letter keeps its case: `"Cmd+C"` holds an upper-case C, which a server can
/// take as pressed with Shift.
pub fn parse(chord: String) -> Result(List(Key), ChordError) {
  let parts = string.split(chord, "+") |> list.map(string.trim)
  case list.reverse(parts) {
    // The last `+` is a key, not a separator.
    ["", "", ..before] -> list.reverse(["plus", ..before])
    _ -> parts
  }
  |> list.try_map(fn(part) {
    case part {
      "" -> Error(EmptyChord)
      _ -> named(part) |> result.replace_error(UnknownKey(part))
    }
  })
}

fn named(name: String) -> Result(Key, Nil) {
  case string.lowercase(name) {
    "ctrl" | "control" -> Ok(control)
    "shift" -> Ok(shift)
    "alt" | "option" | "opt" -> Ok(alt)
    "super" | "win" | "windows" | "cmd" | "command" -> Ok(super)
    "meta" -> Ok(meta)
    "enter" | "return" -> Ok(enter)
    "tab" -> Ok(tab)
    "esc" | "escape" -> Ok(escape)
    "backspace" -> Ok(backspace)
    "delete" | "del" -> Ok(delete)
    "insert" | "ins" -> Ok(insert)
    "space" -> Ok(space)
    "home" -> Ok(home)
    "end" -> Ok(end)
    "pageup" | "pgup" -> Ok(page_up)
    "pagedown" | "pgdn" -> Ok(page_down)
    "up" -> Ok(up)
    "down" -> Ok(down)
    "left" -> Ok(left)
    "right" -> Ok(right)
    "capslock" -> Ok(caps_lock)
    "printscreen" | "print" -> Ok(print_screen)
    "menu" -> Ok(menu)
    "plus" -> character("+")
    "f" <> number ->
      case int.parse(number) {
        Ok(number) if number >= 1 && number <= 35 ->
          Ok(Key(f1.keysym + number - 1))
        _ -> character(name)
      }
    _ -> character(name)
  }
}
