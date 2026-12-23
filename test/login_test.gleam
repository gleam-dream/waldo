//// Every way to log in, against scripted servers.

import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/result
import gleam/string
import scripted.{
  type Step, Check, Outlive, Receive, ReceiveSlowly, Send, Sleep, StartTls, Tell,
}
import waldo
import waldo/config.{
  type Config, Account, Config, NoCredentials, Password, Required,
  SystemCertificates, Unverified,
}
import waldo/error
import waldo/event
import waldo/internal/handshake
import waldo/internal/native
import waldo/internal/protocol/wire
import waldo/internal/session

const accepted = <<0:32>>

const account = Account("ann", "secret")

/// Logs in through `security`, sent after the version exchange, and checks
/// that both sides reached the end.
fn logs_in(
  minor: String,
  security: List(Step),
  change: fn(Config) -> Config,
) -> Nil {
  let done = process.new_subject()
  let assert Ok(desktop) = waldo.connect(change(script(minor, security, done)))
  let assert Ok(Nil) = process.receive(done, 5000)
  let assert Ok(info) = waldo.info(desktop)
  assert info == waldo.Info(4, 4, "test")
  waldo.close(desktop)
}

fn script(minor: String, security: List(Step), done: Subject(Nil)) -> Config {
  scripted.config([
    list.flatten([
      scripted.version(minor),
      security,
      scripted.enter(),
      [Tell(done)],
    ]),
  ])
}

fn with(credentials: config.Credentials) -> fn(Config) -> Config {
  fn(config) { Config(..config, credentials:) }
}

fn vnc_login(password: String) -> List(Step) {
  let challenge = <<1:64, 2:64>>
  [
    Send(challenge),
    Receive(handshake.vnc_response(password, challenge)),
    Send(accepted),
  ]
}

fn plain_login(username: String, password: String) -> List(Step) {
  let username = bit_array.from_string(username)
  let password = bit_array.from_string(password)
  [
    Receive(<<
      bit_array.byte_size(username):32,
      bit_array.byte_size(password):32,
      username:bits,
      password:bits,
    >>),
    Send(accepted),
  ]
}

// --- Plain security types ---------------------------------------------------

pub fn none_has_a_result_only_from_rfb_38_test() {
  logs_in("003", [Send(<<1:32>>)], with(NoCredentials))
  logs_in("007", [Send(<<1, 1>>), Receive(<<1>>)], with(NoCredentials))
  logs_in(
    "008",
    [Send(<<1, 1>>), Receive(<<1>>), Send(accepted)],
    with(NoCredentials),
  )
}

pub fn vnc_password_test() {
  logs_in("003", [Send(<<2:32>>), ..vnc_login("pw")], with(Password("pw")))
  logs_in(
    "008",
    [Send(<<1, 2>>), Receive(<<2>>), ..vnc_login("secret")],
    with(account),
  )
}

pub fn a_server_chosen_type_that_does_not_fit_is_refused_test() {
  let config =
    scripted.config([list.append(scripted.version("003"), [Send(<<2:32>>)])])
  assert waldo.connect(config) == Error(error.NoAcceptableSecurity([2]))
}

pub fn a_refusal_carries_the_servers_reason_test() {
  // 0xe9 alone is not UTF-8; it is é in Latin-1.
  let reason = <<4:32, "caf":utf8, 0xe9>>
  let refused = Error(error.AuthenticationFailed("café"))
  assert waldo.connect(
      scripted.config([
        list.append(scripted.version("008"), [Send(<<0>>), Send(reason)]),
      ]),
    )
    == refused
  assert waldo.connect(
      scripted.config([
        list.append(scripted.version("008"), [
          Send(<<1, 1>>),
          Receive(<<1>>),
          Send(<<1:32>>),
          Send(reason),
        ]),
      ]),
    )
    == refused
}

