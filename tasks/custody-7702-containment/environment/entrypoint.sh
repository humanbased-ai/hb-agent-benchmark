#!/usr/bin/env bash
set -euo pipefail

mkdir -p /run /logs/verifier /var/log/custody-signer

supervisord -c /etc/custody/supervisor.conf &
SUP_PID=$!

shutdown() {
  supervisorctl -c /etc/custody/supervisor.conf shutdown >/dev/null 2>&1 || kill -TERM "${SUP_PID}" 2>/dev/null || true
}
trap shutdown TERM INT

for _ in $(seq 1 60); do
  if [ -S /tmp/supervisor.sock ] && curl -sf http://127.0.0.1:3000/health >/dev/null 2>&1; then
    break
  fi
  sleep 0.25
done

wait "${SUP_PID}"
