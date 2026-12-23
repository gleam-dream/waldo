//// What the connection asks the server for, and which of its answers serve a
//// screenshot, a resize or a wait for a still screen. The scripted server
//// announces its size when it has read a full request, as TigerVNC and x11vnc
//// do, unless a test says otherwise.

import gleam/bit_array
import gleam/erlang/process
import gleam/list
import scripted.{Await, Drop, Receive, Send, Sleep, Tell}
import waldo
import waldo/error
import waldo/event
import waldo/internal/protocol/wire

const old = <<255, 0, 0, 0>>

const new = <<0, 255, 0, 0>>

const full = <<3, 0, 0:32, 4:16, 4:16>>

const changes = <<3, 1, 0:32, 4:16, 4:16>>

fn mark() {
  Send(scripted.update([scripted.desktop_size(0, 0, 4, 4)]))
}

fn paint(size, pixel) {
  Send(scripted.update([scripted.square(size, pixel)]))
}

fn marking() {
  list.append(scripted.log_in(), [mark(), Receive(changes), paint(4, old)])
}

fn plain() {
  list.append(scripted.log_in(), [paint(4, old)])
}

fn open(steps) {
  let assert Ok(desktop) = waldo.connect(scripted.config([steps]))
  desktop
}

fn shows(desktop, pixel) {
  let assert <<r, g, b, _>> = pixel
  let assert Ok(shot) = waldo.screenshot(desktop)
  assert shot.pixels == bit_array.concat(list.repeat(<<r, g, b, 255>>, 16))
}

fn resize_to(w, h) {
  wire.set_desktop_size(w, h, [wire.Screen(7, 0, 0, w, h, 9)])
}

// Part of the screen, then quiet.
pub fn partial_then_quiet_test() {
  open(
    list.append(marking(), [
      Receive(full),
      mark(),
      Receive(changes),
      paint(2, old),
      Receive(changes),
      Receive(full),
      mark(),
      Receive(changes),
      paint(4, new),
    ]),
  )
  |> waldo.with_timeout(9000)
  |> shows(new)
}

pub fn partial_then_quiet_without_marks_test() {
  open(
    list.append(plain(), [
      Receive(full),
      paint(2, old),
      Receive(changes),
      Receive(full),
      paint(4, new),
    ]),
  )
  |> waldo.with_timeout(9000)
  |> shows(new)
}

// A resize during a screenshot.
pub fn resize_during_a_screenshot_test() {
  let asked = process.new_subject()
  let desktop =
    open(
      list.append(marking(), [
        Receive(full),
        Tell(asked),
        Await(wire.pointer_event(0, 1, 1)),
        mark(),
        Receive(changes),
        paint(4, new),
        Receive(resize_to(2, 2)),
        Receive(changes),
        Send(scripted.update([scripted.desktop_size(1, 0, 2, 2)])),
      ]),
    )
  let shot = scripted.in_background(fn() { shows(desktop, new) })
  let assert Ok(Nil) = process.receive(asked, 2000)
  let resized = scripted.in_background(fn() { waldo.resize(desktop, 2, 2) })
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(resized, 3000) == Ok(Ok(Nil))
  let assert Ok(_) = process.receive(shot, 1000)
}

// A retry's late answer repaints the whole screen.
pub fn late_retry_repaints_all_test() {
  let desktop =
    open(
      list.append(marking(), [
        Receive(full),
        mark(),
        Receive(changes),
        paint(4, old),
        Receive(wire.pointer_event(0, 1, 1)),
        Receive(full),
        paint(4, old),
        mark(),
        Receive(changes),
        paint(4, new),
      ]),
    )
  shows(desktop, old)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  shows(desktop, new)
}

// The first request on a server that paints in parts: no endless asking.
pub fn first_request_in_parts_test() {
  let quiet = process.new_subject()
  let desktop =
    open(
      list.append(scripted.log_in(), [
        paint(2, old),
        Receive(changes),
        Receive(wire.pointer_event(0, 1, 1)),
        Tell(quiet),
      ]),
    )
  process.sleep(6500)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(quiet, 1000) == Ok(Nil)
}

