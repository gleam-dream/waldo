#!/bin/sh
# Usage: entrypoint.sh <server>; every server listens on 5900, display :1.
set -eu
export DISPLAY=:1
# A restarted container keeps the previous X server's lock.
rm -f /tmp/.X1-lock /tmp/.X11-unix/X1
printf 'secret\n' | vncpasswd -f > /tmp/passwd
chmod 600 /tmp/passwd
xvnc() {
  Xvnc :1 -geometry 800x600 -depth 24 -rfbport 5900 -localhost no \
    -AlwaysShared "$@" &
}
case "${1:-none}" in
  none) xvnc -SecurityTypes None ;;
  vnc) xvnc -SecurityTypes VncAuth -rfbauth /tmp/passwd ;;
  tlsvnc) xvnc -SecurityTypes TLSVnc -rfbauth /tmp/passwd ;;
  x509vnc)
    # A certificate authority and a server certificate it signs.
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=waldo-test-ca \
      -keyout /tmp/ca-key.pem -out /tmp/ca.pem 2>/dev/null
    openssl req -newkey rsa:2048 -nodes -subj /CN=localhost \
      -keyout /tmp/key.pem -out /tmp/server.csr 2>/dev/null
    printf 'subjectAltName=DNS:localhost\n' > /tmp/san.ext
    openssl x509 -req -in /tmp/server.csr -CA /tmp/ca.pem -CAkey /tmp/ca-key.pem \
      -CAcreateserial -days 1 -extfile /tmp/san.ext -out /tmp/cert.pem 2>/dev/null
    xvnc -SecurityTypes X509Vnc -rfbauth /tmp/passwd \
      -X509Cert /tmp/cert.pem -X509Key /tmp/key.pem ;;
  x11vnc)
    Xvfb :1 -screen 0 800x600x24 &
    sleep 1
    x11vnc -display :1 -rfbport 5900 -forever -shared -nopw -quiet &
    ;;
  *)
    echo "unknown server: $1" >&2
    exit 1
    ;;
esac
sleep 1
xterm -geometry 80x24+0+0 &
exec sleep infinity
