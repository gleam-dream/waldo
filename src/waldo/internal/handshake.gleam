//// Connecting and logging in: TCP, version, security, ServerInit.
////
//// Runs in the connection's process for its first login and in a process of
//// its own for each later one, which then hands the socket over. One deadline
//// covers the whole exchange.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import waldo/config.{
  type Config, type Credentials, type Encryption, Account, Disabled,
  NoCredentials, Opportunistic, Password, Required, Unverified,
}
import waldo/error.{
  type Error, AuthenticationFailed, ConnectionFailed, NoAcceptableSecurity,
  ProtocolViolation, Timeout, UnsupportedServer,
}
import waldo/internal/native.{type Socket}
import waldo/internal/protocol/wire

pub type Version {
  Rfb33
  Rfb37
  Rfb38
}

pub type Session {
  Session(socket: Socket, width: Int, height: Int, name: String)
}

// RFB security types.

const security_none = 1

const security_vnc = 2

const security_vencrypt = 19

const security_apple = 30

// VeNCrypt subtypes.

const vencrypt_plain = 256

const vencrypt_tls_none = 257

const vencrypt_tls_vnc = 258

const vencrypt_tls_plain = 259

const vencrypt_x509_none = 260

const vencrypt_x509_vnc = 261

const vencrypt_x509_plain = 262

/// What carries the login of a VeNCrypt subtype.
type Tunnel {
  Clear
  AnonymousTls
  CertificateTls
}

type Login {
  NoLogin
  VncLogin
  PlainLogin
  AppleLogin
}

const logins = [
  #(security_none, NoLogin),
  #(security_vnc, VncLogin),
  #(security_apple, AppleLogin),
]

/// Outside TLS, VeNCrypt also takes the plain security types as subtypes.
const vencrypt_logins = [
  #(security_none, #(Clear, NoLogin)),
  #(security_vnc, #(Clear, VncLogin)),
  #(vencrypt_plain, #(Clear, PlainLogin)),
  #(vencrypt_tls_none, #(AnonymousTls, NoLogin)),
  #(vencrypt_tls_vnc, #(AnonymousTls, VncLogin)),
  #(vencrypt_tls_plain, #(AnonymousTls, PlainLogin)),
  #(vencrypt_x509_none, #(CertificateTls, NoLogin)),
  #(vencrypt_x509_vnc, #(CertificateTls, VncLogin)),
  #(vencrypt_x509_plain, #(CertificateTls, PlainLogin)),
]

type Link {
  Link(socket: Socket, deadline: Int)
}

pub fn run(config: Config) -> Result(Session, Error) {
  let deadline = native.monotonic_ms() + config.connect_timeout
  use socket <- result.try(
    native.connect(config.host, config.port, config.connect_timeout)
    |> result.map_error(socket_error),
  )
  case login(Link(socket, deadline), config) {
    Ok(session) -> {
      native.unlimit_sends(session.socket)
      Ok(session)
    }
    Error(error) -> {
      native.close(socket)
      Error(error)
    }
  }
}

fn login(link: Link, config: Config) -> Result(Session, Error) {
  use version <- result.try(negotiate_version(link))
  use link <- result.try(security(link, version, config))
  use _ <- result.try(send(link, <<wire.flag(config.shared)>>))
  use header <- result.try(receive(link, 24))
  case header {
    <<width:16, height:16, _format:bytes-size(16), name_length:32>> -> {
      use name <- result.try(receive(link, name_length))
      use _ <- result.try(send(link, wire.set_pixel_format()))
      use _ <- result.try(send(
        link,
        wire.set_encodings(wire.preferred_encodings()),
      ))
      Ok(Session(socket: link.socket, width:, height:, name: wire.text(name)))
    }
    _ -> Error(ProtocolViolation("malformed ServerInit"))
  }
}

// --- Version ---------------------------------------------------------------

fn negotiate_version(link: Link) -> Result(Version, Error) {
  use banner <- result.try(receive(link, 12))
  case banner {
    <<"RFB ", major:bytes-size(3), ".", minor:bytes-size(3), "\n">> ->
      case number(major), number(minor) {
        Ok(3), Ok(minor) -> {
          let version = case minor {
            _ if minor >= 8 -> Rfb38
            7 -> Rfb37
            _ -> Rfb33
          }
          let reply = case version {
            Rfb38 -> "RFB 003.008\n"
            Rfb37 -> "RFB 003.007\n"
            Rfb33 -> "RFB 003.003\n"
          }
          use _ <- result.try(send(link, bit_array.from_string(reply)))
          Ok(version)
        }
        _, _ ->
          Error(UnsupportedServer(
            "protocol version " <> printable(banner) <> " is not RFB 3.x",
          ))
      }
    _ -> Error(UnsupportedServer("not an RFB server: " <> printable(banner)))
  }
}

