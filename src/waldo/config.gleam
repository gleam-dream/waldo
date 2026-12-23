//// How to reach and log in to a VNC server.

/// Who to log in as. The server's offer decides which security type is
/// used; these credentials decide which of its offers can work.
pub type Credentials {
  /// For servers that ask for nothing.
  NoCredentials
  /// The VNC password, for servers that authenticate with a password only.
  /// Classic VNC authentication uses at most the first 8 bytes.
  Password(String)
  /// A user account, for macOS Screen Sharing (Apple Remote Desktop
  /// authentication) and VeNCrypt Plain. Servers that only take a password
  /// receive `password`.
  Account(username: String, password: String)
}

/// How to check a server's X.509 certificate.
pub type TlsVerification {
  /// Trust the operating system's certificate authorities and check that the
  /// certificate names `host`.
  SystemCertificates
  /// Trust the certificate authorities in this PEM file and check that the
  /// certificate names `host`.
  CaCertificateFile(path: String)
  /// Encrypt without checking who the server is.
  Unverified
}

/// Whether the session must be encrypted.
pub type Encryption {
  /// Use TLS (VeNCrypt) when the server offers it, without checking the
  /// server's identity; otherwise connect in the clear.
  Opportunistic
  /// Use TLS or fail. Anonymous TLS, which proves nothing about the server,
  /// is accepted only with `Unverified`.
  Required(TlsVerification)
  /// Never use TLS.
  Disabled
}

pub type Config {
  Config(
    host: String,
    port: Int,
    credentials: Credentials,
    encryption: Encryption,
    /// Ask the server to keep other viewers connected. With `False` the
    /// server may disconnect them.
    shared: Bool,
    /// Milliseconds for connecting, TLS and logging in together. Running out
    /// of them is a `Timeout`. Later, a server that takes no bytes at all for
    /// as long, while some wait to be sent, is disconnected.
    connect_timeout: Int,
    /// Milliseconds each operation waits for its reply.
    timeout: Int,
  )
}

/// A configuration for `host` on port 5900 (display `:0`) with no
/// credentials, opportunistic encryption, a shared session, a 10 second
/// connect timeout and a 10 second operation timeout. Change fields with
/// record update syntax.
pub fn new(host: String) -> Config {
  Config(
    host:,
    port: 5900,
    credentials: NoCredentials,
    encryption: Opportunistic,
    shared: True,
    connect_timeout: 10_000,
    timeout: 10_000,
  )
}
