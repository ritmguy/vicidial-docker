#!/bin/bash
# Runtime server registration/alignment + conferencing/timing setup.
# VICIdial registers a server against a LIVE DB, but install.pl runs at image
# build time (no DB). The DB is seeded with a placeholder server (10.10.10.15);
# here we align it to this host's IP in both the DB and astguiclient.conf, set
# the conferencing engine, pick the timing source, then hand off to supervisord.
# Passing VICI_HOST at runtime means an IP change is a restart, not a rebuild.
set -e
# Prefer the runtime env; fall back to whatever was baked into astguiclient.conf.
VICI_HOST="${VICI_HOST:-$(sed -n 's/^VARserver_ip *=> *//p' /etc/astguiclient.conf | tr -d ' \r\t')}"

# DB creds straight from astguiclient.conf (authoritative for VICIdial).
DBNAME=$(sed -n 's/^VARDB_database *=> *//p' /etc/astguiclient.conf | tr -d ' \r\t')
DBUSER=$(sed -n 's/^VARDB_user *=> *//p' /etc/astguiclient.conf | tr -d ' \r\t')
DBPASS=$(sed -n 's/^VARDB_pass *=> *//p' /etc/astguiclient.conf | tr -d ' \r\t')

# The database host comes from the runtime environment, not the image. VARDB_server
# is baked at build time, so honouring it first made VICI_DB a no-op. VICIdial's own
# Perl scripts read astguiclient.conf, so rewrite the file too -- otherwise the
# entrypoint would talk to one database while the cron jobs talked to another.
CONF_DBHOST=$(sed -n 's/^VARDB_server *=> *//p' /etc/astguiclient.conf | tr -d ' \r\t')
DBHOST="${VICI_DB:-$CONF_DBHOST}"
DBHOST="${DBHOST:-127.0.0.1}"

# Reject anything that isn't a plain hostname/IP before it reaches sed or mysql.
# Unescaped shell metacharacters (&, \, |) in DBHOST would corrupt the sed
# replacement below or abort it outright, and VICIdial's own config parser
# strips #, ; and whitespace from conf values anyway, so such a value could
# never work even if it were written out successfully.
case "$DBHOST" in
  *[!A-Za-z0-9._-]*)
    echo "[entrypoint] FATAL: invalid database host '${DBHOST}' -- only letters, digits, dot, dash and underscore are allowed."
    exit 1 ;;
esac

if [ "$CONF_DBHOST" != "$DBHOST" ]; then
  echo "[entrypoint] pointing astguiclient.conf at database ${DBHOST} (was ${CONF_DBHOST})"
  sed -i "s|^VARDB_server *=>.*|VARDB_server => ${DBHOST}|" /etc/astguiclient.conf
fi