fn number(digits: BitArray) -> Result(Int, Nil) {
  bit_array.to_string(digits) |> result.try(int.parse)
}

fn printable(bytes: BitArray) -> String {
  case bit_array.to_string(bytes) {
    Ok(text) -> string.inspect(text)
    Error(Nil) -> bit_array.inspect(bytes)
  }
}

// --- Security --------------------------------------------------------------

fn security(
  link: Link,
  version: Version,
  config: Config,
) -> Result(Link, Error) {
  case version {
    Rfb33 -> {
      use bytes <- result.try(receive(link, 4))
      case bytes {
        <<0:32>> -> refused(link)
        <<chosen:32>> ->
          case choose_types([chosen], config.credentials, config.encryption) {
            [] -> Error(NoAcceptableSecurity([chosen]))
            _ -> authenticate(link, version, chosen, config)
          }
        _ -> Error(ProtocolViolation("malformed security type"))
      }
    }
    Rfb37 | Rfb38 -> {
      use count <- result.try(receive(link, 1))
      case count {
        <<0>> -> refused(link)
        <<count>> -> {
          use offered <- result.try(receive(link, count))
          let offered = bytes_to_list(offered)
          case choose_types(offered, config.credentials, config.encryption) {
            [chosen, ..] -> {
              use _ <- result.try(send(link, <<chosen>>))
              authenticate(link, version, chosen, config)
            }
            [] -> Error(NoAcceptableSecurity(offered))
          }
        }
        _ -> Error(ProtocolViolation("malformed security types"))
      }
    }
  }
}

/// The offered security types this client can use, best first.
pub fn choose_types(
  offered: List(Int),
  credentials: Credentials,
  encryption: Encryption,
) -> List(Int) {
  let preference = case encryption, credentials {
    Required(_), _ -> [security_vencrypt]
    Disabled, NoCredentials -> [security_none]
    Disabled, Password(_) -> [security_vnc, security_none]
    Disabled, Account(..) -> [
      security_apple,
      security_vencrypt,
      security_vnc,
      security_none,
    ]
    Opportunistic, NoCredentials -> [security_vencrypt, security_none]
    Opportunistic, Password(_) -> [
      security_vencrypt,
      security_vnc,
      security_none,
    ]
    Opportunistic, Account(..) -> [
      security_vencrypt,
      security_apple,
      security_vnc,
      security_none,
    ]
  }
  list.filter(preference, list.contains(offered, _))
}

/// The offered VeNCrypt subtypes this client can use, best first.
pub fn choose_subtypes(
  offered: List(Int),
  credentials: Credentials,
  encryption: Encryption,
) -> List(Int) {
  let #(x509, anonymous, clear) = case credentials {
    NoCredentials -> #([vencrypt_x509_none], [vencrypt_tls_none], [
      security_none,
    ])
    Password(_) -> #([vencrypt_x509_vnc], [vencrypt_tls_vnc], [security_vnc])
    Account(..) -> #(
      [vencrypt_x509_plain, vencrypt_x509_vnc],
      [vencrypt_tls_plain, vencrypt_tls_vnc],
      [vencrypt_plain, security_vnc],
    )
  }
  let preference = case encryption {
    Required(Unverified) -> list.flatten([x509, anonymous])
    Required(_) -> x509
    Opportunistic -> list.flatten([x509, anonymous, clear])
    Disabled -> clear
  }
  list.filter(preference, list.contains(offered, _))
}

fn authenticate(
  link: Link,
  version: Version,
  chosen: Int,
  config: Config,
) -> Result(Link, Error) {
  case chosen == security_vencrypt, list.key_find(logins, chosen) {
    True, _ -> vencrypt(link, version, config)
    // Before RFB 3.8 no result follows None.
    False, Ok(NoLogin) if version != Rfb38 -> Ok(link)
    False, Ok(login) -> log_in(link, version, login, config.credentials)
    False, Error(Nil) -> Error(NoAcceptableSecurity([chosen]))
  }
}

/// Sends the credentials the way `login` asks for and reads the result.
fn log_in(
  link: Link,
  version: Version,
  login: Login,
  credentials: Credentials,
) -> Result(Link, Error) {
  use _ <- result.try(case login {
    NoLogin -> Ok(Nil)
    VncLogin -> vnc_auth(link, password(credentials))
    PlainLogin -> plain_auth(link, credentials)
    AppleLogin -> apple_auth(link, credentials)
  })
  security_result(link, version)
}