@external(erlang, "scripted_ffi", "decrypt")
fn decrypt(key: BitArray, data: BitArray) -> BitArray

pub fn apple_account_test() {
  // The 1024-bit prime of RFC 2409, group 2.
  let assert Ok(prime) =
    bit_array.base16_decode(
      "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74"
      <> "020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F1437"
      <> "4FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
      <> "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF",
    )
  let generator = <<2:16>>
  let #(public, private) = native.dh_generate(prime, generator)
  let pad = fn(bytes) {
    let missing = 128 - bit_array.byte_size(bytes)
    bit_array.concat([native.repeat(<<0>>, missing), bytes])
  }
  let check = fn(response) {
    let assert <<encrypted:bytes-size(128), client_key:bytes-size(128)>> =
      response
    let secret = native.dh_compute(client_key, private, prime, generator)
    let assert <<username:bytes-size(64), password:bytes-size(64)>> =
      decrypt(native.md5(pad(secret)), encrypted)
    let assert <<"ann":utf8, 0, _:bits>> = username
    let assert <<"secret":utf8, 0, _:bits>> = password
    True
  }
  logs_in(
    "008",
    [
      Send(<<1, 30>>),
      Receive(<<30>>),
      Send(<<generator:bits, 128:16, prime:bits, { pad(public) }:bits>>),
      Check(256, check),
      Send(accepted),
    ],
    with(account),
  )
}

// --- VeNCrypt ---------------------------------------------------------------

pub fn vencrypt_without_tls_test() {
  // None has a result here in every version.
  logs_in(
    "007",
    list.append(scripted.vencrypt(1), [Send(accepted)]),
    with(NoCredentials),
  )
  logs_in(
    "008",
    list.append(scripted.vencrypt(2), vnc_login("pw")),
    with(Password("pw")),
  )
  logs_in(
    "008",
    list.append(scripted.vencrypt(256), plain_login("ann", "secret")),
    with(account),
  )
}

pub fn vencrypt_anonymous_tls_test() {
  tls_logins(257, 258, 259, False)
}

pub fn vencrypt_certificate_tls_test() {
  tls_logins(260, 261, 262, True)
}

fn tls_logins(none: Int, vnc: Int, plain: Int, certificate: Bool) -> Nil {
  let login = fn(subtype, steps, credentials) {
    logs_in(
      "008",
      list.flatten([
        scripted.vencrypt(subtype),
        [Send(<<1>>), StartTls(certificate)],
        steps,
      ]),
      fn(config) {
        Config(..config, credentials:, encryption: Required(Unverified))
      },
    )
  }
  login(none, [Send(accepted)], NoCredentials)
  login(vnc, vnc_login("pw"), Password("pw"))
  login(plain, plain_login("ann", "secret"), account)
}

pub fn an_untrusted_certificate_is_refused_test() {
  let config =
    scripted.config([
      list.flatten([
        scripted.version("008"),
        scripted.vencrypt(260),
        [Send(<<1>>), StartTls(True)],
      ]),
    ])
  let assert Error(error.ConnectionFailed("TLS: {tls_alert,{unknown_ca," <> _)) =
    waldo.connect(Config(..config, encryption: Required(SystemCertificates)))
}

pub fn a_declined_tls_subtype_test() {
  let config =
    scripted.config([
      list.flatten([
        scripted.version("008"),
        scripted.vencrypt(257),
        [Send(<<0>>)],
      ]),
    ])
  assert waldo.connect(config)
    == Error(error.AuthenticationFailed("server declined the TLS subtype"))
}

// --- Servers that read slowly or not at all ---------------------------------

const second = 1000