# This node's own address. VICI_HOST goes into SQL literals and a sed replacement
# below, and servers.server_ip is VARCHAR(15), so accept a plain IPv4 address
# only. bash [[ =~ ]] rather than grep: it anchors to the whole string, so a value
# with an embedded newline can't slip through on a matching line.
if [ -n "$VICI_HOST" ] && ! [[ "$VICI_HOST" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
  echo "[entrypoint] FATAL: invalid server IP '${VICI_HOST}' -- VICI_HOST (LOCAL_IP) must be a plain IPv4 address."
  exit 1
fi

# VICIdial's own scripts (keepalive, AST_update, the auto-dialer) find their row
# in `servers` through VARserver_ip, so it must equal VICI_HOST. It is baked in at
# build time, and ADMIN_update_server_ip.pl -- the only thing that rewrote it --
# runs below only when the DB row needs realigning. A node whose row already
# carried its address (one registered by register-node, or any dialer started
# from an image built for a different address) kept the baked IP and acted as
# whichever server that IP belonged to.
CONF_SERVER_IP=$(sed -n 's/^VARserver_ip *=> *//p' /etc/astguiclient.conf | tr -d ' \r\t')
if [ -n "$VICI_HOST" ] && [ "$CONF_SERVER_IP" != "$VICI_HOST" ]; then
  echo "[entrypoint] pointing astguiclient.conf at server IP ${VICI_HOST} (was ${CONF_SERVER_IP})"
  sed -i "s|^VARserver_ip *=>.*|VARserver_ip => ${VICI_HOST}|" /etc/astguiclient.conf
fi

# Debian trixie ships the MariaDB 11.x client, which requires TLS by default,
# while the bundled 10.11 server offers none -- the CLI then dies with
# "SSL is required, but the server does not support it". These calls are local
# (loopback/host net), and VICIdial's own PHP/Perl already connect in plaintext,
# so force plaintext here too. Without this the conf_engine UPDATE below is a
# silent no-op on Debian.
MYSQL_OPTS="--skip-ssl"
mysql_q() { mysql $MYSQL_OPTS -h "$DBHOST" -u"$DBUSER" -p"$DBPASS" "$DBNAME" -N -B -e "$1" 2>/dev/null; }

echo "[entrypoint] server IP=${VICI_HOST:-unknown}; waiting for DB ${DBHOST}:3306 ..."
for i in $(seq 1 60); do
  mysqladmin $MYSQL_OPTS ping -h "$DBHOST" --silent 2>/dev/null && break
  sleep 2
done

if ! mysqladmin $MYSQL_OPTS ping -h "$DBHOST" --silent 2>/dev/null; then
  echo "[entrypoint] FATAL: database ${DBHOST}:3306 unreachable after 120s. Exiting so Docker restarts and retries."
  echo "[entrypoint] On a dialer-only host there are three usual causes, in the order"
  echo "[entrypoint] worth checking. On the DATABASE host:"
  echo "[entrypoint]   1. bind-address does not include its LAN address."
  echo "[entrypoint]      Set VICI_DB_BIND=127.0.0.1,<db-lan-ip> in .env and restart db."
  echo "[entrypoint]   2. no grant for this dialer's address."
  echo "[entrypoint]      Run: docker-compose exec db grant-dialer <this-dialer-ip>"
  echo "[entrypoint]   3. a firewall is blocking 3306 from this dialer."
  echo "[entrypoint] Isolate which one with, from THIS host:"
  echo "[entrypoint]   docker run --rm --network host mariadb:10.11.13-jammy \\"
  echo "[entrypoint]     mariadb --skip-ssl -h ${DBHOST} -u<user> -p<pass> -e 'SELECT 1;'"
  echo "[entrypoint] Read the failure precisely:"
  echo "[entrypoint]   timeout / no route  -> cause 1 or 3 (bind address, or firewall)"
  echo "[entrypoint]   ERROR 1130          -> cause 2, no account for this host at all"
  echo "[entrypoint]   ERROR 1045          -> cause 2, account exists but password differs"
  exit 1
fi

# ---- one-shot subcommands -------------------------------------------------
# `docker-compose run --rm dialer register-node ...` arrives here with the
# database host resolved, validated and confirmed reachable -- exactly the state
# a one-shot command needs, and the reason dispatch sits after the wait loop
# rather than at the top of the file.
#
# Everything BELOW this point is the long-running server path: IP alignment,
# conf_engine, timing setup and supervisord. None of it may run for a one-shot
# command, so these branches exec and never return.
#
# With no arguments $1 is empty and the file continues exactly as before -- the
# normal `docker-compose up -d dialer` path is unchanged.
case "${1:-}" in
  register-node)
    shift
    exec /usr/local/bin/register-node --db-host="$DBHOST" "$@" ;;
  '')
    : ;;   # normal server start-up; fall through
  *)
    echo "[entrypoint] unknown command '${1}'."
    echo "[entrypoint] Supported: register-node"
    exit 1 ;;
esac

# Work out WHICH server row belongs to this node before touching anything.
#
# A node's stable identity is VICIdial's server_id (a UNIQUE key on `servers`).
# server_ip cannot serve as the identity here, because a changed IP is exactly
# what we may need to correct. Set VICI_SERVER_ID whenever more than one server
# shares this database; with a single server it can be left unset.
#
# This must never guess. Picking "the first row" would, with two dialers, make
# each one rewrite the other's registration on every restart -- they would steal
# each other's identity in a loop, corrupting both the DB and astguiclient.conf.
TARGET_ID="${VICI_SERVER_ID:-}"
SRV_COUNT=$(mysql_q "SELECT COUNT(*) FROM servers;")
SRV_COUNT="${SRV_COUNT:-0}"
CUR_IP=""
ALIGN=0

