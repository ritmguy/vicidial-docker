#!/bin/bash
# Create the edge proxy's database account (cluster option only).
#
#     docker compose -f docker-compose.yaml -f docker-compose.cluster.yaml \
#       exec db grant-proxy
#
# The proxy looks up which dialer each phone belongs to -- phones.server_ip --
# and needs nothing else, so the account gets SELECT on that one table and
# nothing more. It is bound to 127.0.0.1: the proxy is host-networked on the
# same machine and connects over loopback TCP. (A 'localhost' grant would cover
# unix-socket connections only -- the same reasoning as 03-lockdown.sh.)
#
# The password comes from PROXY_DB_PASSWORD, which the cluster override loads
# into this container from docker/proxy/proxy.env -- the same file the proxy
# reads -- so it is never typed on a command line. Re-running is safe: it resets
# the password to the current value and re-applies the same single grant.
set -eu

PASS="${PROXY_DB_PASSWORD:-}"
DBNAME="${MYSQL_DATABASE:-asterisk}"

if [ -z "$PASS" ]; then
  echo "grant-proxy: PROXY_DB_PASSWORD is not set in this container." >&2
  echo "Create docker/proxy/proxy.env from proxy.env.example, then recreate db with" >&2
  echo "both compose files so it loads that file:" >&2
  echo "  docker compose -f docker-compose.yaml -f docker-compose.cluster.yaml up -d db" >&2
  exit 1
fi
# Same rule the proxy enforces: the password sits inside a mysql:// URL there,
# and inside a single-quoted SQL literal here, so neither side needs escaping.
if ! [[ "$PASS" =~ ^[A-Za-z0-9._-]{16,128}$ ]]; then
  echo "grant-proxy: PROXY_DB_PASSWORD must be 16-128 chars of [A-Za-z0-9._-]." >&2
  echo "Generate one with: openssl rand -hex 24" >&2
  exit 1
fi
if ! [[ "$DBNAME" =~ ^[A-Za-z0-9_]{1,64}$ ]]; then
  echo "grant-proxy: MYSQL_DATABASE '${DBNAME}' is not a plain database name." >&2
  exit 1
fi

mysql -uroot -p"${MYSQL_ROOT_PASSWORD}" <<SQL
CREATE USER IF NOT EXISTS 'opensips'@'127.0.0.1' IDENTIFIED BY '${PASS}';
ALTER USER 'opensips'@'127.0.0.1' IDENTIFIED BY '${PASS}';
GRANT SELECT ON \`${DBNAME}\`.\`phones\` TO 'opensips'@'127.0.0.1';
FLUSH PRIVILEGES;
SQL

echo "[grant-proxy] granted opensips@127.0.0.1 SELECT on ${DBNAME}.phones"