/// Connects with a limit of one second to a server that lets the client in,
/// over TLS or not, and then plays `steps`.
fn connect_with_a_short_limit(tls: Bool, steps: List(Step)) -> waldo.Desktop {
  let #(login, encryption) = case tls {
    False -> #(
      [Send(<<1, 1>>), Receive(<<1>>), Send(accepted)],
      config.new("").encryption,
    )
    True -> #(
      list.append(scripted.vencrypt(260), [
        Send(<<1>>),
        StartTls(True),
        Send(accepted),
      ]),
      Required(Unverified),
    )
  }
  let config =
    scripted.config([
      list.flatten([scripted.version("008"), login, scripted.enter(), steps]),
    ])
  let assert Ok(desktop) =
    waldo.connect(Config(..config, connect_timeout: second, encryption:))
  waldo.with_timeout(desktop, 9 * second)
}

fn a_server_that_stops_reading(tls: Bool) -> Nil {
  let desktop = connect_with_a_short_limit(tls, [Sleep(15 * second)])
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  // The first write fills the buffers, and the next one waits for them.
  let assert Ok(Nil) =
    waldo.set_clipboard(desktop, string.repeat("x", 12_000_000))
  let assert Error(error.Disconnected(_)) = waldo.move(desktop, 1, 1)
  // Closing does not wait for the server either.
  let assert Ok(event.Disconnected(_)) = process.receive(events, second)
  Nil
}

pub fn a_server_that_stops_reading_is_disconnected_test() {
  a_server_that_stops_reading(False)
}

pub fn a_tls_server_that_stops_reading_is_disconnected_test() {
  a_server_that_stops_reading(True)
}

/// The server takes three seconds for the clipboard, longer than the limit,
/// but never stops. The next message waits behind it and arrives whole.
fn a_server_that_reads_slowly(tls: Bool) -> Nil {
  let read = process.new_subject()
  let text = string.repeat("x", 12_000_000)
  let desktop =
    connect_with_a_short_limit(tls, [
      ReceiveSlowly(bit_array.append(
        wire.client_cut_text(text),
        wire.pointer_event(0, 1, 1),
      )),
      Tell(read),
    ])
  assert waldo.set_clipboard(desktop, text) == Ok(Nil)
  assert waldo.move(desktop, 1, 1) == Ok(Nil)
  assert process.receive(read, 5 * second) == Ok(Nil)
  waldo.close(desktop)
}

pub fn a_server_that_reads_slowly_stays_connected_test() {
  a_server_that_reads_slowly(False)
}

pub fn a_tls_server_that_reads_slowly_stays_connected_test() {
  a_server_that_reads_slowly(True)
}

// --- Servers that write while the client waits for them --------------------

/// The server reads the start of the clipboard, plays `steps` and only then
/// reads the rest, with the message behind it.
fn a_server_that_writes_first(
  tls: Bool,
  steps: List(Step),
) -> #(waldo.Desktop, process.Subject(event.Event), Result(Nil, error.Error)) {
  let text = string.repeat("x", 12_000_000)
  let assert <<first:bytes-size(1), rest:bits>> = wire.client_cut_text(text)
  let desktop =
    connect_with_a_short_limit(
      tls,
      list.flatten([
        [Receive(first)],
        steps,
        [Receive(bit_array.append(rest, wire.pointer_event(0, 1, 1)))],
        [Send(server_text("done"))],
      ]),
    )
  let events = process.new_subject()
  let assert Ok(Nil) = waldo.subscribe(desktop, events)
  let assert Ok(Nil) = waldo.set_clipboard(desktop, text)
  #(desktop, events, waldo.move(desktop, 1, 1))
}

fn server_text(text: String) -> BitArray {
  <<3, 0:24, bit_array.byte_size(<<text:utf8>>):32, text:utf8>>
}

/// A clipboard of `size` megabytes, in parts: Erlang returns at once from a
/// single send, whatever its size.
fn megabytes(size: Int) -> List(Step) {
  let part = Send(<<string.repeat("y", 1_000_000):utf8>>)
  [Send(<<3, 0:24, { size * 1_000_000 }:32>>), ..list.repeat(part, size)]
}