if [ -z "$DBUSER" ] || [ -z "$VICI_HOST" ]; then
  echo "[entrypoint] no DB credentials or server IP; skipping server registration"
elif [ -n "$TARGET_ID" ]; then
  CUR_IP=$(mysql_q "SELECT server_ip FROM servers WHERE server_id='$TARGET_ID';")
  if [ -n "$CUR_IP" ]; then
    ALIGN=1
  else
    echo "[entrypoint] WARNING: no server row has server_id='${TARGET_ID}'."
    echo "[entrypoint] Refusing to touch any other server's registration. Add this"
    echo "[entrypoint] server in the VICIdial admin UI, or correct VICI_SERVER_ID."
  fi
elif [ "$SRV_COUNT" -eq 1 ]; then
  CUR_IP=$(mysql_q "SELECT server_ip FROM servers;")
  ALIGN=1
elif [ "$SRV_COUNT" -eq 0 ]; then
  echo "[entrypoint] no server rows yet; nothing to align"
else
  echo "[entrypoint] ============================ WARNING ============================"
  echo "[entrypoint] ${SRV_COUNT} servers share this database, but VICI_SERVER_ID is not"
  echo "[entrypoint] set, so this node cannot tell which row is its own."
  echo "[entrypoint] SKIPPING server-IP alignment rather than risk overwriting"
  echo "[entrypoint] another dialer's registration."
  echo "[entrypoint] Fix: set VICI_SERVER_ID to this node's server_id, e.g."
  echo "[entrypoint]   environment: [ VICI_SERVER_ID=dialer1 ]"
  echo "[entrypoint] ================================================================="
fi

if [ "$ALIGN" -eq 1 ] && [ "$CUR_IP" != "$VICI_HOST" ]; then
  echo "[entrypoint] aligning registered server ${CUR_IP} -> ${VICI_HOST}"
  ( cd /usr/share/astguiclient/trunk/bin && \
    perl ADMIN_update_server_ip.pl --auto --old-server_ip="$CUR_IP" --server_ip="$VICI_HOST" ) 2>&1 | tail -4 \
    || echo "[entrypoint] ADMIN_update_server_ip.pl returned nonzero (continuing)"
elif [ "$ALIGN" -eq 1 ]; then
  echo "[entrypoint] server already registered as ${VICI_HOST}"
fi

# Conferencing engine: this image builds ConfBridge only (app_meetme is NOT
# compiled), so the server's conf_engine MUST be CONFBRIDGE or VICIdial would
# try to use the missing MeetMe app. ADMIN_keepalive_ALL.pl (cron) then reads
# conf_engine and generates confbridge-vicidial.conf from vicidial_confbridges.
# Scoped to this node only -- by server_id when known, else by this host's IP.
if [ -n "$DBUSER" ] && [ -n "$VICI_HOST" ]; then
  if [ -n "$TARGET_ID" ]; then
    CE_WHERE="server_id='$TARGET_ID'"
  else
    CE_WHERE="server_ip='$VICI_HOST'"
  fi
  echo "[entrypoint] setting conf_engine=CONFBRIDGE where ${CE_WHERE}"
  mysql_q "UPDATE servers SET conf_engine='CONFBRIDGE' WHERE ${CE_WHERE};" \
    || echo "[entrypoint] conf_engine UPDATE returned nonzero (continuing)"

  # VICIdial picks AMI command syntax and feature paths per server from
  # servers.asterisk_version. The seed row says 1.4.21.2 (and register-node
  # copies it), so every script treated this Asterisk 20 as 1.4 -- and
  # AST_conf_update_screen.pl, which ConfBridge requires, refused to run at all
  # ("Asterisk version too low"). Record the version actually installed.
  AST_VERSION=$(asterisk -V 2>/dev/null | awk '{print $2}')
  if [[ "$AST_VERSION" =~ ^[0-9]+(\.[0-9]+){1,3}$ ]]; then
    CUR_AST_VERSION=$(mysql_q "SELECT asterisk_version FROM servers WHERE ${CE_WHERE};" || true)
    if [ "$CUR_AST_VERSION" != "$AST_VERSION" ]; then
      echo "[entrypoint] servers.asterisk_version ${CUR_AST_VERSION:-unset} -> ${AST_VERSION}"
      mysql_q "UPDATE servers SET asterisk_version='${AST_VERSION}' WHERE ${CE_WHERE};" \
        || echo "[entrypoint] asterisk_version UPDATE returned nonzero (continuing)"
    fi
  else
    echo "[entrypoint] WARNING: could not read the Asterisk version (got '${AST_VERSION}'); servers.asterisk_version left as is"
  fi