fn password(credentials: Credentials) -> String {
  case credentials {
    NoCredentials -> ""
    Password(password) -> password
    Account(password:, ..) -> password
  }
}

fn security_result(link: Link, version: Version) -> Result(Link, Error) {
  use bytes <- result.try(receive(link, 4))
  case bytes, version {
    <<0:32>>, _ -> Ok(link)
    <<_:32>>, Rfb38 -> {
      use reason <- result.try(reason(link))
      Error(AuthenticationFailed(reason))
    }
    <<2:32>>, _ -> Error(AuthenticationFailed("too many attempts"))
    _, _ -> Error(AuthenticationFailed("credentials refused"))
  }
}

fn refused(link: Link) -> Result(a, Error) {
  use reason <- result.try(reason(link))
  Error(AuthenticationFailed(reason))
}

fn reason(link: Link) -> Result(String, Error) {
  use length <- result.try(receive(link, 4))
  case length {
    <<length:32>> -> {
      use text <- result.try(receive(link, length))
      Ok(wire.text(text))
    }
    _ -> Error(ProtocolViolation("malformed reason"))
  }
}

// --- VNC authentication ----------------------------------------------------

fn vnc_auth(link: Link, password: String) -> Result(Nil, Error) {
  use challenge <- result.try(receive(link, 16))
  send(link, vnc_response(password, challenge))
}

/// DES-encrypts the challenge with the password as key: the password's first
/// eight bytes, zero-padded, each byte's bits reversed (a quirk of the
/// original implementation).
pub fn vnc_response(password: String, challenge: BitArray) -> BitArray {
  let key =
    bit_array.from_string(password)
    |> bytes_to_list
    |> list.take(8)
    |> pad(8)
    |> list.map(fn(byte) { <<reverse_bits(byte)>> })
    |> bit_array.concat
  native.des_ecb_encrypt(key, challenge)
}

fn pad(bytes: List(Int), length: Int) -> List(Int) {
  list.append(bytes, list.repeat(0, length - list.length(bytes)))
}

fn reverse_bits(byte: Int) -> Int {
  case <<byte>> {
    <<b0:1, b1:1, b2:1, b3:1, b4:1, b5:1, b6:1, b7:1>> ->
      case <<b7:1, b6:1, b5:1, b4:1, b3:1, b2:1, b1:1, b0:1>> {
        <<reversed>> -> reversed
        _ -> byte
      }
    _ -> byte
  }
}

// --- Apple Remote Desktop authentication (macOS Screen Sharing) -------------

fn apple_auth(link: Link, credentials: Credentials) -> Result(Nil, Error) {
  use header <- result.try(receive(link, 4))
  case header, credentials {
    <<generator:16, key_length:16>>, Account(username:, password:) -> {
      use prime <- result.try(receive(link, key_length))
      use server_key <- result.try(receive(link, key_length))
      send(
        link,
        apple_response(<<generator:16>>, prime, server_key, username, password),
      )
    }
    <<_:32>>, _ ->
      Error(AuthenticationFailed("Apple authentication needs an Account"))
    _, _ -> Error(ProtocolViolation("malformed Apple authentication header"))
  }
}

/// Diffie-Hellman with the server's parameters; the MD5 of the shared secret
/// is an AES-128 key that encrypts 64 bytes of user name and 64 of password.
fn apple_response(
  generator: BitArray,
  prime: BitArray,
  server_key: BitArray,
  username: String,
  password: String,
) -> BitArray {
  let key_length = bit_array.byte_size(prime)
  let #(public, private) = native.dh_generate(prime, generator)
  let secret =
    native.dh_compute(server_key, private, prime, generator)
    |> left_pad(key_length)
  let credentials =
    bit_array.concat([
      field(username, 64),
      field(password, 64),
    ])
  let encrypted = native.aes_128_ecb_encrypt(native.md5(secret), credentials)
  bit_array.concat([encrypted, left_pad(public, key_length)])
}

/// A zero-terminated string in a `size`-byte field filled with random bytes.
fn field(text: String, size: Int) -> BitArray {
  let bytes = bit_array.from_string(text)
  let used = int.min(bit_array.byte_size(bytes), size - 1)
  let assert Ok(bytes) = bit_array.slice(bytes, 0, used)
  bit_array.concat([bytes, <<0>>, native.random_bytes(size - used - 1)])
}

fn left_pad(bytes: BitArray, size: Int) -> BitArray {
  let missing = size - bit_array.byte_size(bytes)
  case missing > 0 {
    True -> bit_array.concat([native.repeat(<<0>>, missing), bytes])
    False -> bytes
  }
}

