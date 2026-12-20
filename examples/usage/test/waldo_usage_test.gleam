import gleeunit
import usage/login
import waldo/config.{Account, Password, Required}

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn login_configurations_test() {
  assert login.vnc_password("h", "p").credentials == Password("p")
  assert login.screen_sharing("h", "u", "p").credentials == Account("u", "p")
  let assert Required(_) = login.verified("h", "p", "ca.pem").encryption
}
