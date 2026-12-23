//// Keys, and their X11 keysyms as RFB sends them. `character` and `function`
//// make the keys that only exist for some values.

import gleam/int
import gleam/list
import gleam/result
import gleam/string

pub type Key {
  Enter
  Tab
  Escape
  Backspace
  Delete
  Insert
  Space
  Home
  End
  PageUp
  PageDown
  Up
  Down
  Left
  Right
  Shift
  Control
  Alt
  /// The Windows key; macOS servers usually map it to Command.
  Super
  Meta
  CapsLock
  PrintScreen
  Menu
  /// Any X11 keysym, for keys this type does not name. `character` and
  /// `function` give it.
  Keysym(Int)
}

/// The key of one character as typed, such as `"a"`, `"A"`, `"é"` or `"€"`.
/// Servers apply Shift themselves for upper-case letters and symbols. An error
/// unless `text` is exactly one code point.
pub fn character(text: String) -> Result(Key, Nil) {
  case string.to_utf_codepoints(text) {
    [_] -> Ok(Keysym(character_keysym(text)))
    _ -> Error(Nil)
  }
}

/// Function key F1 to F35; an error for any other number.
pub fn function(number: Int) -> Result(Key, Nil) {
  case number >= 1 && number <= 35 {
    True -> Ok(Keysym(0xffbe + number - 1))
    False -> Error(Nil)
  }
}

/// The X11 keysym RFB sends for `key`.
pub fn keysym(key: Key) -> Int {
  case key {
    Enter -> 0xff0d
    Tab -> 0xff09
    Escape -> 0xff1b
    Backspace -> 0xff08
    Delete -> 0xffff
    Insert -> 0xff63
    Space -> 0x20
    Home -> 0xff50
    End -> 0xff57
    PageUp -> 0xff55
    PageDown -> 0xff56
    Left -> 0xff51
    Up -> 0xff52
    Right -> 0xff53
    Down -> 0xff54
    Shift -> 0xffe1
    Control -> 0xffe3
    Alt -> 0xffe9
    Super -> 0xffeb
    Meta -> 0xffe7
    CapsLock -> 0xffe5
    PrintScreen -> 0xff61
    Menu -> 0xff67
    Keysym(value) -> value
  }
}

/// The keysym for the first code point of `text`: Latin-1 code points map
/// to themselves, line feed and tab to Enter and Tab, and every other code
/// point to the Unicode keysym range.
pub fn character_keysym(text: String) -> Int {
  case string.to_utf_codepoints(text) {
    [codepoint, ..] ->
      case string.utf_codepoint_to_int(codepoint) {
        0x0a | 0x0d -> keysym(Enter)
        0x09 -> keysym(Tab)
        0x08 -> keysym(Backspace)
        0x1b -> keysym(Escape)
        value if value >= 0x20 && value <= 0x7e -> value
        value if value >= 0xa0 && value <= 0xff -> value
        value -> 0x01000000 + value
      }
    [] -> 0
  }
}

/// Parses a chord such as `"ctrl+shift+t"`, `"cmd+c"`, `"alt+F4"` or
/// `"Enter"` into its keys, modifiers first. Names are case-insensitive;
/// `"plus"` names the `+` key, and any single character names itself.
pub fn parse(chord: String) -> Result(List(Key), String) {
  case string.trim(chord) {
    "" -> Error("empty key chord")
    trimmed ->
      case trimmed {
        "+" -> ["plus"]
        _ -> string.split(trimmed, "+")
      }
      |> list.try_map(fn(part) {
        named(part) |> result.replace_error("unknown key " <> part)
      })
  }
}

fn named(name: String) -> Result(Key, Nil) {
  case string.lowercase(string.trim(name)) {
    "ctrl" | "control" -> Ok(Control)
    "shift" -> Ok(Shift)
    "alt" | "option" | "opt" -> Ok(Alt)
    "super" | "win" | "windows" | "cmd" | "command" -> Ok(Super)
    "meta" -> Ok(Meta)
    "enter" | "return" -> Ok(Enter)
    "tab" -> Ok(Tab)
    "esc" | "escape" -> Ok(Escape)
    "backspace" -> Ok(Backspace)
    "delete" | "del" -> Ok(Delete)
    "insert" | "ins" -> Ok(Insert)
    "space" -> Ok(Space)
    "home" -> Ok(Home)
    "end" -> Ok(End)
    "pageup" | "pgup" -> Ok(PageUp)
    "pagedown" | "pgdn" -> Ok(PageDown)
    "up" -> Ok(Up)
    "down" -> Ok(Down)
    "left" -> Ok(Left)
    "right" -> Ok(Right)
    "capslock" -> Ok(CapsLock)
    "printscreen" | "print" -> Ok(PrintScreen)
    "menu" -> Ok(Menu)
    "plus" -> character("+")
    "f" <> number ->
      int.parse(number)
      |> result.try(function)
      |> result.lazy_or(fn() { character(string.trim(name)) })
    _ -> character(string.trim(name))
  }
}

/// `text` split into code points, each as a one-character string, the way
/// typing sends it. A Windows line end is one line feed.
pub fn characters(text: String) -> List(String) {
  string.replace(text, "\r\n", "\n")
  |> string.to_utf_codepoints
  |> list.map(fn(codepoint) { string.from_utf_codepoints([codepoint]) })
}
