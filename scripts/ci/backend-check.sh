#!/usr/bin/env bash
# Runs the backend's Gradle checks with a Postgres for the database tests.
#
#   1. DEVPORTAL_TEST_DB_URL already set: that database is used (tests write to it).
#   2. Else, Postgres server binaries on this host: a throwaway server on 127.0.0.1,
#      with its data in the checkout, stopped and removed on exit.
#   3. Else the database tests skip; with REQUIRE_POSTGRES=1 this is a failure.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# Of the given directories, the highest-versioned one that holds initdb.
newest_with_initdb() {
  printf '%s\n' "$@" | sort -V | while read -r d; do
    if [ -x "$d/initdb" ]; then echo "$d"; fi
  done | tail -n 1
}

# CLOUDSTACK_PG_BIN, then the distribution's packages, then cloud-stack's
# postgres-server pack (which is not put on PATH), then PATH.
pg_bin() {
  local packs dir cmd
  packs=${CLOUDSTACK_PACK_CACHE:-${CLOUDSTACK_WORKSPACE:-/workspace}/.cloudstack/packs}
  dir=$(newest_with_initdb "${CLOUDSTACK_PG_BIN:-}")
  [ -n "$dir" ] || dir=$(newest_with_initdb /usr/lib/postgresql/*/bin)
  [ -n "$dir" ] || dir=$(newest_with_initdb "$packs"/postgres-*/bin)
  if [ -z "$dir" ]; then
    cmd=$(command -v initdb || command -v pg_ctl || true)
    if [ -n "$cmd" ]; then dir=$(dirname "$cmd"); fi
  fi
  echo "$dir"
}

start_postgres() {
  local bin=$1 port
  pg_dir=$(mktemp -d "$PWD/.ci-pg.XXXXXX")
  trap '"$pg_ctl" -D "$pg_dir/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$pg_dir"' EXIT
  pg_ctl=$bin/pg_ctl
  "$bin/initdb" -D "$pg_dir/data" -U devportal --auth=trust --encoding=UTF8 --locale=C >/dev/null
  echo 'CREATE DATABASE devportal;' | "$bin/postgres" --single -D "$pg_dir/data" postgres >/dev/null
  port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
  if ! "$pg_ctl" -D "$pg_dir/data" -l "$pg_dir/log" -w \
      -o "-p $port -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off" start; then
    cat "$pg_dir/log" >&2
    exit 1
  fi
  export DEVPORTAL_TEST_DB_URL="jdbc:postgresql://127.0.0.1:$port/devportal"
  export DEVPORTAL_TEST_DB_USER=devportal
  # Trust authentication: nothing to configure, whatever the tests send is ignored.
  unset DEVPORTAL_TEST_DB_PASSWORD
  echo "Database tests: using a throwaway Postgres on 127.0.0.1:$port ($bin)"
}

if [ -n "${DEVPORTAL_TEST_DB_URL:-}" ]; then
  echo "Database tests: using the database in DEVPORTAL_TEST_DB_URL"
else
  bin=$(pg_bin)
  reason=
  if [ -z "$bin" ]; then
    reason="no Postgres server binaries (initdb) found"
  elif [ "$(id -u)" = 0 ]; then
    reason="Postgres does not run as root"
  elif ! command -v python3 >/dev/null; then
    reason="python3 is needed to pick a free port"
  fi
  if [ -z "$reason" ]; then
    start_postgres "$bin"
  elif [ "${REQUIRE_POSTGRES:-}" = 1 ]; then
    echo "REQUIRE_POSTGRES=1 but there is no Postgres for the database tests: $reason" >&2
    exit 1
  else
    echo "Database tests will be skipped: $reason, and DEVPORTAL_TEST_DB_URL is unset"
  fi
fi

# No exec: the EXIT trap has to run. `clean` makes the tests run, never UP-TO-DATE.
cd backend
./gradlew --no-daemon clean check