fi

# SIP stack: this image compiles chan_pjsip only, but VICIdial's system_settings
# default to allowed_sip_stacks='SIP' -- which keeps PJSIP out of the admin UI's
# phone and carrier protocol choices, so nothing created there could ever reach
# a channel driver that exists. Only the exact default is changed: an install
# that already chose PJSIP or SIP_and_PJSIP is left alone. This is a cluster-wide
# setting, but correcting 'SIP' is right for every dialer built from this image.
if [ -n "$DBUSER" ]; then
  SIP_STACKS=$(mysql_q "SELECT allowed_sip_stacks FROM system_settings LIMIT 1;" || true)
  if [ "$SIP_STACKS" = "SIP" ]; then
    echo "[entrypoint] allowed_sip_stacks SIP -> PJSIP (chan_sip is not built in this image)"
    mysql_q "UPDATE system_settings SET allowed_sip_stacks='PJSIP' WHERE allowed_sip_stacks='SIP';" \
      || echo "[entrypoint] allowed_sip_stacks UPDATE returned nonzero (continuing)"
  fi
fi

# Timing source. VICIdial's ConfBridge documentation calls for DAHDI timing:
# Asterisk's default res_timing_timerfd is disturbed every time Asterisk forks,
# which VICIdial does constantly for AGI, and that makes ConfBridge skip audio
# frames. So when /dev/dahdi/timer is mapped in (the default -- see the dialer
# `devices:` block in docker-compose.yaml) we noload the userspace timers, which
# leaves res_timing_dahdi as the only timing interface Asterisk can pick.
if [ -c /dev/dahdi/timer ]; then
  echo "[entrypoint] /dev/dahdi/timer present -> DAHDI timing (recommended)"
  grep -q '^noload => res_timing_timerfd.so' /etc/asterisk/modules.conf || \
    printf '\nnoload => res_timing_timerfd.so\nnoload => res_timing_kqueue.so\nnoload => res_timing_pthread.so\n' >> /etc/asterisk/modules.conf
else
  echo "[entrypoint] ============================ WARNING ============================"
  echo "[entrypoint] No /dev/dahdi/timer -- falling back to Asterisk's timerfd timer."
  echo "[entrypoint] This is NOT RECOMMENDED FOR PRODUCTION. VICIdial forks heavily"
  echo "[entrypoint] for AGI, and timerfd is disturbed by those forks, which makes"
  echo "[entrypoint] ConfBridge skip audio frames -- heard as choppy conference audio"
  echo "[entrypoint] on a busy dialer. See VICIdial's ConfBridge documentation:"
  echo "[entrypoint]   https://www.vicidial.org/docs/ConfBridge%20Documentation.txt"
  echo "[entrypoint] Fix: load the dahdi kmod on this host (see README, 'Dialer host"
  echo "[entrypoint] requirements') so the default device mapping can be used."
  echo "[entrypoint] ================================================================="
fi