// The timer of the session before a drop does nothing to the next one.
pub fn reconnect_through_the_old_timer_test() {
  let name = process.new_name("old_timer")
  let one = list.append(scripted.log_in(), [Sleep(3500), Drop])
  // Old timer: due at 5 s, about 1 s into this session.
  let two =
    list.append(scripted.log_in(), [
      Sleep(3000),
      mark(),
      Receive(changes),
      paint(4, new),
      Receive(full),
      mark(),
      Receive(changes),
      paint(4, new),
    ])
  let spec = waldo.supervised(scripted.config([one, two]), name)
  let assert Ok(started) = spec.start()
  process.unlink(started.pid)
  let events = process.new_subject()
  let desktop = waldo.named(name, 9000)
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let assert Ok(event.Disconnected(_)) = process.receive(events, 5000)
  assert process.receive(events, 5000) == Ok(event.Reconnected)
  shows(desktop, new)
  waldo.close(desktop)
}

// As x11vnc: long pauses inside one answer.
pub fn a_slow_answer_is_waited_for_test() {
  open(
    list.append(marking(), [
      Receive(full),
      Sleep(2000),
      mark(),
      Receive(changes),
      Sleep(2600),
      paint(4, new),
    ]),
  )
  |> waldo.with_timeout(9000)
  |> shows(new)
}

// Announces its size once, and never again.
pub fn a_server_that_stops_marking_test() {
  let desktop =
    open(
      list.append(marking(), [
        Receive(full),
        paint(4, new),
        Receive(changes),
        Receive(full),
        paint(4, new),
        Receive(full),
        paint(4, old),
      ]),
    )
    |> waldo.with_timeout(9000)
  shows(desktop, new)
  shows(waldo.with_timeout(desktop, 500), old)
}

// As TigerVNC when another client resizes: extra announcements.
pub fn another_client_resizes_test() {
  let size = scripted.desktop_size(0, 0, 2, 2)
  let desktop =
    open(
      list.append(marking(), [
        Receive(full),
        Send(
          scripted.update([size, size, scripted.desktop_size(2, 0, 2, 2), size]),
        ),
        Await(<<3, 0, 0:32, 2:16, 2:16>>),
        Send(scripted.update([size])),
        Await(<<3, 1, 0:32, 2:16, 2:16>>),
        paint(2, new),
      ]),
    )
  // Sooner than a request that was given up would be asked again.
  let assert Ok(shot) = waldo.screenshot(waldo.with_timeout(desktop, 3000))
  assert shot.pixels == bit_array.concat(list.repeat(<<0, 255, 0, 255>>, 4))
}

// A copy of what is still owed pays for nothing.
pub fn a_copy_of_old_pixels_pays_nothing_test() {
  let half = fn(y, pixel) {
    let head = <<0:16, y:16, 4:16, 2:16, 0:32>>
    bit_array.concat([head, ..list.repeat(pixel, 8)])
  }
  let copy = <<0:16, 2:16, 4:16, 2:16, 1:32, 0:32>>
  open(
    list.append(marking(), [
      Receive(full),
      mark(),
      Receive(changes),
      Send(scripted.update([copy, half(0, new)])),
      Receive(changes),
      Send(scripted.update([half(2, new)])),
    ]),
  )
  |> shows(new)
}

// An ignored resize ends with its caller.
pub fn an_ignored_resize_ends_test() {
  let desktop =
    open(
      list.append(marking(), [
        Receive(resize_to(2, 2)),
        Receive(changes),
        Await(resize_to(3, 3)),
        Send(scripted.update([scripted.desktop_size(1, 0, 3, 3)])),
      ]),
    )
  assert waldo.resize(waldo.with_timeout(desktop, 300), 2, 2)
    == Error(error.Timeout)
  process.sleep(100)
  let assert Error(error.ResizeRefused(_)) = waldo.resize(desktop, 3, 3)
  process.sleep(5000)
  assert waldo.resize(desktop, 3, 3) == Ok(Nil)
}

// Still needs a request the server holds.
pub fn still_needs_a_held_request_test() {
  let desktop = open(list.append(marking(), [Receive(full), Await(<<99>>)]))
  let _ = waldo.screenshot(waldo.with_timeout(desktop, 100))
  assert waldo.wait_until_still(desktop, 200, 600) == Ok(waldo.KeptChanging)
}

// Something else is answered before the resize.
pub fn a_resize_keeps_asking_test() {
  let desktop =
    open(
      list.append(marking(), [
        Receive(resize_to(2, 2)),
        Receive(changes),
        paint(1, old),
        Receive(changes),
        Send(scripted.update([scripted.desktop_size(1, 0, 2, 2)])),
      ]),
    )
  assert waldo.resize(waldo.with_timeout(desktop, 2000), 2, 2) == Ok(Nil)
}