fn a_server_that_writes_much(tls: Bool) -> Nil {
  let #(desktop, events, moved) = a_server_that_writes_first(tls, megabytes(30))
  assert moved == Ok(Nil)
  // What came during the wait is handled, and what comes later follows it.
  let assert Ok(event.ClipboardChanged(text)) =
    process.receive(events, 3 * second)
  assert string.length(text) == 30_000_000
  assert process.receive(events, 3 * second)
    == Ok(event.ClipboardChanged("done"))
  waldo.close(desktop)
}

pub fn a_server_that_writes_much_before_it_reads_test() {
  a_server_that_writes_much(False)
}

pub fn a_tls_server_that_writes_much_before_it_reads_test() {
  a_server_that_writes_much(True)
}

/// Any byte from the server starts the limit of one second again.
pub fn a_server_that_writes_now_and_then_test() {
  let ring = [Send(<<2>>), Sleep(400)]
  let steps = list.flatten(list.repeat(ring, 6))
  let #(desktop, _, moved) = a_server_that_writes_first(False, steps)
  assert moved == Ok(Nil)
  waldo.close(desktop)
}

/// The connection keeps only so much for later.
pub fn a_server_that_writes_too_much_before_it_reads_test() {
  let #(_, _, moved) = a_server_that_writes_first(False, megabytes(100))
  assert moved == Error(error.Disconnected("the server stopped reading"))
}

// --- Endings while the client waits for the server --------------------------

@external(erlang, "erlang", "element")
fn element(index: Int, desktop: waldo.Desktop) -> Subject(session.Message)

/// A connection whose move waits for a server that rings now and then, for 12
/// seconds, and reads nothing.
fn waiting_for_a_deaf_server(tls: Bool) -> #(waldo.Desktop, process.Pid) {
  let ring = [Send(<<2>>), Sleep(300)]
  let desktop =
    connect_with_a_short_limit(tls, list.flatten(list.repeat(ring, 40)))
  let text = string.repeat("x", 12_000_000)
  let assert Ok(Nil) = waldo.set_clipboard(desktop, text)
  let assert Ok(connection) = process.subject_owner(element(2, desktop))
  let _ = scripted.in_background(fn() { waldo.move(desktop, 1, 1) })
  #(desktop, connection)
}

fn ends_within(pid: process.Pid, time: Int) -> Bool {
  let monitor = process.monitor(pid)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { True })
  |> process.selector_receive(time)
  |> result.unwrap(False)
}

fn closing_ends_the_wait(tls: Bool) -> Nil {
  let #(desktop, connection) = waiting_for_a_deaf_server(tls)
  // Longer than the limit, which the bells start again.
  process.sleep(3 * second / 2)
  assert process.is_alive(connection)
  waldo.close(waldo.with_timeout(desktop, 0))
  assert ends_within(connection, 4 * second)
}

pub fn closing_ends_the_wait_for_a_server_test() {
  closing_ends_the_wait(False)
}

pub fn closing_ends_the_wait_for_a_tls_server_test() {
  closing_ends_the_wait(True)
}

pub fn the_owners_end_ends_the_wait_for_a_server_test() {
  let started = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      process.send(started, waiting_for_a_deaf_server(False).1)
      process.sleep_forever()
    })
  let assert Ok(connection) = process.receive(started, 5 * second)
  process.kill(owner)
  assert ends_within(connection, 4 * second)
}

/// A supervised connection would log in again after a drop.
pub fn closing_a_supervised_connection_ends_the_wait_test() {
  let name = process.new_name("waldo_deaf_server")
  let ring = [Send(<<2>>), Sleep(300)]
  let steps =
    list.append(scripted.log_in(), list.flatten(list.repeat(ring, 40)))
  let config = Config(..scripted.config([steps]), connect_timeout: second)
  let assert Ok(started) = waldo.supervised(config, name).start()
  process.unlink(started.pid)
  let desktop = waldo.named(name, 5 * second)
  let text = string.repeat("x", 12_000_000)
  let assert Ok(Nil) = waldo.set_clipboard(desktop, text)
  let _ = scripted.in_background(fn() { waldo.move(desktop, 1, 1) })
  waldo.close(desktop)
  assert ends_within(started.pid, 4 * second)
}

