#!/usr/bin/env bash
# Runs a Valkey with TLS for the tests, with a certificate from an authority that
# is made up on the spot and that no machine trusts.
#
#   test/support/tls_store.sh start [PORT]   default 6600, on 127.0.0.1
#   test/support/tls_store.sh stop [PORT]
#
# "start" prints the settings of the tests, so that this runs them:
#
#   env $(test/support/tls_store.sh start) mix test
#
# The certificate is valid for localhost, 127.0.0.1 and ::1. DEADHEAT_TEST_ENGINE
# names another container program than podman, DEADHEAT_TEST_ENGINE_OPTIONS more
# options for its "run".
set -euo pipefail

port=${2:-6600}
name=dh-tls-$port
engine=${DEADHEAT_TEST_ENGINE:-podman}
dir=${TMPDIR:-/tmp}/$name

stop() {
  "$engine" rm --force "$name" > /dev/null 2>&1 || true
  rm -rf "$dir"
}

start() {
  stop
  mkdir -p "$dir/server"

  # The key of the authority is thrown away below.
  openssl req -x509 -newkey rsa:2048 -nodes -days 7 -subj "/CN=Deadheat test CA" \
    -keyout "$dir/ca.key" -out "$dir/ca.pem" 2> /dev/null
  openssl req -newkey rsa:2048 -nodes -subj "/CN=Deadheat test store" \
    -keyout "$dir/server/key.pem" -out "$dir/server.csr" 2> /dev/null
  printf '%s\n' "subjectAltName=DNS:localhost,IP:127.0.0.1,IP:::1" "extendedKeyUsage=serverAuth" \
    > "$dir/extensions"
  openssl x509 -req -in "$dir/server.csr" -CA "$dir/ca.pem" -CAkey "$dir/ca.key" -days 7 \
    -extfile "$dir/extensions" -out "$dir/server/cert.pem" 2> /dev/null
  rm "$dir/ca.key" "$dir/server.csr" "$dir/extensions"
  # Valkey drops root before it reads them.
  chmod 755 "$dir" "$dir/server"
  chmod 644 "$dir/ca.pem" "$dir/server/"*

  # shellcheck disable=SC2086 # Several options in one variable.
  "$engine" run --detach --name "$name" ${DEADHEAT_TEST_ENGINE_OPTIONS:-} \
    --publish "127.0.0.1:$port:6379" --volume "$dir/server:/tls:ro" \
    docker.io/valkey/valkey:8-alpine valkey-server \
    --port 0 --tls-port 6379 --tls-auth-clients no --save "" \
    --tls-cert-file /tls/cert.pem --tls-key-file /tls/key.pem > /dev/null

  for _ in $(seq 50); do
    if "$engine" exec "$name" valkey-cli --tls --insecure ping > /dev/null 2>&1; then
      echo "DEADHEAT_TEST_TLS_URL=rediss://localhost:$port"
      echo "DEADHEAT_TEST_TLS_CA=$dir/ca.pem"
      return
    fi
    sleep 0.2
  done
  echo "The store did not start:" >&2
  "$engine" logs "$name" >&2
  exit 1
}

case ${1:-} in
  start) start ;;
  stop) stop ;;
  *)
    echo "usage: $0 start|stop [PORT]" >&2
    exit 2
    ;;
esac