// --- VeNCrypt --------------------------------------------------------------

fn vencrypt(
  link: Link,
  version: Version,
  config: Config,
) -> Result(Link, Error) {
  use server_version <- result.try(receive(link, 2))
  case server_version {
    <<0, minor>> if minor >= 2 -> {
      use _ <- result.try(send(link, <<0, 2>>))
      use ack <- result.try(receive(link, 1))
      case ack {
        <<0>> -> vencrypt_subtype(link, version, config)
        _ -> Error(UnsupportedServer("VeNCrypt 0.2 refused"))
      }
    }
    _ ->
      Error(UnsupportedServer(
        "VeNCrypt version " <> bit_array.inspect(server_version),
      ))
  }
}

fn vencrypt_subtype(
  link: Link,
  version: Version,
  config: Config,
) -> Result(Link, Error) {
  use count <- result.try(receive(link, 1))
  let assert <<count>> = count
  use offered <- result.try(receive(link, count * 4))
  let offered = words(offered, [])
  case choose_subtypes(offered, config.credentials, config.encryption) {
    [] -> Error(NoAcceptableSecurity(offered))
    [chosen, ..] -> {
      use _ <- result.try(send(link, <<chosen:32>>))
      use #(tunnel, login) <- result.try(
        list.key_find(vencrypt_logins, chosen)
        |> result.replace_error(NoAcceptableSecurity([chosen])),
      )
      use link <- result.try(case tunnel {
        Clear -> Ok(link)
        AnonymousTls -> upgrade(link, config.host, native.Anonymous)
        CertificateTls ->
          upgrade(link, config.host, case config.encryption {
            Required(verification) -> native.Certificate(verification)
            Opportunistic | Disabled -> native.Certificate(Unverified)
          })
      })
      log_in(link, version, login, config.credentials)
    }
  }
}

fn upgrade(link: Link, host: String, tls: native.Tls) -> Result(Link, Error) {
  use accepted <- result.try(receive(link, 1))
  case accepted {
    <<1>> -> {
      use remaining <- result.try(remaining(link))
      native.upgrade_tls(link.socket, host, tls, remaining)
      |> result.map(fn(socket) { Link(..link, socket:) })
      |> result.map_error(fn(error) {
        case error {
          native.TimedOut -> Timeout
          native.Closed -> ConnectionFailed("TLS: closed")
          native.Failed(reason) -> ConnectionFailed("TLS: " <> reason)
        }
      })
    }
    _ -> Error(AuthenticationFailed("server declined the TLS subtype"))
  }
}

fn plain_auth(link: Link, credentials: Credentials) -> Result(Nil, Error) {
  let username = case credentials {
    Account(username:, ..) -> bit_array.from_string(username)
    NoCredentials | Password(_) -> <<>>
  }
  let password = bit_array.from_string(password(credentials))
  send(link, <<
    bit_array.byte_size(username):32,
    bit_array.byte_size(password):32,
    username:bits,
    password:bits,
  >>)
}

fn words(bytes: BitArray, acc: List(Int)) -> List(Int) {
  case bytes {
    <<word:32, rest:bits>> -> words(rest, [word, ..acc])
    _ -> list.reverse(acc)
  }
}

// --- Socket helpers --------------------------------------------------------

fn send(link: Link, data: BitArray) -> Result(Nil, Error) {
  use left <- result.try(remaining(link))
  native.limit_sends(link.socket, left)
  native.send(link.socket, data)
  |> result.map_error(fn(reason) {
    case remaining(link) {
      Ok(_) -> ConnectionFailed(reason)
      Error(timeout) -> timeout
    }
  })
}

fn receive(link: Link, length: Int) -> Result(BitArray, Error) {
  use remaining <- result.try(remaining(link))
  native.recv(link.socket, length, remaining)
  |> result.map_error(socket_error)
}

/// Milliseconds left for the login, or `Timeout` when none are.
fn remaining(link: Link) -> Result(Int, Error) {
  case link.deadline - native.monotonic_ms() {
    remaining if remaining > 0 -> Ok(remaining)
    _ -> Error(Timeout)
  }
}

fn socket_error(error: native.SocketError) -> Error {
  case error {
    native.TimedOut -> Timeout
    native.Closed -> ConnectionFailed("the server closed the connection")
    native.Failed(reason) -> ConnectionFailed(reason)
  }
}

fn bytes_to_list(bytes: BitArray) -> List(Int) {
  case bytes {
    <<byte, rest:bits>> -> [byte, ..bytes_to_list(rest)]
    _ -> []
  }
}
