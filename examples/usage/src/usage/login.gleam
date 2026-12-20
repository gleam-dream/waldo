//// Configurations for the servers people run.

// snips-start: login
import waldo/config.{
  type Config, Account, CaCertificateFile, Config, Password, Required,
}

/// TigerVNC, x11vnc or QEMU with a VNC password, TLS when offered.
pub fn vnc_password(host: String, password: String) -> Config {
  Config(..config.new(host), credentials: Password(password))
}

/// macOS Screen Sharing logs in with a user account.
pub fn screen_sharing(host: String, user: String, password: String) -> Config {
  Config(..config.new(host), credentials: Account(username: user, password:))
}

/// A VeNCrypt server whose certificate a private authority signed; anything
/// else is refused.
pub fn verified(host: String, password: String, ca_file: String) -> Config {
  Config(
    ..config.new(host),
    credentials: Password(password),
    encryption: Required(CaCertificateFile(ca_file)),
  )
}
// snips-end: login