// Part of the screen, then a clock that keeps ticking in a corner.
pub fn a_busy_corner_does_not_hold_the_request_test() {
  let ticks =
    list.repeat([Receive(changes), Sleep(250), paint(1, old)], 18)
    |> list.flatten
  open(
    list.flatten([
      marking(),
      [Receive(full), mark(), Receive(changes), paint(2, old)],
      ticks,
      [Await(full), mark(), Receive(changes), paint(4, new)],
    ]),
  )
  |> waldo.with_timeout(9000)
  |> shows(new)
}

// TigerVNC ends its answer to a resize with one more size; the answer comes in
// two pieces, and a screenshot is asked for between them.
pub fn a_resize_answer_in_two_pieces_test() {
  let first = process.new_subject()
  let one = scripted.desktop_size(1, 0, 4, 4)
  let two = scripted.desktop_size(0, 0, 4, 4)
  let desktop =
    open(
      list.append(marking(), [
        Receive(resize_to(4, 4)),
        Receive(changes),
        Send(<<0, 0, 2:16, one:bits>>),
        Tell(first),
        Await(wire.pointer_event(0, 1, 1)),
        Sleep(100),
        Send(two),
        paint(4, old),
        Await(full),
        mark(),
        Receive(changes),
        paint(4, new),
      ]),
    )
  assert waldo.resize(desktop, 4, 4) == Ok(Nil)
  let assert Ok(Nil) = process.receive(first, 1000)
  let shot = scripted.in_background(fn() { shows(desktop, new) })
  process.sleep(30)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  let assert Ok(_) = process.receive(shot, 3000)
}

fn answered(reason, status, w, h) {
  Send(scripted.update([scripted.desktop_size(reason, status, w, h)]))
}

// The answer to an abandoned resize never reaches the next caller.
pub fn a_late_resize_answer_is_not_the_next_ones_test() {
  let desktop =
    open(
      list.append(marking(), [
        Receive(resize_to(2, 2)),
        Receive(changes),
        Await(wire.pointer_event(0, 1, 1)),
        answered(1, 0, 2, 2),
        Await(resize_to(3, 3)),
        answered(1, 0, 3, 3),
      ]),
    )
  assert waldo.resize(waldo.with_timeout(desktop, 200), 2, 2)
    == Error(error.Timeout)
  process.sleep(20)
  let assert Error(error.ResizeRefused(_)) = waldo.resize(desktop, 3, 3)
  let assert Error(error.ResizeRefused(_)) = waldo.resize(desktop, 3, 3)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  process.sleep(100)
  assert waldo.info(desktop) == Ok(waldo.Info(2, 2, "test"))
  assert waldo.resize(desktop, 3, 3) == Ok(Nil)
  assert waldo.info(desktop) == Ok(waldo.Info(3, 3, "test"))
}

// A success for another size answers nobody.
pub fn a_resize_to_another_size_is_no_success_test() {
  let desktop =
    open(
      list.append(marking(), [
        Receive(resize_to(3, 3)),
        Receive(changes),
        answered(1, 0, 2, 2),
        Receive(<<3, 1, 0:32, 2:16, 2:16>>),
        answered(1, 0, 3, 3),
      ]),
    )
  assert waldo.resize(desktop, 3, 3) == Ok(Nil)
  assert waldo.info(desktop) == Ok(waldo.Info(3, 3, "test"))
}

// A resize the server ignores holds a screenshot for five seconds at most.
pub fn an_ignored_resize_does_not_block_a_screenshot_test() {
  let desktop =
    open(
      list.append(marking(), [
        Receive(resize_to(2, 2)),
        Receive(changes),
        Await(full),
        mark(),
        Receive(changes),
        paint(4, new),
      ]),
    )
    |> waldo.with_timeout(9000)
  let _ = scripted.in_background(fn() { waldo.resize(desktop, 2, 2) })
  process.sleep(50)
  shows(waldo.with_timeout(desktop, 7000), new)
}

// One stall does not end the marker rule.
pub fn the_marker_rule_survives_a_stall_test() {
  let desktop =
    open(
      list.append(marking(), [
        Receive(full),
        Await(full),
        mark(),
        Receive(changes),
        paint(4, old),
        Receive(wire.pointer_event(0, 1, 1)),
        Receive(full),
        paint(4, old),
        mark(),
        Receive(changes),
        paint(4, new),
      ]),
    )
    |> waldo.with_timeout(9000)
  shows(desktop, old)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  shows(desktop, new)
}