# SIP transport. This image compiles chan_pjsip only (chan_sip is NOT built), and
# Asterisk's shipped pjsip.conf is commented out end to end -- so without this
# block nothing binds :5060 and no call can arrive. VICIdial's own pjsip files are
# written by the admin UI, but the sample has no #include lines at all, so they
# never take effect either; wire those in as well.
#
# VICI_EXT_IP is the address a carrier sees. Behind NAT it MUST be the public
# address: otherwise Asterisk advertises a private IP in SDP and media dies in one
# direction while signalling still looks perfectly healthy. Leave it unset when
# this host faces the carrier directly.
#
# VICI_SIP_PORT moves signalling off 5060. Many residential ISPs filter 5060/udp
# outright, which looks identical to a misconfigured trunk: the carrier's INVITEs
# simply never arrive. Twilio (and most carriers) accept an explicit port in the
# origination URI -- e.g. sip:203.0.113.1:5080 -- so hopping the port is usually
# enough. Media is unaffected; the RTP range is negotiated separately.
#
# VICI_PROXY puts the node behind an edge SIP proxy (docker-compose.cluster.yaml):
# the proxy and its media relay own the public address and all NAT handling, and
# this node only ever exchanges SIP and RTP with them across the private Docker
# network. Advertising an external address there would be actively wrong -- the
# proxy would be handed a public IP for a peer it reaches internally -- so
# VICI_EXT_IP is refused in that mode rather than silently half-applied.
#
# VICI_LOCAL_NETS lists the networks whose peers are addressed directly, never
# via the external address. The default (RFC1918 plus link-local) suits a host
# facing its carrier and LAN phones directly. Behind the proxy it must be ONLY
# the Docker network: phones and carriers are all "external" to the node then,
# and treating a LAN range as local would put the node's private address into
# Contact headers that only the proxy can route.
SIP_PORT="${VICI_SIP_PORT:-5060}"
LOCAL_NETS="${VICI_LOCAL_NETS:-192.168.0.0/16 10.0.0.0/8 172.16.0.0/12 169.254.0.0/16}"
LOCAL_NETS="${LOCAL_NETS//,/ }"
for net in $LOCAL_NETS; do
  if ! [[ "$net" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]; then
    echo "[entrypoint] FATAL: VICI_LOCAL_NETS entry '${net}' is not an IPv4 CIDR (e.g. 172.30.0.0/24)."
    exit 1
  fi
done
if ! [[ "$SIP_PORT" =~ ^[0-9]{1,5}$ ]]; then
  echo "[entrypoint] FATAL: VICI_SIP_PORT '${SIP_PORT}' is not a port number."
  exit 1
fi

PROXY="${VICI_PROXY:-}"
if [ -n "$PROXY" ]; then
  if ! [[ "$PROXY" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    echo "[entrypoint] FATAL: VICI_PROXY '${PROXY}' must be the proxy's plain IPv4 address on the dialer network."
    exit 1
  fi
  if [ -n "${VICI_EXT_IP:-}" ]; then
    echo "[entrypoint] FATAL: VICI_EXT_IP and VICI_PROXY are both set. Behind the proxy,"
    echo "[entrypoint] the proxy owns the public address -- unset VICI_EXT_IP for this node."
    exit 1
  fi
fi

{
  echo "; Generated by the container entrypoint on every start -- edits are lost."
  echo "[transport-udp]"
  echo "type=transport"
  echo "protocol=udp"
  echo "bind=0.0.0.0:${SIP_PORT}"
  if [ -n "${VICI_EXT_IP:-}" ]; then
    echo "external_media_address=${VICI_EXT_IP}"
    echo "external_signaling_address=${VICI_EXT_IP}"
  fi
  for net in $LOCAL_NETS; do
    echo "local_net=${net}"
  done
  if [ -n "$PROXY" ]; then
    # Every request now arrives from the proxy's single address, so carriers can
    # no longer be told apart from phones by source IP. The proxy tags INVITEs
    # from its configured carrier addresses with X-Vici-Trunk (and strips that
    # header from everything else); a carrier's identify section matches on it:
    #
    #   [twilio]
    #   type=identify
    #   endpoint=twilio
    #   match_header=X-Vici-Trunk: twilio
    #
    # and its endpoint inherits this template, which routes it via the proxy:
    #
    #   [twilio](vici-proxy-carrier)
    #   aors=twilio
    echo
    echo "[vici-proxy-carrier](!)"
    echo "type=endpoint"
    echo "context=trunkinbound"
    echo "outbound_proxy=sip:${PROXY}:5060\\;lr"
    echo "disallow=all"
    echo "allow=ulaw"
    echo "dtmf_mode=rfc4733"
    echo "rtp_symmetric=yes"
    echo "rewrite_contact=no"
    echo "direct_media=no"
    echo "trust_id_inbound=yes"
    echo "send_rpid=yes"
    echo "rtp_timeout=60"
    # The proxy's dispatcher health checks (OPTIONS, From: vici-proxy-ping@...).
    # Without an endpoint they are "unidentified requests": logged every ping and
    # counted toward Asterisk's unidentified-request flood threshold. The context
    # does not exist, so nothing sent as this endpoint can ever place a call.
    echo
    echo "[vici-proxy-ping]"
    echo "type=endpoint"
    echo "context=vici-proxy-null"
    echo "identify_by=username"
    echo "disallow=all"
    echo "allow=ulaw"
  fi
} > /etc/asterisk/pjsip-docker.conf

if [ -n "$PROXY" ]; then
  echo "[entrypoint] pjsip transport on :${SIP_PORT} behind edge proxy ${PROXY}; local nets: ${LOCAL_NETS}"
elif [ -n "${VICI_EXT_IP:-}" ]; then
  echo "[entrypoint] pjsip transport on :${SIP_PORT}, external address ${VICI_EXT_IP}"
else
  echo "[entrypoint] pjsip transport on :${SIP_PORT}, no external address (direct/LAN)"
fi

# Behind the proxy, a phone is reachable only back through it: its REGISTER
# arrives with a Path header naming the proxy, and every request to the phone
# must follow that Path (RFC 3327). VICIdial's default PJSIP phone config sets
# rewrite_contact=yes -- which would replace the phone's Contact with the proxy's
# own address and lose the phone entirely -- and has no Path support. So provide
# a conf template the admin assigns to each phone (Admin -> Phones -> Template ID).
# INSERT IGNORE: created once, never overwritten, so local edits to it survive.
if [ -n "$PROXY" ] && [ -n "$DBUSER" ]; then
  mysql_q "INSERT IGNORE INTO vicidial_conf_templates (template_id, template_name, template_contents)
           VALUES ('PROXY_PHONE', 'PJSIP phone behind the edge proxy',
           'aor/max_contacts = 1\naor/remove_existing = yes\naor/maximum_expiration = 3600\naor/minimum_expiration = 60\naor/default_expiration = 120\naor/qualify_frequency = 30\naor/support_path = yes\nendpoint/context = default\nendpoint/dtmf_mode = rfc4733\nendpoint/trust_id_inbound = no\nendpoint/send_rpid = yes\nendpoint/inband_progress = no\nendpoint/tos_audio = ef\nendpoint/language = en\nendpoint/rtp_symmetric = yes\nendpoint/rewrite_contact = no\nendpoint/rtp_timeout = 60\nendpoint/use_ptime = yes\nendpoint/moh_suggest = default\nendpoint/direct_media = no');" \
    || echo "[entrypoint] PROXY_PHONE template INSERT returned nonzero (continuing)"
fi

# pjsip_wizard-vicidial.conf is deliberately NOT included here: it holds
# `type = wizard` sections, which only res_pjsip_config_wizard understands, and
# it is loaded from pjsip_wizard.conf (VICIdial's sample, shipped by the image).
# Included into pjsip.conf as well, every wizard phone would be parsed twice --
# once by a loader that rejects it.
for inc in pjsip-docker.conf pjsip-vicidial.conf; do
  grep -q "^#include ${inc}\$" /etc/asterisk/pjsip.conf || \
    printf '#include %s\n' "$inc" >> /etc/asterisk/pjsip.conf
done

exec /usr/bin/supervisord -c /etc/supervisor/supervisord.conf
