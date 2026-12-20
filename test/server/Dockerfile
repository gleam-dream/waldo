# Real VNC servers for waldo's live tests: TigerVNC (Xvnc) and x11vnc on
# Xvfb, each with an xterm to type into and xdotool to observe input.
FROM debian:bookworm-slim
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      tigervnc-standalone-server tigervnc-tools x11vnc xvfb xterm xdotool xclip openssl \
 && rm -rf /var/lib/apt/lists/*
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
EXPOSE 5900
ENTRYPOINT ["/entrypoint.sh"]