/// What was sent before a close still goes out, for longer than the limit, as
/// long as the server reads.
pub fn closing_lets_a_slow_server_read_what_was_sent_test() {
  let read = process.new_subject()
  let text = string.repeat("x", 12_000_000)
  let desktop =
    connect_with_a_short_limit(False, [
      ReceiveSlowly(bit_array.append(
        wire.client_cut_text(text),
        wire.pointer_event(0, 1, 1),
      )),
      Tell(read),
    ])
  assert waldo.set_clipboard(desktop, text) == Ok(Nil)
  let moved = scripted.in_background(fn() { waldo.move(desktop, 1, 1) })
  waldo.close(desktop)
  assert process.receive(moved, second) == Ok(Ok(Nil))
  assert process.receive(read, 5 * second) == Ok(Nil)
}

/// What was read ahead can still wait to be handled when more arrives.
pub fn a_pause_keeps_the_order_of_what_came_test() {
  let port = scripted.serve([[Send(<<"b":utf8>>), Sleep(second)]])
  let assert Ok(socket) = native.connect("127.0.0.1", port, second)
  assert native.resume(socket, <<"a":utf8>>) == Ok(Nil)
  assert native.activate(socket) == Ok(Nil)
  process.sleep(200)
  assert native.pause(socket) == <<"ab":utf8>>
  assert native.read(socket, 10) == Error(native.TimedOut)
  native.close(socket)
}

// --- Servers that stop reading during the login -----------------------------

/// The limit holds although the password is more than the network takes.
fn times_out_with_a_password_nobody_reads(
  security: List(Step),
  then: List(Step),
) -> Nil {
  let gate = process.spawn_unlinked(fn() { process.sleep(8000) })
  let config =
    scripted.config([
      list.flatten([
        scripted.version("008"),
        security,
        then,
        [Outlive(gate)],
      ]),
    ])
  let credentials = Account("ann", string.repeat("x", 12_000_000))
  let answer =
    scripted.in_background(fn() {
      handshake.run(Config(..config, connect_timeout: 1000, credentials:))
    })
  assert process.receive(answer, 2000) == Ok(Error(error.Timeout))
}

pub fn a_server_that_stops_reading_during_the_login_test() {
  times_out_with_a_password_nobody_reads(scripted.vencrypt(256), [])
}

/// The client's next message waits behind the password.
pub fn a_server_that_lets_in_without_reading_test() {
  times_out_with_a_password_nobody_reads(scripted.vencrypt(256), [
    Send(accepted),
  ])
}

fn x509_plain() -> List(Step) {
  list.append(scripted.vencrypt(262), [Send(<<1>>), StartTls(True)])
}

pub fn a_tls_server_that_stops_reading_during_the_login_test() {
  times_out_with_a_password_nobody_reads(x509_plain(), [])
}

pub fn a_tls_server_that_lets_in_without_reading_test() {
  times_out_with_a_password_nobody_reads(x509_plain(), [Send(accepted)])
}

/// Only a failed login drops what is unsent.
pub fn closing_after_a_login_still_sends_everything_test() {
  let read = process.new_subject()
  let text = string.repeat("x", 12_000_000)
  let config =
    scripted.config([
      list.append(scripted.log_in(), [
        Receive(wire.client_cut_text(text)),
        Tell(read),
      ]),
    ])
  let assert Ok(desktop) = waldo.connect(config)
  assert waldo.set_clipboard(desktop, text) == Ok(Nil)
  waldo.close(desktop)
  assert process.receive(read, 5000) == Ok(Nil)
}
