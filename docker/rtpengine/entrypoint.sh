#!/bin/bash
# Run rtpengine with two logical interfaces:
#
#   internal  the vici-net gateway -- the side the dialers send and receive RTP on
#   external  the public side      -- carriers and phones
#
# The proxy's rtpengine_offer() names the direction (internal->external or the
# reverse), and rtpengine rewrites each SDP with the matching side's address.
# Behind 1:1 NAT the public address isn't on any interface: rtpengine binds the
# private one and advertises the public one (the LOCAL!PUBLIC form).
set -eu

die() { echo "[rtpengine] FATAL: $*" >&2; exit 1; }
IP_RE='^((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])$'
check_ip()   { [[ "$2" =~ $IP_RE ]] || die "$1='$2' is not a plain IPv4 address."; }
check_port() { [[ "$2" =~ ^[0-9]{1,5}$ ]] && [ "$2" -ge 1 ] && [ "$2" -le 65535 ] || die "$1='$2' is not a port number."; }

PUBLIC_IP="${RTP_PUBLIC_IP:-}"
LISTEN_IP="${RTP_LISTEN_IP:-}"
LISTEN_IP="${LISTEN_IP:-$PUBLIC_IP}"
INTERNAL_IP="${RTP_INTERNAL_IP:-172.30.0.1}"
PORT_MIN="${RTP_PORT_MIN:-20000}"
PORT_MAX="${RTP_PORT_MAX:-30000}"
CONTROL="${RTP_CONTROL:-127.0.0.1:2223}"
LOG_LEVEL="${RTP_LOG_LEVEL:-5}"

check_ip RTP_PUBLIC_IP "$PUBLIC_IP"
check_ip RTP_LISTEN_IP "$LISTEN_IP"
check_ip RTP_INTERNAL_IP "$INTERNAL_IP"
check_port RTP_PORT_MIN "$PORT_MIN"
check_port RTP_PORT_MAX "$PORT_MAX"
[ "$PORT_MIN" -lt "$PORT_MAX" ] || die "RTP_PORT_MIN ($PORT_MIN) must be below RTP_PORT_MAX ($PORT_MAX)."
check_ip "RTP_CONTROL (address)" "${CONTROL%:*}"
check_port "RTP_CONTROL (port)" "${CONTROL##*:}"
[[ "$LOG_LEVEL" =~ ^[0-7]$ ]] || die "RTP_LOG_LEVEL='$LOG_LEVEL' must be 0-7."

if ! grep -q -- "-- ${INTERNAL_IP}\$" /proc/net/fib_trie 2>/dev/null; then
  die "${INTERNAL_IP} is not an address on this host. Create the dialer network first:
        docker network create --subnet 172.30.0.0/24 -o com.docker.network.bridge.name=vici0 vici-net"
fi

EXTERNAL="external/${LISTEN_IP}"
[ "$LISTEN_IP" != "$PUBLIC_IP" ] && EXTERNAL="external/${LISTEN_IP}!${PUBLIC_IP}"

echo "[rtpengine] internal ${INTERNAL_IP}, ${EXTERNAL}, ports ${PORT_MIN}-${PORT_MAX}, control ${CONTROL}"

# --config-file=none: the package's /etc/rtpengine/rtpengine.conf would otherwise
# be read too (kernel table 0, interface=any, extra HTTP/CLI listeners).
# --table=-1: userspace forwarding, no kernel module.
exec rtpengine \
  --config-file=none \
  --foreground \
  --log-stderr \
  --log-level="${LOG_LEVEL}" \
  --table=-1 \
  --interface="internal/${INTERNAL_IP}" \
  --interface="${EXTERNAL}" \
  --listen-ng="${CONTROL}" \
  --port-min="${PORT_MIN}" \
  --port-max="${PORT_MAX}" \
  --timeout=60 \
  --silent-timeout=3600 \
  --tos=184
