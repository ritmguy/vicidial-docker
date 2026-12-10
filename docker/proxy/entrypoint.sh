#!/bin/bash
# Render opensips.cfg from the environment, rebuild the dispatcher / carrier
# tables, check the result, then run OpenSIPS in the foreground.
#
# Every value below ends up inside the OpenSIPS script or an SQL statement, so
# each one is validated against the narrowest shape that can be correct rather
# than escaped. bash [[ =~ ]] anchors to the whole string (grep would accept a
# value with a newline as long as one line matched).
set -eu

die() { echo "[proxy] FATAL: $*" >&2; exit 1; }

IP_RE='^((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])$'
check_ip()   { [[ "$2" =~ $IP_RE ]] || die "$1='$2' is not a plain IPv4 address."; }
check_port() { [[ "$2" =~ ^[0-9]{1,5}$ ]] && [ "$2" -ge 1 ] && [ "$2" -le 65535 ] || die "$1='$2' is not a port number."; }

PUBLIC_IP="${PROXY_PUBLIC_IP:-}"
LISTEN_IP="${PROXY_LISTEN_IP:-}"
LISTEN_IP="${LISTEN_IP:-$PUBLIC_IP}"
INTERNAL_IP="${PROXY_INTERNAL_IP:-172.30.0.1}"
SIP_PORT="${PROXY_SIP_PORT:-5060}"
RTPENGINE="${PROXY_RTPENGINE:-127.0.0.1:2223}"
CARRIER_TAG="${PROXY_CARRIER_TAG:-carrier}"
DIALERS="${PROXY_DIALERS:-}"
CARRIER_ADDRS="${PROXY_CARRIER_ADDRS:-}"
DB_HOST="${PROXY_DB_HOST:-127.0.0.1}"
DB_NAME="${PROXY_DB_NAME:-asterisk}"
DB_PASS="${PROXY_DB_PASSWORD:-}"

check_ip PROXY_PUBLIC_IP "$PUBLIC_IP"
check_ip PROXY_LISTEN_IP "$LISTEN_IP"
check_ip PROXY_INTERNAL_IP "$INTERNAL_IP"
check_ip PROXY_DB_HOST "$DB_HOST"
check_port PROXY_SIP_PORT "$SIP_PORT"
check_ip "PROXY_RTPENGINE (address)" "${RTPENGINE%:*}"
check_port "PROXY_RTPENGINE (port)" "${RTPENGINE##*:}"
[[ "$CARRIER_TAG" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || die "PROXY_CARRIER_TAG='$CARRIER_TAG' must be 1-32 chars of [A-Za-z0-9_-]."
[[ "$DB_NAME" =~ ^[A-Za-z0-9_]{1,64}$ ]] || die "PROXY_DB_NAME='$DB_NAME' is not a plain database name."
# The password sits inside a mysql:// URL, where @ : / and friends are syntax.
[[ "$DB_PASS" =~ ^[A-Za-z0-9._-]{16,128}$ ]] || \
  die "PROXY_DB_PASSWORD (docker/proxy/proxy.env) must be 16-128 chars of [A-Za-z0-9._-]; generate one with: openssl rand -hex 24"

[ -n "$DIALERS" ] || die "PROXY_DIALERS is empty -- list the dialers' vici-net addresses."
for d in $DIALERS; do check_ip "PROXY_DIALERS entry" "$d"; done

[ -n "$CARRIER_ADDRS" ] || die "PROXY_CARRIER_ADDRS is empty -- list the carrier's signalling addresses (CIDRs)."
for c in $CARRIER_ADDRS; do
  ip="${c%/*}"; mask=32
  [ "$c" != "$ip" ] && mask="${c#*/}"
  check_ip "PROXY_CARRIER_ADDRS entry" "$ip"
  [[ "$mask" =~ ^[0-9]{1,2}$ ]] && [ "$mask" -le 32 ] || die "PROXY_CARRIER_ADDRS entry '$c' has a bad prefix length."
done

# db, opensips and rtpengine bind the vici-net gateway, which exists only while
# that Docker network does. Say so plainly instead of letting OpenSIPS die with a
# bare bind() error.
if ! grep -q -- "-- ${INTERNAL_IP}\$" /proc/net/fib_trie 2>/dev/null; then
  die "${INTERNAL_IP} is not an address on this host. Create the dialer network first:
        docker network create --subnet 172.30.0.0/24 -o com.docker.network.bridge.name=vici0 vici-net"
fi

# --- dispatcher and carrier tables ---------------------------------------
DB=/var/lib/opensips/proxy.sqlite
SCHEMA=/usr/share/opensips/sqlite
mkdir -p /var/lib/opensips /run/opensips
rm -f "$DB"
cat "$SCHEMA/standard-create.sql" "$SCHEMA/dispatcher-create.sql" "$SCHEMA/permissions-create.sql" | sqlite3 "$DB"
for d in $DIALERS; do
  sqlite3 "$DB" "INSERT INTO dispatcher (setid, destination, socket, state, probe_mode, weight, priority, description)
                 VALUES (1, 'sip:${d}:5060', 'udp:${INTERNAL_IP}:5060', 0, 1, '1', 0, 'dialer ${d}');"
done
for c in $CARRIER_ADDRS; do
  ip="${c%/*}"; mask=32
  [ "$c" != "$ip" ] && mask="${c#*/}"
  sqlite3 "$DB" "INSERT INTO address (grp, ip, mask, port, proto) VALUES (1, '${ip}', ${mask}, 0, 'any');"
done
chown -R opensips:opensips /var/lib/opensips /run/opensips

# --- render ----------------------------------------------------------------
ADVERTISE=""
[ "$LISTEN_IP" != "$PUBLIC_IP" ] && ADVERTISE="as ${PUBLIC_IP}:${SIP_PORT}"

CFG=/etc/opensips/opensips.cfg
sed -e "s|@LISTEN_IP@|${LISTEN_IP}|g" \
    -e "s|@PUBLIC_IP@|${PUBLIC_IP}|g" \
    -e "s|@ADVERTISE@|${ADVERTISE}|g" \
    -e "s|@SIP_PORT@|${SIP_PORT}|g" \
    -e "s|@INTERNAL_IP@|${INTERNAL_IP}|g" \
    -e "s|@RTPENGINE@|${RTPENGINE}|g" \
    -e "s|@CARRIER_TAG@|${CARRIER_TAG}|g" \
    -e "s|@DB_PASS@|${DB_PASS}|g" \
    -e "s|@DB_HOST@|${DB_HOST}|g" \
    -e "s|@DB_NAME@|${DB_NAME}|g" \
    /etc/opensips/opensips.cfg.tmpl > "$CFG"
# The rendered file holds the database password.
chown root:opensips "$CFG"
chmod 0640 "$CFG"

if grep -q '@[A-Z_]*@' "$CFG"; then
  die "unrendered placeholder left in $CFG: $(grep -o '@[A-Z_]*@' "$CFG" | sort -u | tr '\n' ' ')"
fi

echo "[proxy] public ${PUBLIC_IP}:${SIP_PORT} (listening on ${LISTEN_IP}), dialer network ${INTERNAL_IP}"
echo "[proxy] dialers: ${DIALERS}"
echo "[proxy] carrier addresses: ${CARRIER_ADDRS} (tag ${CARRIER_TAG})"

opensips -C -f "$CFG" >/dev/null 2>&1 || { opensips -C -f "$CFG"; die "configuration check failed"; }
exec opensips -F -f "$CFG" -u opensips -g opensips
