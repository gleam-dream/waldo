//// What a connection does with exact orders of messages, against scripted
//// servers.

import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import scripted.{Await, Closed, Drop, Outlive, Receive, Send, StartTls, Tell}
import waldo
import waldo/config.{Config, Required, Unverified}
import waldo/error
import waldo/event
import waldo/internal/handshake
import waldo/internal/protocol/wire
import waldo/internal/session
import waldo/key

const old = <<255, 0, 0, 0>>

const new = <<0, 255, 0, 0>>

fn first_screen() -> List(scripted.Step) {
  list.append(scripted.log_in(), [
    Send(scripted.update([scripted.square(4, old)])),
  ])
}

/// The one colour of a screenshot that has only one.
fn screen_colour(desktop: waldo.Desktop) -> BitArray {
  let assert Ok(shot) = waldo.screenshot(desktop)
  let assert Ok(first) = bit_array.slice(shot.pixels, 0, 3)
  assert shot.pixels == bit_array.concat(list.repeat(<<first:bits, 255>>, 16))
  first
}

// --- Which update answers a screenshot --------------------------------------

pub fn a_screenshot_during_a_wait_needs_a_whole_screen_test() {
  let waiting = process.new_subject()
  let config =
    scripted.config([
      list.append(first_screen(), [
        Await(scripted.incremental_request),
        Tell(waiting),
        Await(scripted.full_request),
        // The answer to the wait's older request: part of the screen.
        Send(scripted.update([scripted.square(1, new)])),
        Send(scripted.update([scripted.square(4, new)])),
      ]),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  let still =
    scripted.in_background(fn() { waldo.wait_until_still(desktop, 200, 5000) })
  let assert Ok(Nil) = process.receive(waiting, 5000)
  assert screen_colour(desktop) == <<0, 255, 0>>
  assert process.receive(still, 5000) == Ok(Ok(waldo.Still))
  waldo.close(desktop)
}

pub fn an_update_begun_before_a_screenshot_never_answers_it_test() {
  let events = process.new_subject()
  let subscribed = process.new_subject()
  let name = scripted.desktop_name(<<"begun":utf8>>)
  let config =
    scripted.config([
      list.append(first_screen(), [
        Await(scripted.incremental_request),
        Tell(subscribed),
        // The name's event says that the client is inside the update.
        Send(<<0, 0, 2:16, name:bits>>),
        // The pointer moves once the screenshot has been called.
        Await(wire.pointer_event(0, 1, 1)),
        Send(scripted.square(4, old)),
        Await(scripted.full_request),
        Send(scripted.update([scripted.square(4, new)])),
      ]),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let still =
    scripted.in_background(fn() { waldo.wait_until_still(desktop, 200, 5000) })
  let assert Ok(Nil) = process.receive(subscribed, 5000)
  assert process.receive(events, 5000) == Ok(event.Renamed("begun"))
  let colour = scripted.in_background(fn() { screen_colour(desktop) })
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(colour, 5000) == Ok(<<0, 255, 0>>)
  assert process.receive(still, 5000) == Ok(Ok(waldo.Still))
  waldo.close(desktop)
}

pub fn an_update_without_pixels_is_asked_for_again_test() {
  let asked = process.new_subject()
  let size = <<0:32, 4:16, 4:16, -223:32>>
  let config =
    scripted.config([
      list.append(first_screen(), [
        Await(scripted.full_request),
        Send(scripted.update([size])),
        Receive(scripted.incremental_request),
        Send(scripted.update([scripted.square(4, new)])),
        Tell(asked),
      ]),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  assert screen_colour(desktop) == <<0, 255, 0>>
  assert process.receive(asked, 5000) == Ok(Nil)
  waldo.close(desktop)
}

/// What a server that can resize sends once it has read a full request.
fn marker() -> scripted.Step {
  Send(scripted.update([scripted.desktop_size(0, 0, 4, 4)]))
}

fn paint(rectangle: BitArray) -> scripted.Step {
  Send(scripted.update([rectangle]))
}

/// The upper (`y` 0) or lower (`y` 2) half of the screen.
fn half(y: Int, pixel: BitArray) -> BitArray {
  bit_array.concat([<<0:16, y:16, 4:16, 2:16, 0:32>>, ..list.repeat(pixel, 8)])
}

/// Connects to a server that can resize, which goes on with `steps`.
fn resizable(steps: List(scripted.Step)) -> waldo.Desktop {
  let first = list.append(scripted.log_in(), [Send(resizable_screen())])
  let assert Ok(desktop) =
    waldo.connect(scripted.config([list.append(first, steps)]))
  desktop
}

/// As x11vnc when its pixels come late: the request sent meanwhile stays with
/// the server, whose answer to it repaints the screen just before it reads the
/// next screenshot's request.
pub fn pixels_sent_before_the_request_was_read_never_answer_it_test() {
  let desktop =
    resizable([
      Await(scripted.full_request),
      marker(),
      Receive(scripted.incremental_request),
      paint(scripted.square(4, old)),
      Receive(wire.pointer_event(0, 1, 1)),
      Receive(scripted.full_request),
      paint(scripted.square(4, old)),
      marker(),
      Receive(scripted.incremental_request),
      // The answer to the request that followed the leftover pixels.
      paint(scripted.square(4, new)),
    ])
  assert screen_colour(desktop) == <<255, 0, 0>>
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert screen_colour(desktop) == <<0, 255, 0>>
  waldo.close(desktop)
}

pub fn a_marker_begun_before_a_screenshot_never_answers_it_test() {
  let events = process.new_subject()
  let assert <<first, rest:bits>> =
    scripted.update([scripted.desktop_size(2, 0, 4, 4)])
  let desktop =
    resizable([
      Await(wire.pointer_event(0, 1, 1)),
      // The bell says that the client has the update's first byte.
      Send(<<2, first>>),
      Await(wire.pointer_event(0, 2, 2)),
      Send(rest),
      Await(scripted.full_request),
      paint(scripted.square(4, old)),
      marker(),
      paint(scripted.square(4, new)),
    ])
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(events, 5000) == Ok(event.Bell)
  let colour = scripted.in_background(fn() { screen_colour(desktop) })
  let assert Ok(Nil) = waldo.move(desktop, 2, 2)
  assert process.receive(colour, 5000) == Ok(<<0, 255, 0>>)
  waldo.close(desktop)
}

pub fn a_screen_painted_in_parts_answers_when_whole_test() {
  let parts = [
    Await(scripted.full_request),
    marker(),
    paint(half(0, new)),
    // The same part again pays for nothing more.
    paint(half(0, new)),
    paint(half(2, new)),
  ]
  let desktop = resizable(parts)
  assert screen_colour(desktop) == <<0, 255, 0>>
  waldo.close(desktop)
  // A server that cannot resize sends no marker.
  let config =
    scripted.config([
      list.append(first_screen(), list.filter(parts, fn(s) { s != marker() })),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  assert screen_colour(desktop) == <<0, 255, 0>>
  waldo.close(desktop)
}

pub fn a_server_that_stops_painting_holds_up_one_screenshot_test() {
  let begun = process.new_subject()
  let desktop =
    resizable([
      Await(scripted.full_request),
      Tell(begun),
      marker(),
      paint(half(0, old)),
      Await(scripted.full_request),
      marker(),
      paint(scripted.square(4, new)),
    ])
  let stopped =
    scripted.in_background(fn() {
      waldo.screenshot(waldo.with_timeout(desktop, 300))
    })
  let assert Ok(Nil) = process.receive(begun, 5000)
  // Called while the first one still waits.
  assert screen_colour(desktop) == <<0, 255, 0>>
  assert process.receive(stopped, 0) == Ok(Error(error.Timeout))
  waldo.close(desktop)
}

/// Its marker would pass for the next request's.
pub fn an_unread_request_outlives_its_screenshot_test() {
  let desktop =
    resizable([
      Await(scripted.full_request),
      // Nothing else was asked for before the pointer moved.
      Receive(wire.pointer_event(0, 1, 1)),
      marker(),
      paint(scripted.square(4, old)),
      Await(scripted.full_request),
      marker(),
      paint(scripted.square(4, new)),
    ])
  assert waldo.screenshot(waldo.with_timeout(desktop, 50))
    == Error(error.Timeout)
  let colour = scripted.in_background(fn() { screen_colour(desktop) })
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(colour, 5000) == Ok(<<0, 255, 0>>)
  waldo.close(desktop)
}

/// As UltraVNC, which announces its size only for a connection's first full
/// request.
pub fn a_server_that_stops_announcing_its_size_test() {
  let answer = fn(pixel) {
    [Await(scripted.full_request), paint(scripted.square(4, pixel))]
  }
  let desktop =
    resizable(
      list.flatten([
        answer(new),
        answer(old),
        answer(new),
        [
          Await(resize_request(8, 2)),
          Send(scripted.update([scripted.desktop_size(1, 0, 8, 2)])),
        ],
      ]),
    )
  // The first one waits half its time for the announcement.
  assert screen_colour(waldo.with_timeout(desktop, 1000)) == <<0, 255, 0>>
  // The others do not.
  let quick = fn() {
    scripted.in_background(fn() { screen_colour(desktop) })
    |> process.receive(2000)
  }
  assert quick() == Ok(<<255, 0, 0>>)
  assert quick() == Ok(<<0, 255, 0>>)
  assert waldo.resize(desktop, 8, 2) == Ok(Nil)
  waldo.close(desktop)
}

pub fn a_server_that_announces_its_size_again_is_believed_test() {
  let desktop =
    resizable([
      Await(scripted.full_request),
      paint(scripted.square(4, new)),
      Await(scripted.full_request),
      // Older than the marker, and counted until it comes.
      paint(half(0, old)),
      marker(),
      paint(half(2, new)),
      paint(half(0, new)),
      Await(scripted.full_request),
      paint(scripted.square(4, old)),
      marker(),
      paint(scripted.square(4, new)),
    ])
  assert screen_colour(waldo.with_timeout(desktop, 1000)) == <<0, 255, 0>>
  assert screen_colour(desktop) == <<0, 255, 0>>
  assert screen_colour(desktop) == <<0, 255, 0>>
  waldo.close(desktop)
}

/// The time a caller waited for its turn is not taken from the time it waits
/// for the marker.
pub fn a_screenshot_that_waited_its_turn_waits_for_the_marker_test() {
  let asked = process.new_subject()
  let desktop =
    resizable([
      Await(scripted.full_request),
      Tell(asked),
      Await(wire.pointer_event(0, 1, 1)),
      marker(),
      paint(scripted.square(4, old)),
      Await(scripted.full_request),
      paint(scripted.square(4, old)),
      marker(),
      paint(scripted.square(4, new)),
    ])
  let first = scripted.in_background(fn() { screen_colour(desktop) })
  let assert Ok(Nil) = process.receive(asked, 5000)
  let queued = fn(timeout) {
    use <- scripted.in_background
    waldo.screenshot(waldo.with_timeout(desktop, timeout))
    |> result.map(fn(shot) { bit_array.slice(shot.pixels, 0, 3) })
  }
  let expired = queued(100)
  let waited = queued(2000)
  // More than half of the second one's time.
  process.sleep(1100)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(first, 5000) == Ok(<<255, 0, 0>>)
  assert process.receive(expired, 5000) == Ok(Error(error.Timeout))
  assert process.receive(waited, 5000) == Ok(Ok(Ok(<<0, 255, 0>>)))
  waldo.close(desktop)
}

/// Two callers share a request that gets no marker.
pub fn a_guess_comes_in_time_for_the_first_deadline_test() {
  let asked = process.new_subject()
  let desktop =
    resizable([
      Await(scripted.full_request),
      Tell(asked),
      Await(wire.pointer_event(0, 1, 1)),
      marker(),
      paint(scripted.square(4, old)),
      Await(scripted.full_request),
      paint(scripted.square(4, new)),
    ])
  let first = scripted.in_background(fn() { screen_colour(desktop) })
  let assert Ok(Nil) = process.receive(asked, 5000)
  let patient = scripted.in_background(fn() { screen_colour(desktop) })
  let hasty =
    scripted.in_background(fn() {
      waldo.screenshot(waldo.with_timeout(desktop, 1000)) |> result.is_ok
    })
  process.sleep(100)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(first, 5000) == Ok(<<255, 0, 0>>)
  assert process.receive(hasty, 5000) == Ok(True)
  assert process.receive(patient, 5000) == Ok(<<0, 255, 0>>)
  waldo.close(desktop)
}

/// The marker of a request that was answered by a guess comes late, and an older
/// picture comes before the next one's.
pub fn a_late_marker_between_screenshots_is_believed_test() {
  let desktop =
    resizable([
      Await(scripted.full_request),
      paint(scripted.square(4, old)),
      Await(wire.pointer_event(0, 1, 1)),
      marker(),
      Send(<<2>>),
      Await(scripted.full_request),
      paint(scripted.square(4, old)),
      marker(),
      paint(scripted.square(4, new)),
    ])
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  assert screen_colour(waldo.with_timeout(desktop, 500)) == <<255, 0, 0>>
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  // The client has read the marker by then.
  assert process.receive(events, 5000) == Ok(event.Bell)
  assert screen_colour(desktop) == <<0, 255, 0>>
  waldo.close(desktop)
}

/// As neatvnc, which sends the frame it was encoding with its size.
pub fn pixels_in_the_markers_own_update_do_not_count_test() {
  let desktop =
    resizable([
      Await(scripted.full_request),
      Send(resizable_screen()),
      Await(scripted.incremental_request),
      paint(scripted.square(4, new)),
    ])
  assert screen_colour(desktop) == <<0, 255, 0>>
  waldo.close(desktop)
}

pub fn a_name_before_the_first_screen_answers_no_request_test() {
  let config =
    scripted.config([
      list.append(scripted.log_in(), [
        Await(wire.pointer_event(0, 1, 1)),
        paint(scripted.desktop_name(<<"name":utf8>>)),
        // The first full request is not over, so there is no second one.
        Receive(scripted.incremental_request),
        marker(),
        Receive(scripted.full_request),
        paint(scripted.square(4, old)),
        marker(),
        paint(scripted.square(4, new)),
      ]),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  let colour = scripted.in_background(fn() { screen_colour(desktop) })
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(colour, 5000) == Ok(<<0, 255, 0>>)
  waldo.close(desktop)
}

pub fn a_screen_painted_from_the_middle_answers_when_whole_test() {
  let area = fn(x, y, w, h) {
    [<<x:16, y:16, w:16, h:16, 0:32>>, ..list.repeat(new, w * h)]
    |> bit_array.concat
    |> paint
  }
  let desktop =
    resizable([
      Await(scripted.full_request),
      marker(),
      area(1, 1, 2, 2),
      area(0, 0, 4, 1),
      area(0, 1, 1, 2),
      area(3, 1, 1, 2),
      area(0, 3, 4, 1),
    ])
  assert screen_colour(desktop) == <<0, 255, 0>>
  waldo.close(desktop)
}

pub fn a_request_lasts_as_long_as_its_last_caller_test() {
  let asked = process.new_subject()
  let desktop =
    resizable([
      Await(scripted.full_request),
      Tell(asked),
      Await(wire.pointer_event(0, 1, 1)),
      marker(),
      paint(scripted.square(4, old)),
      // One request for the two that were called meanwhile.
      Await(scripted.full_request),
      marker(),
      paint(half(0, new)),
      Await(wire.pointer_event(0, 2, 2)),
      paint(half(2, new)),
    ])
  let first = scripted.in_background(fn() { screen_colour(desktop) })
  let assert Ok(Nil) = process.receive(asked, 5000)
  let patient = scripted.in_background(fn() { screen_colour(desktop) })
  let hasty =
    scripted.in_background(fn() {
      waldo.screenshot(waldo.with_timeout(desktop, 200))
    })
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(first, 5000) == Ok(<<255, 0, 0>>)
  assert process.receive(hasty, 5000) == Ok(Error(error.Timeout))
  let assert Ok(Nil) = waldo.move(desktop, 2, 2)
  assert process.receive(patient, 5000) == Ok(<<0, 255, 0>>)
  waldo.close(desktop)
}

pub fn nothing_is_asked_for_once_nobody_waits_test() {
  let asks_no_more = fn(asked, call) {
    let quiet = process.new_subject()
    let events = process.new_subject()
    let desktop =
      resizable(
        list.append(asked, [
          Receive(wire.pointer_event(0, 1, 1)),
          paint(scripted.square(1, new)),
          Send(<<2>>),
          Receive(wire.pointer_event(0, 2, 2)),
          Tell(quiet),
        ]),
      )
    let assert Ok(Nil) = waldo.subscribe(desktop, events)
    assert call(waldo.with_timeout(desktop, 200)) == Error(error.Timeout)
    process.sleep(50)
    let assert Ok(Nil) = waldo.move(desktop, 1, 1)
    // The client has read the change by then.
    assert process.receive(events, 5000) == Ok(event.Bell)
    let assert Ok(Nil) = waldo.move(desktop, 2, 2)
    assert process.receive(quiet, 5000) == Ok(Nil)
    waldo.close(desktop)
  }
  asks_no_more([Await(scripted.full_request)], fn(desktop) {
    waldo.screenshot(desktop) |> result.replace(Nil)
  })
  asks_no_more(
    [Await(resize_request(8, 2)), Receive(scripted.incremental_request)],
    waldo.resize(_, 8, 2),
  )
}

pub fn a_size_change_during_a_screenshot_owes_the_new_screen_test() {
  let desktop =
    resizable([
      Await(scripted.full_request),
      marker(),
      paint(half(0, old)),
      Send(scripted.update([scripted.desktop_size(0, 0, 2, 2)])),
      Await(<<3, 1, 0:32, 2:16, 2:16>>),
      paint(scripted.square(1, old)),
      paint(scripted.square(2, new)),
    ])
  let assert Ok(shot) = waldo.screenshot(desktop)
  assert #(shot.width, shot.height) == #(2, 2)
  assert shot.pixels == bit_array.concat(list.repeat(<<0, 255, 0, 255>>, 4))
  waldo.close(desktop)
}

// --- Resizing ---------------------------------------------------------------

fn resize_request(w: Int, h: Int) -> BitArray {
  wire.set_desktop_size(w, h, [
    wire.Screen(id: 7, x: 0, y: 0, w:, h:, flags: 9),
  ])
}

fn resizable_screen() -> BitArray {
  scripted.update([
    scripted.desktop_size(0, 0, 4, 4),
    scripted.square(4, old),
  ])
}

pub fn a_resize_before_the_first_screen_waits_for_it_test() {
  let sent = process.new_subject()
  let config =
    scripted.config([
      list.append(scripted.log_in(), [
        // The pointer moves once the client has asked to resize.
        Await(wire.pointer_event(0, 1, 1)),
        Send(resizable_screen()),
        Receive(resize_request(8, 2)),
        Receive(scripted.incremental_request),
        Tell(sent),
        Send(scripted.update([scripted.desktop_size(1, 0, 8, 2)])),
      ]),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let resized = scripted.in_background(fn() { waldo.resize(desktop, 8, 2) })
  assert waldo.resize(desktop, 9, 9)
    == Error(error.ResizeRefused("a resize is in progress"))
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  let assert Ok(Nil) = process.receive(sent, 5000)
  assert process.receive(events, 5000) == Ok(event.Resized(8, 2))
  assert process.receive(resized, 5000) == Ok(Ok(Nil))
  assert waldo.info(desktop) == Ok(waldo.Info(8, 2, "test"))
  waldo.close(desktop)
}

pub fn a_resize_before_the_first_screen_serves_queued_screenshots_test() {
  let served = process.new_subject()
  let config =
    scripted.config([
      list.append(scripted.log_in(), [
        Await(wire.pointer_event(0, 1, 1)),
        Send(resizable_screen()),
        Receive(resize_request(4, 4)),
        Receive(scripted.incremental_request),
        Send(scripted.update([scripted.desktop_size(1, 0, 4, 4)])),
        Receive(scripted.full_request),
        marker(),
        Receive(scripted.incremental_request),
        paint(scripted.square(4, new)),
        // Nothing more is asked for.
        Receive(wire.pointer_event(0, 2, 2)),
        Tell(served),
      ]),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  let resized = scripted.in_background(fn() { waldo.resize(desktop, 4, 4) })
  let colour = scripted.in_background(fn() { screen_colour(desktop) })
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(resized, 5000) == Ok(Ok(Nil))
  assert process.receive(colour, 5000) == Ok(<<0, 255, 0>>)
  let assert Ok(Nil) = waldo.move(desktop, 2, 2)
  assert process.receive(served, 5000) == Ok(Nil)
  waldo.close(desktop)
}

pub fn a_resize_during_a_screenshot_waits_for_it_test() {
  let asked = process.new_subject()
  let desktop =
    resizable([
      Await(scripted.full_request),
      Tell(asked),
      // The resize has been called by then, but not sent.
      Receive(wire.pointer_event(0, 1, 1)),
      marker(),
      Receive(scripted.incremental_request),
      paint(scripted.square(4, new)),
      Receive(resize_request(8, 2)),
      Receive(scripted.incremental_request),
      Send(scripted.update([scripted.desktop_size(1, 0, 8, 2)])),
    ])
  let colour = scripted.in_background(fn() { screen_colour(desktop) })
  let assert Ok(Nil) = process.receive(asked, 5000)
  let resized = scripted.in_background(fn() { waldo.resize(desktop, 8, 2) })
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(colour, 5000) == Ok(<<0, 255, 0>>)
  assert process.receive(resized, 5000) == Ok(Ok(Nil))
  waldo.close(desktop)
}

pub fn a_resize_is_not_sent_after_its_caller_gave_up_test() {
  let asked = process.new_subject()
  let desktop =
    resizable([
      Await(scripted.full_request),
      Tell(asked),
      Receive(wire.pointer_event(0, 1, 1)),
      marker(),
      Receive(scripted.incremental_request),
      paint(scripted.square(4, new)),
      Receive(wire.pointer_event(0, 2, 2)),
      Tell(asked),
    ])
  let colour = scripted.in_background(fn() { screen_colour(desktop) })
  let assert Ok(Nil) = process.receive(asked, 5000)
  assert waldo.resize(waldo.with_timeout(desktop, 100), 8, 2)
    == Error(error.Timeout)
  process.sleep(50)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(colour, 5000) == Ok(<<0, 255, 0>>)
  let assert Ok(Nil) = waldo.move(desktop, 2, 2)
  assert process.receive(asked, 5000) == Ok(Nil)
  waldo.close(desktop)
}

/// The time a call waits for a busy connection to read it counts too.
pub fn nothing_is_sent_for_a_call_read_after_its_time_test() {
  let sends_nothing = fn(call) {
    let quiet = process.new_subject()
    let #(desktop, connection) =
      supervise_process(
        scripted.config([
          list.append(scripted.log_in(), [
            Send(resizable_screen()),
            Receive(wire.pointer_event(0, 1, 1)),
            Receive(wire.pointer_event(0, 2, 2)),
            Tell(quiet),
          ]),
        ]),
      )
    let assert Ok(Nil) = waldo.move(desktop, 1, 1)
    suspend(connection)
    assert call(waldo.with_timeout(desktop, 100)) == Error(error.Timeout)
    resume(connection)
    let assert Ok(Nil) = waldo.move(desktop, 2, 2)
    assert process.receive(quiet, 5000) == Ok(Nil)
    waldo.close(desktop)
  }
  sends_nothing(waldo.resize(_, 8, 2))
  sends_nothing(fn(desktop) { waldo.screenshot(desktop) |> result.replace(Nil) })
  sends_nothing(fn(desktop) {
    waldo.wait_until_still(desktop, 1, 1) |> result.replace(Nil)
  })
}

/// A server that has not been asked says nothing, so the time before the
/// connection reads the call shows nothing.
pub fn a_wait_counts_from_when_the_server_is_asked_test() {
  let #(desktop, connection) =
    supervise_process(
      scripted.config([
        list.append(scripted.log_in(), [
          Send(resizable_screen()),
          Await(scripted.incremental_request),
          paint(scripted.square(4, new)),
        ]),
      ]),
    )
  assert waldo.wait_until_still(desktop, 0, 1000) == Ok(waldo.Still)
  suspend(connection)
  let still =
    scripted.in_background(fn() { waldo.wait_until_still(desktop, 300, 5000) })
  process.sleep(500)
  resume(connection)
  assert process.receive(still, 200) == Error(Nil)
  assert process.receive(still, 5000) == Ok(Ok(waldo.Still))
  waldo.close(desktop)
}

/// An update without pixels and a change that arrived together, read once the
/// quiet period has passed.
pub fn a_change_that_has_arrived_is_not_still_test() {
  let asked = process.new_subject()
  let gate = process.spawn_unlinked(process.sleep_forever)
  let change = scripted.update([scripted.square(1, new)])
  let #(desktop, connection) =
    supervise_process(
      scripted.config([
        list.append(first_screen(), [
          Await(scripted.incremental_request),
          Tell(asked),
          Outlive(gate),
          Send(<<scripted.update([]):bits, change:bits>>),
        ]),
      ]),
    )
  let still =
    scripted.in_background(fn() { waldo.wait_until_still(desktop, 500, 5000) })
  let assert Ok(Nil) = process.receive(asked, 5000)
  suspend(connection)
  process.kill(gate)
  process.sleep(700)
  resume(connection)
  assert process.receive(still, 200) == Error(Nil)
  assert process.receive(still, 5000) == Ok(Ok(waldo.Still))
  waldo.close(desktop)
}

pub fn a_screen_with_something_to_come_is_not_still_test() {
  let keeps_changing = fn(steps, before) {
    let desktop = resizable(list.append(steps, [Closed]))
    before(desktop)
    assert waldo.wait_until_still(desktop, 200, 600) == Ok(waldo.KeptChanging)
    assert waldo.wait_until_still(desktop, 0, 100) == Ok(waldo.KeptChanging)
    waldo.close(desktop)
  }
  let begun = fn(bytes) {
    keeps_changing([Await(scripted.incremental_request), Send(bytes)], fn(_) {
      Nil
    })
  }
  // A part of an update's header, and the whole header alone.
  begun(<<0, 0>>)
  begun(<<0, 0, 1:16>>)
  // A screenshot without an answer.
  let asked = process.new_subject()
  use desktop <- keeps_changing([Await(scripted.full_request), Tell(asked)])
  let _ = scripted.in_background(fn() { waldo.screenshot(desktop) })
  let assert Ok(Nil) = process.receive(asked, 5000)
  Nil
}

fn log_in_to(width: Int, height: Int) -> List(scripted.Step) {
  list.append(scripted.version("008"), [
    Send(<<1, 1>>),
    Receive(<<1>>),
    Send(<<0:32>>),
    Receive(<<1>>),
    Send(<<width:16, height:16, 32, 24, 0, 1, 255:48, 0, 8, 16, 0:24, 0:32>>),
  ])
}

/// The server has nothing to send for such a screen.
pub fn a_screen_without_area_holds_nothing_up_test() {
  use #(width, height) <- list.each([#(0, 0), #(0, 3), #(3, 0)])
  let connect = fn() {
    let log_in = log_in_to(width, height)
    let config = scripted.config([list.append(log_in, [Closed])])
    let assert Ok(desktop) = waldo.connect(config)
    waldo.with_timeout(desktop, 500)
  }
  let first = connect()
  let assert Ok(shot) = waldo.screenshot(first)
  assert #(shot.width, shot.height, shot.pixels) == #(width, height, <<>>)
  waldo.close(first)
  let second = connect()
  assert waldo.resize(second, 8, 2)
    == Error(error.NotSupported("desktop resizing"))
  waldo.close(second)
}

/// The server's size, which shows that it can resize, comes after the call.
pub fn a_screen_without_area_can_be_resized_test() {
  let config =
    scripted.config([
      list.append(log_in_to(0, 0), [
        Await(wire.pointer_event(0, 0, 0)),
        Send(scripted.update([scripted.desktop_size(0, 0, 0, 0)])),
        Await(resize_request(8, 2)),
        Send(scripted.update([scripted.desktop_size(1, 0, 8, 2)])),
      ]),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  let resized = scripted.in_background(fn() { waldo.resize(desktop, 8, 2) })
  process.sleep(100)
  let assert Ok(Nil) = waldo.move(desktop, 0, 0)
  assert process.receive(resized, 5000) == Ok(Ok(Nil))
  waldo.close(desktop)
}

/// Neither the screenshot that was asked for nor the one behind it.
pub fn a_caller_that_gave_up_gets_no_late_answer_test() {
  let config =
    scripted.config([
      list.append(first_screen(), [
        Await(scripted.full_request),
        Await(wire.pointer_event(0, 1, 1)),
        Drop,
      ]),
    ])
  let leftover =
    scripted.in_background(fn() {
      let assert Ok(desktop) = waldo.connect(config)
      let hasty = waldo.with_timeout(desktop, 100)
      assert waldo.screenshot(hasty) == Error(error.Timeout)
      assert waldo.screenshot(hasty) == Error(error.Timeout)
      process.sleep(50)
      let assert Ok(Nil) = waldo.move(desktop, 1, 1)
      process.new_selector()
      |> process.select_other(fn(message) { message })
      |> process.selector_receive(500)
    })
  assert process.receive(leftover, 5000) == Ok(Error(Nil))
}

pub fn a_resize_that_was_not_sent_refuses_no_other_test() {
  let sent = process.new_subject()
  let desktop =
    resizable([
      Await(scripted.full_request),
      // The rest of this update does not come.
      Send(<<0, 0, 1:16>>),
      Tell(sent),
      Closed,
    ])
  let _ = scripted.in_background(fn() { waldo.screenshot(desktop) })
  let assert Ok(Nil) = process.receive(sent, 5000)
  let hasty = waldo.with_timeout(desktop, 100)
  assert waldo.resize(hasty, 8, 2) == Error(error.Timeout)
  process.sleep(50)
  assert waldo.resize(hasty, 8, 2) == Error(error.Timeout)
  waldo.close(desktop)
}

/// The connection is busy when the first caller's time runs out, and reads the
/// next call before it looks at the time.
pub fn a_busy_connection_forgets_a_resize_that_was_not_sent_test() {
  let asked = process.new_subject()
  let #(desktop, connection) =
    supervise_process(
      scripted.config([
        list.append(scripted.log_in(), [
          Send(resizable_screen()),
          Await(scripted.full_request),
          Tell(asked),
          Await(wire.pointer_event(0, 1, 1)),
          marker(),
          paint(scripted.square(4, new)),
          Await(resize_request(8, 3)),
          Send(scripted.update([scripted.desktop_size(1, 0, 8, 3)])),
        ]),
      ]),
    )
  let _ = scripted.in_background(fn() { waldo.screenshot(desktop) })
  let assert Ok(Nil) = process.receive(asked, 5000)
  let hasty = waldo.with_timeout(desktop, 300)
  let first = scripted.in_background(fn() { waldo.resize(hasty, 8, 2) })
  process.sleep(50)
  suspend(connection)
  let second = scripted.in_background(fn() { waldo.resize(desktop, 8, 3) })
  assert process.receive(first, 5000) == Ok(Error(error.Timeout))
  process.sleep(50)
  resume(connection)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(second, 5000) == Ok(Ok(Nil))
  waldo.close(desktop)
}

pub fn a_busy_connection_that_closes_answers_no_caller_that_gave_up_test() {
  let asked = process.new_subject()
  let #(desktop, connection) =
    supervise_process(
      scripted.config([
        list.append(first_screen(), [
          Await(scripted.full_request),
          Tell(asked),
          Closed,
        ]),
      ]),
    )
  let leftover =
    scripted.in_background(fn() {
      assert waldo.screenshot(waldo.with_timeout(desktop, 300))
        == Error(error.Timeout)
      process.new_selector()
      |> process.select_other(fn(message) { message })
      |> process.selector_receive(500)
    })
  let assert Ok(Nil) = process.receive(asked, 5000)
  suspend(connection)
  let closing = scripted.in_background(fn() { waldo.close(desktop) })
  process.sleep(400)
  resume(connection)
  let assert Ok(Nil) = process.receive(closing, 5000)
  assert process.receive(leftover, 5000) == Ok(Error(Nil))
}

/// The server answers the resize, repaints for it and only then reads what
/// the client did next.
pub fn a_screenshot_after_a_resize_shows_later_input_test() {
  use size <- list.each([2, 8])
  let desktop =
    resizable([
      Await(
        wire.set_desktop_size(size, size, [
          wire.Screen(id: 7, x: 0, y: 0, w: size, h: size, flags: 9),
        ]),
      ),
      Receive(scripted.incremental_request),
      Send(scripted.update([scripted.desktop_size(1, 0, size, size)])),
      Await(<<3, 0, 0:32, size:16, size:16>>),
      paint(scripted.square(size, old)),
      Send(scripted.update([scripted.desktop_size(0, 0, size, size)])),
      paint(scripted.square(size, new)),
    ])
  assert waldo.resize(desktop, size, size) == Ok(Nil)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  let assert Ok(shot) = waldo.screenshot(desktop)
  assert shot.pixels
    == bit_array.concat(list.repeat(<<0, 255, 0, 255>>, size * size))
  waldo.close(desktop)
}

pub fn a_resize_without_an_answer_holds_a_screenshot_until_it_ends_test() {
  let asked = process.new_subject()
  let desktop =
    resizable([
      Await(resize_request(8, 2)),
      Receive(scripted.incremental_request),
      Tell(asked),
      Receive(wire.pointer_event(0, 1, 1)),
      Await(scripted.full_request),
      marker(),
      paint(scripted.square(4, new)),
    ])
  let resized =
    scripted.in_background(fn() {
      waldo.resize(waldo.with_timeout(desktop, 300), 8, 2)
    })
  let assert Ok(Nil) = process.receive(asked, 5000)
  let colour = scripted.in_background(fn() { screen_colour(desktop) })
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(colour, 5000) == Ok(<<0, 255, 0>>)
  assert process.receive(resized, 0) == Ok(Error(error.Timeout))
  waldo.close(desktop)
}

pub fn a_drop_answers_a_resize_before_the_first_screen_test() {
  let config =
    scripted.config([
      list.append(scripted.log_in(), [
        Await(wire.pointer_event(0, 1, 1)),
        Drop,
      ]),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  let resized = scripted.in_background(fn() { waldo.resize(desktop, 8, 2) })
  let _ = waldo.move(desktop, 1, 1)
  assert process.receive(resized, 5000)
    == Ok(Error(error.Disconnected("the server closed the connection")))
}

pub fn a_resize_the_server_refuses_test() {
  let config =
    scripted.config([
      list.append(scripted.log_in(), [
        Send(resizable_screen()),
        Await(resize_request(8, 2)),
        Send(scripted.update([scripted.desktop_size(1, 1, 4, 4)])),
      ]),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  assert waldo.resize(desktop, 8, 2)
    == Error(error.ResizeRefused("resizing is administratively prohibited"))
  assert waldo.info(desktop) == Ok(waldo.Info(4, 4, "test"))
  waldo.close(desktop)
}

pub fn a_server_that_cannot_resize_test() {
  let assert Ok(desktop) = waldo.connect(scripted.config([first_screen()]))
  assert waldo.resize(desktop, 8, 2)
    == Error(error.NotSupported("desktop resizing"))
  waldo.close(desktop)
}

pub fn a_drop_answers_a_resize_and_a_screenshot_test() {
  let asked = process.new_subject()
  let config =
    scripted.config([
      list.append(scripted.log_in(), [
        Send(resizable_screen()),
        Await(resize_request(8, 2)),
        Tell(asked),
        Await(wire.pointer_event(0, 1, 1)),
        Drop,
      ]),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  let resized = scripted.in_background(fn() { waldo.resize(desktop, 8, 2) })
  let assert Ok(Nil) = process.receive(asked, 5000)
  let shot = scripted.in_background(fn() { waldo.screenshot(desktop) })
  let still =
    scripted.in_background(fn() {
      waldo.wait_until_still(desktop, 60_000, 60_000)
    })
  let _ = waldo.move(desktop, 1, 1)
  let dropped = error.Disconnected("the server closed the connection")
  assert process.receive(resized, 5000) == Ok(Error(dropped))
  assert process.receive(shot, 5000) == Ok(Error(dropped))
  assert process.receive(still, 5000) == Ok(Error(dropped))
}

// --- Bad messages -----------------------------------------------------------

pub fn a_bad_message_leaves_the_clipboard_before_it_test() {
  let config =
    scripted.config([
      list.append(first_screen(), [
        Await(wire.pointer_event(0, 1, 1)),
        Send(<<3, 0:24, 4:32, "kept":utf8, 99>>),
      ]),
    ])
  let desktop = supervise(config)
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(events, 5000) == Ok(event.ClipboardChanged("kept"))
  let assert Ok(event.Disconnected(error.ProtocolViolation(_))) =
    process.receive(events, 5000)
  assert waldo.clipboard(desktop) == Ok(Some("kept"))
}

pub fn a_bad_message_after_a_screenshot_answers_it_once_test() {
  let answer =
    bit_array.append(scripted.update([scripted.square(4, new)]), <<99>>)
  let config =
    scripted.config([
      list.append(first_screen(), [Await(scripted.full_request), Send(answer)]),
    ])
  // In a process of its own: the tests share one mailbox, where events of
  // other tests may still arrive.
  let leftover =
    scripted.in_background(fn() {
      let assert Ok(desktop) = waldo.connect(config)
      let assert Ok(_) = waldo.screenshot(desktop)
      process.new_selector()
      |> process.select_other(fn(message) { message })
      |> process.selector_receive(500)
    })
  assert process.receive(leftover, 5000) == Ok(Error(Nil))
}

// --- Input -----------------------------------------------------------------

/// Runs `call` and checks that it sends exactly `events`.
fn sends(
  events: List(BitArray),
  call: fn(waldo.Desktop) -> Result(Nil, error.Error),
) -> Nil {
  let sent = process.new_subject()
  // The marker shows that nothing else came before it.
  let marker = wire.key_event(True, 0x7a)
  let config =
    scripted.config([
      list.append(first_screen(), [
        Receive(bit_array.concat(list.append(events, [marker]))),
        Tell(sent),
      ]),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  let assert Ok(Nil) = call(desktop)
  let assert Ok(letter_z) = key.character("z")
  let assert Ok(Nil) = waldo.key_down(desktop, letter_z)
  assert process.receive(sent, 5000) == Ok(Nil)
  waldo.close(desktop)
}

pub fn clicks_test() {
  let click = fn(mask) {
    [wire.pointer_event(mask, 1, 2), wire.pointer_event(0, 1, 2)]
  }
  let move = wire.pointer_event(0, 1, 2)
  sends([move, ..click(1)], waldo.click(_, 1, 2))
  sends([move, ..click(4)], waldo.right_click(_, 1, 2))
  sends([move, ..list.append(click(1), click(1))], waldo.double_click(_, 1, 2))
  sends([move, ..click(2)], waldo.click_with(_, 1, 2, waldo.MiddleButton, 0))
  sends([move, ..click(16)], waldo.scroll(_, 1, 2, waldo.ScrollDown, 1))
}

pub fn a_held_button_stays_down_while_the_pointer_moves_test() {
  sends(
    [
      wire.pointer_event(2, 0, 0),
      wire.pointer_event(2, 3, 1),
      wire.pointer_event(0, 3, 1),
    ],
    fn(desktop) {
      let assert Ok(Nil) = waldo.press_button(desktop, waldo.MiddleButton)
      let assert Ok(Nil) = waldo.move(desktop, 3, 1)
      waldo.release_button(desktop, waldo.MiddleButton)
    },
  )
}

pub fn keys_release_in_reverse_order_test() {
  let control = key.keysym(key.control)
  let assert Ok(letter_c) = key.character("c")
  let chord = [
    wire.key_event(True, control),
    wire.key_event(True, 0x63),
    wire.key_event(False, 0x63),
    wire.key_event(False, control),
  ]
  sends(chord, waldo.press(_, "ctrl+c"))
  sends(chord, waldo.press_keys(_, [key.control, letter_c]))
  sends([wire.key_event(False, control)], waldo.key_up(_, key.control))
}

/// Text and chords are read whole before anything is sent.
pub fn text_or_a_chord_that_is_refused_sends_nothing_test() {
  let next = process.new_subject()
  let config =
    scripted.config([
      list.append(first_screen(), [
        Receive(wire.pointer_event(0, 1, 1)),
        Tell(next),
      ]),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  assert waldo.type_text(desktop, "a\u{1}b") == Error(error.CannotType("\u{1}"))
  assert waldo.press(desktop, "a+nope")
    == Error(error.InvalidChord(key.UnknownKey("nope")))
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(next, 5000) == Ok(Nil)
  waldo.close(desktop)
}

pub fn a_line_end_is_one_enter_test() {
  let typed = fn(keysyms) {
    list.flat_map(keysyms, fn(keysym) {
      [wire.key_event(True, keysym), wire.key_event(False, keysym)]
    })
  }
  let enter = key.keysym(key.enter)
  sends(typed([0x61, enter, 0x62]), waldo.type_text(_, "a\r\nb"))
  sends(typed([0x61, enter, 0x62]), waldo.type_text(_, "a\nb"))
  sends(typed([enter, enter]), waldo.type_text(_, "\r\r"))
  sends(typed([enter, enter]), waldo.type_text(_, "\n\r\n"))
}

// --- Compressed rectangles --------------------------------------------------

pub fn each_compressed_encoding_keeps_one_stream_test() {
  // Two halves of one zlib stream, so the second needs the first's state.
  let rectangles = fn(encoding, data) {
    let #(first, second) = halves(data)
    list.map([first, second], fn(half) {
      let length = bit_array.byte_size(half)
      scripted.update([
        <<0:32, 4:16, 4:16, encoding:32, length:32, half:bits>>,
      ])
    })
  }
  let zlib = rectangles(6, bit_array.concat(list.repeat(new, 16)))
  let zrle = rectangles(16, <<1, 0, 0, 255>>)
  let answers =
    list.flat_map(list.append(zlib, zrle), fn(update) {
      [Await(scripted.full_request), Send(update)]
    })
  let assert Ok(desktop) =
    waldo.connect(scripted.config([list.append(first_screen(), answers)]))
  assert screen_colour(desktop) == <<0, 255, 0>>
  assert screen_colour(desktop) == <<0, 255, 0>>
  assert screen_colour(desktop) == <<0, 0, 255>>
  assert screen_colour(desktop) == <<0, 0, 255>>
  waldo.close(desktop)
}

/// `data` twice in one zlib stream, cut where the first copy ends.
@external(erlang, "scripted_ffi", "halves")
fn halves(data: BitArray) -> #(BitArray, BitArray)

pub fn a_copy_from_outside_the_screen_ends_the_connection_test() {
  let copy_from = fn(x, y) {
    let copy = <<0:32, 2:16, 2:16, 1:32, x:16, y:16>>
    let config =
      scripted.config([
        list.append(first_screen(), [
          Await(scripted.full_request),
          Send(scripted.update([scripted.square(4, old), copy])),
        ]),
      ])
    let assert Ok(desktop) = waldo.connect(config)
    waldo.screenshot(desktop)
  }
  let refused =
    Error(error.ProtocolViolation("CopyRect from outside the screen"))
  let assert Ok(_) = copy_from(2, 2)
  assert copy_from(3, 0) == refused
  assert copy_from(0, 3) == refused
}

// --- Names ------------------------------------------------------------------

pub fn a_new_desktop_name_test() {
  let named = fn(name) { scripted.update([scripted.desktop_name(name)]) }
  let config =
    scripted.config([
      list.append(first_screen(), [
        Await(wire.pointer_event(0, 1, 1)),
        Send(named(<<"été":utf8>>)),
        Send(named(<<0xe9, "t":utf8, 0xe9>>)),
      ]),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(events, 5000) == Ok(event.Renamed("été"))
  assert process.receive(events, 5000) == Ok(event.Renamed("été"))
  waldo.close(desktop)
}

// --- Supervised -------------------------------------------------------------

fn supervise(config) -> waldo.Desktop {
  let #(desktop, _) = supervise_process(config)
  desktop
}

fn supervise_process(config) -> #(waldo.Desktop, process.Pid) {
  let name = process.new_name("waldo_supervised")
  let assert Ok(_) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(waldo.supervised(config, name))
    |> supervisor.start
  let assert Ok(connection) = process.named(name)
  #(waldo.named(name), connection)
}

pub fn a_connection_between_logins_answers_what_it_can_test() {
  // A login that fails each time.
  let refuse =
    list.append(scripted.version("008"), [
      Send(<<0>>),
      Send(<<2:32, "no":utf8>>),
    ])
  let desktop = supervise(scripted.config(list.repeat(refuse, 10)))
  let unavailable =
    error.Disconnected("reconnecting after: authentication failed: no")
  assert waldo.info(desktop) == Error(unavailable)
  assert waldo.move(desktop, 1, 1) == Error(unavailable)
  assert waldo.set_clipboard(desktop, "x") == Error(unavailable)
  assert waldo.resize(desktop, 1, 1) == Error(unavailable)
  let assert Error(shot) = waldo.screenshot(desktop)
  assert shot == unavailable
  assert waldo.wait_until_still(desktop, 1, 1) == Error(unavailable)
  assert waldo.clipboard(desktop) == Ok(None)
  waldo.close(desktop)
  assert waldo.info(desktop)
    == Error(error.Disconnected("the connection is not running"))
}

pub fn a_reconnect_keeps_the_clipboard_and_the_subscribers_test() {
  let lost = [
    Await(wire.pointer_event(0, 1, 1)),
    Send(<<3, 0:24, 4:32, "kept":utf8>>),
    Drop,
  ]
  let config =
    scripted.config([
      list.append(first_screen(), lost),
      list.append(first_screen(), [
        Await(wire.pointer_event(0, 2, 2)),
        Send(<<2>>),
      ]),
    ])
  let desktop = supervise(config)
  let events = process.new_subject()
  let removed = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let assert Ok(Nil) = waldo.subscribe(desktop, removed)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(events, 5000) == Ok(event.ClipboardChanged("kept"))
  let dropped = error.Disconnected("the server closed the connection")
  assert process.receive(events, 5000) == Ok(event.Disconnected(dropped))
  // Between logins, if this machine is quick enough; the same after.
  let late = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, late)
  waldo.unsubscribe(desktop, removed)
  assert waldo.clipboard(desktop) == Ok(Some("kept"))
  assert process.receive(events, 5000) == Ok(event.Reconnected)
  assert waldo.clipboard(desktop) == Ok(Some("kept"))
  let assert Ok(Nil) = waldo.move(desktop, 2, 2)
  assert process.receive(events, 5000) == Ok(event.Bell)
  assert drain(late, [])
    |> list.filter(fn(seen) { seen != event.Reconnected })
    == [event.Bell]
  assert list.contains(drain(removed, []), event.Bell) == False
  waldo.close(desktop)
}

fn drain(events, seen) {
  case process.receive(events, 100) {
    Ok(received) -> drain(events, [received, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

pub fn subscribing_twice_tells_each_event_once_test() {
  let config =
    scripted.config([
      list.append(first_screen(), [
        Await(wire.pointer_event(0, 1, 1)),
        Send(<<2>>),
      ]),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  assert process.receive(events, 5000) == Ok(event.Bell)
  waldo.close(desktop)
  let assert Ok(event.Disconnected(_)) = process.receive(events, 5000)
  assert process.receive(events, 0) == Error(Nil)
}

// --- Logging in again -------------------------------------------------------

@external(erlang, "scripted_ffi", "login_process")
fn login_process(connection: process.Pid) -> process.Pid

@external(erlang, "scripted_ffi", "suspend")
fn suspend(pid: process.Pid) -> Nil

@external(erlang, "scripted_ffi", "resume")
fn resume(pid: process.Pid) -> Nil

fn await_exit(pid: process.Pid) -> Nil {
  let monitor = process.monitor(pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(5000)
  Nil
}

/// Answers the login's own request, then a screenshot.
fn screens() -> List(scripted.Step) {
  let screen = Send(scripted.update([scripted.square(4, new)]))
  [screen, Await(scripted.full_request), screen]
}

/// A supervised connection whose first session dropped and whose next login
/// has begun. Its server then follows `login`, and `then` for the login after.
fn logging_in_again(
  login: List(scripted.Step),
  then: List(List(scripted.Step)),
) -> #(waldo.Desktop, process.Pid) {
  let trying = process.new_subject()
  let first =
    list.append(first_screen(), [Await(wire.pointer_event(0, 1, 1)), Drop])
  let second = list.flatten([scripted.version("008"), [Tell(trying)], login])
  let supervised = supervise_process(scripted.config([first, second, ..then]))
  let assert Ok(Nil) = waldo.move(supervised.0, 1, 1)
  let assert Ok(Nil) = process.receive(trying, 5000)
  // Any answer shows that the connection has the login process on record.
  let assert Ok(_) = waldo.clipboard(supervised.0)
  supervised
}

pub fn a_call_during_a_login_is_answered_at_once_test() {
  let #(desktop, _) = logging_in_again([], [])
  let assert Error(error.Disconnected("reconnecting after: " <> _)) =
    waldo.info(waldo.with_timeout(desktop, 1000))
}

pub fn closing_during_a_login_ends_it_test() {
  let closed = process.new_subject()
  let #(desktop, connection) = logging_in_again([Closed, Tell(closed)], [])
  waldo.close(waldo.with_timeout(desktop, 1000))
  await_exit(connection)
  assert process.receive(closed, 1000) == Ok(Nil)
}

pub fn a_login_process_that_dies_is_followed_by_another_login_test() {
  let closed = process.new_subject()
  let #(desktop, connection) =
    logging_in_again([Closed, Tell(closed)], [
      list.append(scripted.log_in(), screens()),
    ])
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  process.kill(login_process(connection))
  assert process.receive(closed, 1000) == Ok(Nil)
  // The connection itself lived on, with its subscribers.
  assert process.receive(events, 5000) == Ok(event.Reconnected)
  assert screen_colour(desktop) == <<0, 255, 0>>
}

@external(erlang, "erlang", "element")
fn element(index: Int, desktop: waldo.Desktop) -> Subject(session.Message)

/// The moment between telling a result and handing the socket over is too
/// short to hit, so the test tells the result in the login process's place.
pub fn a_login_process_killed_before_the_hand_over_test() {
  let closed = process.new_subject()
  let #(desktop, connection) = logging_in_again([Closed], [])
  let login = login_process(connection)
  let other =
    scripted.config([
      list.append(scripted.version("008"), [
        Send(<<1, 1>>),
        Receive(<<1>>),
        Send(<<0:32>>),
        Receive(<<1>>),
        Send(scripted.server_init),
        Closed,
        Tell(closed),
      ]),
    ])
  let assert Ok(logged_in) = handshake.run(other)
  process.send(element(2, desktop), session.LoggedIn(login, Ok(logged_in)))
  process.kill(login)
  assert process.receive(closed, 1000) == Ok(Nil)
  let assert Error(error.Disconnected(reason)) = waldo.info(desktop)
  assert string.ends_with(reason, "the login process exited")
}

pub fn a_login_that_ends_after_a_close_leaves_no_socket_test() {
  let closed = process.new_subject()
  let gate = process.spawn_unlinked(fn() { process.sleep_forever() })
  let #(desktop, connection) =
    logging_in_again(
      [
        Send(<<1, 1>>),
        Receive(<<1>>),
        Send(<<0:32>>),
        Receive(<<1>>),
        Outlive(gate),
        Send(scripted.server_init),
        Closed,
        Tell(closed),
      ],
      [],
    )
  let login = login_process(connection)
  suspend(connection)
  let closing = scripted.in_background(fn() { waldo.close(desktop) })
  process.kill(gate)
  // The login has handed its socket over, behind the close.
  await_exit(login)
  resume(connection)
  let assert Ok(_) = process.receive(closing, 5000)
  await_exit(connection)
  assert process.receive(closed, 1000) == Ok(Nil)
}

pub fn an_anonymous_tls_session_is_handed_over_test() {
  tls_reconnect(257, False)
}

pub fn a_certificate_tls_session_is_handed_over_test() {
  tls_reconnect(260, True)
}

fn tls_reconnect(subtype: Int, certificate: Bool) -> Nil {
  let log_in =
    list.flatten([
      scripted.version("008"),
      scripted.vencrypt(subtype),
      [Send(<<1>>), StartTls(certificate), Send(<<0:32>>)],
      scripted.enter(),
    ])
  let config =
    scripted.config([
      list.append(log_in, [Await(wire.pointer_event(0, 1, 1)), Drop]),
      list.append(log_in, screens()),
    ])
  let desktop = supervise(Config(..config, encryption: Required(Unverified)))
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let assert Ok(Nil) = waldo.move(desktop, 1, 1)
  let assert Ok(event.Disconnected(_)) = process.receive(events, 5000)
  assert process.receive(events, 5000) == Ok(event.Reconnected)
  assert screen_colour(desktop) == <<0, 255, 0>>
}
