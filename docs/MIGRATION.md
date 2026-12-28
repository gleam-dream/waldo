# Migrating from Waldo 0.1 to 0.2

Waldo 0.2 is a breaking release. Change the dependency to `waldo = ">= 0.2.0 and < 0.3.0"` in `gleam.toml`. The compiler finds every change except the ones under [Behavior that changed](#behavior-that-changed).

| Change                                                                            | Who must act                                                     |
| --------------------------------------------------------------------------------- | ---------------------------------------------------------------- |
| [The operation timeout is on the handle](#the-operation-timeout-is-on-the-handle) | Code that sets `Config.timeout` or calls `waldo.named`           |
| [Keys are values, not constructors](#keys-are-values-not-constructors)            | Code that uses `press_keys`, `key_down`, `key_up` or `waldo/key` |
| [A chord error is a type](#a-chord-error-is-a-type)                               | Code that reads `InvalidChord` or calls `key.parse`              |
| [Text can be refused](#text-can-be-refused)                                       | Code that matches every `waldo/error.Error`, or types any text   |

Code that only connects, clicks, types, presses chords such as `"ctrl+s"` and takes screenshots compiles without a change.

## The operation timeout is on the handle

**What changed.** `Config` has no `timeout`, and `waldo.named` takes only the name. Every handle waits 10 seconds for an operation, or the time that `waldo.with_timeout` sets.

**Why.** A supervised connection had two timeouts: the one in its `Config` and the one given to `named`. Only the second one counted for that handle.

**What to do.** Remove the field and the argument. If your timeout is not 10 seconds, set it on the handle:

```gleam
// 0.1
let config = Config(..config.new(host), timeout: 3000)
use desktop <- result.try(waldo.connect(config))
let supervised = waldo.named(name, 3000)

// 0.2
use desktop <- result.try(waldo.connect(config.new(host)))
let desktop = waldo.with_timeout(desktop, 3000)
let supervised = waldo.named(name) |> waldo.with_timeout(3000)
```

`Config.connect_timeout` stays. It now limits connecting, TLS and the login together.

## Keys are values, not constructors

**What changed.** `key.Key` is opaque. The named keys are constants, and the other keys come from functions that answer a `Result`. `key.characters` and `key.character_keysym` are removed; `waldo.type_text` does their work.

**Why.** `Character("")`, `F(99)` and `Keysym(-1)` compiled. They sent a key that does not exist or a different key.

| 0.1                                     | 0.2                                                             |
| --------------------------------------- | --------------------------------------------------------------- |
| `key.Enter`, `key.Control`, `key.Up`, … | `key.enter`, `key.control`, `key.up`, …                         |
| `key.PageUp`, `key.PageDown`            | `key.page_up`, `key.page_down`                                  |
| `key.CapsLock`, `key.PrintScreen`       | `key.caps_lock`, `key.print_screen`                             |
| `key.F(5)`                              | `key.f5`; constants go to `key.f12`                             |
| `key.F(20)`                             | `key.parse("F20")`, which answers `Ok([key])`, up to `"F35"`    |
| `key.Character("a")`                    | `key.character("a")`, which answers `Result(Key, Nil)`          |
| `key.Keysym(0x1008ff13)`                | `key.from_keysym(0x1008ff13)`, which answers `Result(Key, Nil)` |
| `key.character_keysym(text)`            | `key.character(text)`, then `key.keysym`                        |

```gleam
// 0.1
waldo.press_keys(desktop, [key.Control, key.Character("s")])

// 0.2
let assert Ok(s) = key.character("s")
waldo.press_keys(desktop, [key.control, s])
```

`let assert` is right for a character that you wrote in the code. For one that comes from data, handle the error. For a fixed combination, `waldo.press(desktop, "ctrl+s")` is shorter and has not changed. Compare keys with `==` instead of matching on them.

`key.character` accepts exactly one code point. `key.Character` used the first one of a longer text and ignored the rest.

## A chord error is a type

**What changed.** `error.InvalidChord` and `key.parse` hold a `key.ChordError` instead of a `String`: `EmptyChord`, or `UnknownKey(name)`.

```gleam
// 0.1
Error(error.InvalidChord(reason)) -> reason

// 0.2
Error(error.InvalidChord(key.EmptyChord)) -> "empty key chord"
Error(error.InvalidChord(key.UnknownKey(name))) -> "unknown key " <> name
```

## Text can be refused

**What changed.** `error.Error` has a new case, `CannotType(character)`. `waldo.type_text` returns it for text that holds a control character without a key, such as U+0001, and then sends nothing. In 0.1 it sent a number that is no key.

**What to do.** Add the case where you match every error. Remove such characters before typing text that you did not write yourself.

## Behavior that changed

- **A Windows line end presses Enter once.** `type_text` pressed it twice for `"\r\n"`. Remove a replacement of `"\r\n"` that you added for this.
- **`"ctrl++"` is Control with `+`.** In 0.1 it was an error.
- **A screenshot waits for pixels that were sent after its request.** With UltraVNC the first screenshot of a connection takes half of the timeout, because that server sends its size only once.
- **`wait_until_still` answers `KeptChanging`** also when the server had not finished an update, or when the connection was too busy to see a whole quiet period.
- **Malformed screen data ends the connection.** It used to be painted or skipped.
- **Calls answer `Disconnected` at once while a supervised connection logs in again.** They used to wait and answer `Timeout`.
- **A subscriber gets each event once**, also when it subscribed twice. A process that takes over the name of a subscriber must subscribe again.