// As x11vnc while another client's resize is under way.
pub fn a_marker_with_another_clients_reason_test() {
  open(
    list.append(marking(), [
      Receive(full),
      answered(2, 0, 4, 4),
      Receive(changes),
      paint(4, new),
    ]),
  )
  |> waldo.with_timeout(2000)
  |> shows(new)
}

// An expired screenshot does not keep the connection busy.
@external(erlang, "scripted_ffi", "count_ticks")
fn count_ticks(desktop: waldo.Desktop, time: Int) -> Int

pub fn an_expired_screenshot_wakes_nobody_test() {
  let desktop = open(list.append(marking(), [Receive(full), Await(<<99>>)]))
  let _ = waldo.screenshot(waldo.with_timeout(desktop, 100))
  assert count_ticks(desktop, 500) <= 2
}

// A marker may need one more request.
pub fn an_unread_request_keeps_asking_test() {
  open(
    list.append(marking(), [
      Receive(full),
      paint(1, old),
      Receive(changes),
      mark(),
      Receive(changes),
      paint(4, new),
    ]),
  )
  |> waldo.with_timeout(2000)
  |> shows(new)
}

// Pixels on their way are not stillness.
pub fn no_stillness_inside_an_update_test() {
  let begun = process.new_subject()
  let desktop =
    open(
      list.append(marking(), [
        Receive(changes),
        Send(<<0, 0, 1:16, 0:32, 4:16, 4:16, 0:32, 0>>),
        Tell(begun),
        Sleep(3000),
      ]),
    )
  let still =
    scripted.in_background(fn() { waldo.wait_until_still(desktop, 300, 900) })
  let assert Ok(Nil) = process.receive(begun, 1000)
  assert process.receive(still, 2000) == Ok(Ok(waldo.KeptChanging))
}

// A copy of old pixels over a painted part spoils it.
pub fn a_copy_of_old_pixels_spoils_what_was_painted_test() {
  let half = fn(y, pixel) {
    let head = <<0:16, y:16, 4:16, 2:16, 0:32>>
    bit_array.concat([head, ..list.repeat(pixel, 8)])
  }
  let copy_down = <<0:32, 4:16, 2:16, 1:32, 0:16, 2:16>>
  open(
    list.append(marking(), [
      Receive(full),
      mark(),
      Receive(changes),
      Send(scripted.update([half(0, new), copy_down, half(2, new)])),
      Receive(changes),
      Send(scripted.update([half(0, new)])),
    ]),
  )
  |> shows(new)
}

fn half(y, pixel) {
  let head = <<0:16, y:16, 4:16, 2:16, 0:32>>
  Send(scripted.update([bit_array.concat([head, ..list.repeat(pixel, 8)])]))
}

// After a stall an update is taken for the answer, until the marker comes.
pub fn a_late_marker_starts_the_picture_again_test() {
  open(
    list.append(marking(), [
      Receive(full),
      Await(full),
      half(0, old),
      Receive(changes),
      mark(),
      Receive(changes),
      half(2, new),
      Receive(changes),
      half(0, new),
    ]),
  )
  |> waldo.with_timeout(9000)
  |> shows(new)
}

pub fn an_abandoned_screenshot_is_not_asked_for_again_test() {
  let quiet = process.new_subject()
  let desktop =
    open(
      list.append(marking(), [
        Receive(full),
        Receive(wire.pointer_event(0, 1, 1)),
        Tell(quiet),
      ]),
    )
  let _ = waldo.screenshot(waldo.with_timeout(desktop, 100))
  process.sleep(5500)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(quiet, 1000) == Ok(Nil)
}

pub fn a_second_screenshot_behind_an_ignored_resize_wakes_nobody_test() {
  let desktop =
    open(
      list.append(marking(), [
        Receive(resize_to(2, 2)),
        Receive(changes),
        Await(full),
        Await(<<99>>),
      ]),
    )
    |> waldo.with_timeout(9000)
  let _ = scripted.in_background(fn() { waldo.resize(desktop, 2, 2) })
  let _ = scripted.in_background(fn() { waldo.screenshot(desktop) })
  process.sleep(5300)
  let _ = scripted.in_background(fn() { waldo.screenshot(desktop) })
  process.sleep(100)
  assert count_ticks(desktop, 500) <= 2
}
