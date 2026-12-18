#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034
# Supervisor smoke test: respawn-with-backoff, crash cap, finish-125,
# main-service shutdown, and TERM forwarding. Runnable on any host with
# bash (no image build needed):
#   bash tests/supervisor-smoke.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SUP="$ROOT/scripts/hermes-supervisor.sh"
WORK="$(mktemp -d)"
trap 'kill "${SUP_PID:-}" 2>/dev/null; rm -rf "$WORK"' EXIT
fail=0
check() { if eval "$2"; then echo "ok - $1"; else echo "FAIL - $1"; fail=1; fi; }

mkdir -p "$WORK/svc/main-svc" "$WORK/svc/flaky" "$WORK/svc/doomed" "$WORK/svc/permanent"

cat > "$WORK/svc/main-svc/run" <<EOF
#!/usr/bin/env bash
trap 'echo termed > "$WORK/main-termed"; exit 0' TERM INT
while true; do sleep 0.2; done
EOF
touch "$WORK/svc/main-svc/main"

cat > "$WORK/svc/flaky/run" <<EOF
#!/usr/bin/env bash
n=\$(cat "$WORK/flaky.count" 2>/dev/null || echo 0)
n=\$((n + 1)); echo "\$n" > "$WORK/flaky.count"
if (( n < 3 )); then exit 3; fi
trap 'exit 0' TERM INT
while true; do sleep 0.2; done
EOF

cat > "$WORK/svc/doomed/run" <<EOF
#!/usr/bin/env bash
n=\$(cat "$WORK/doomed.count" 2>/dev/null || echo 0)
n=\$((n + 1)); echo "\$n" > "$WORK/doomed.count"
exit 7
EOF

cat > "$WORK/svc/permanent/run" <<EOF
#!/usr/bin/env bash
echo ran >> "$WORK/permanent.count"
exit 9
EOF
cat > "$WORK/svc/permanent/finish" <<EOF
#!/usr/bin/env bash
exit 125
EOF
chmod +x "$WORK/svc/"*/run "$WORK/svc/permanent/finish"

HERMES_SUPERVISOR_RESTART_DELAY=1 \
HERMES_SUPERVISOR_MAX_CRASHES=3 \
HERMES_SUPERVISOR_CRASH_WINDOW=60 \
  bash "$SUP" "$WORK/svc" > "$WORK/sup.log" 2>&1 &
SUP_PID=$!

# flaky: fails twice (1s, 2s backoff) then stays up
for _ in $(seq 1 30); do
  [[ "$(cat "$WORK/flaky.count" 2>/dev/null || echo 0)" -ge 3 ]] && break
  sleep 0.5
done
check "flaky respawned until stable (3 starts)" \
  '[[ "$(cat "$WORK/flaky.count")" -ge 3 ]]'

# doomed: capped at MAX_CRASHES=3 starts, supervisor still running (main alive)
sleep 2
check "doomed capped at 3 starts" '[[ "$(cat "$WORK/doomed.count")" -eq 3 ]]'
check "permanent stopped after 1 start (finish 125)" \
  '[[ "$(wc -l < "$WORK/permanent.count")" -eq 1 ]]'
check "supervisor still alive while main runs" 'kill -0 "$SUP_PID" 2>/dev/null'

# TERM: forwarded to main child, supervisor exits 143
kill -TERM "$SUP_PID"
wait "$SUP_PID"; sup_rc=$?
SUP_PID=""
sleep 0.5
check "main received TERM" '[[ -f "$WORK/main-termed" ]]'
check "supervisor exited 143 on TERM" '[[ "$sup_rc" -eq 143 ]]'

echo "--- supervisor log ---"
cat "$WORK/sup.log"
exit "$fail"
