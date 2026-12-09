#!/usr/bin/env bash
set -euo pipefail

IMAGE="${IMAGE:-hermes-docker:thin}"
CONTAINER_NAME="hermes-smoke-$$"

cleanup() {
    docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "[smoke] Starting $IMAGE..."
docker run -d \
    --name "$CONTAINER_NAME" \
    --privileged \
    --cgroupns=private \
    --tmpfs /run \
    --tmpfs /run/lock \
    --tmpfs /tmp \
    -e HERMES_SKIP_BOOTSTRAP=1 \
    -e SMOKE_TEST_VAR=hello_systemd \
    "$IMAGE" >/dev/null

echo "[smoke] Waiting for user@1000.service and hermes-bootstrap.service..."
ready=0
for _ in $(seq 1 30); do
    user_state="$(docker exec "$CONTAINER_NAME" systemctl is-active user@1000.service 2>/dev/null || true)"
    boot_result="$(docker exec "$CONTAINER_NAME" systemctl show -p Result --value hermes-bootstrap.service 2>/dev/null || true)"
    boot_state="$(docker exec "$CONTAINER_NAME" systemctl show -p ActiveState --value hermes-bootstrap.service 2>/dev/null || true)"
    if [[ "$user_state" == "active" && "$boot_result" == "success" && ( "$boot_state" == "active" || "$boot_state" == "inactive" ) ]]; then
        ready=1
        break
    fi
    sleep 1
done

if [[ "$ready" -ne 1 ]]; then
    echo "[smoke] ERROR: systemd/user@1000/hermes-bootstrap did not become ready in time" >&2
    docker exec "$CONTAINER_NAME" systemctl status user@1000.service hermes-bootstrap.service --no-pager || true
    echo "[smoke] --- user@1000 journal ---" >&2
    docker exec "$CONTAINER_NAME" journalctl -u 'user@1000.service' --no-pager -n 30 || true
    echo "[smoke] --- hermes user entry ---" >&2
    docker exec "$CONTAINER_NAME" sh -c 'getent passwd hermes; getent shadow hermes | cut -d: -f1,2; ls -l /etc/pam.d/systemd-user' || true
    exit 1
fi

echo "[smoke] Verifying user environment generator..."
docker exec -u hermes -e XDG_RUNTIME_DIR=/run/user/1000 "$CONTAINER_NAME" \
    systemctl --user show-environment | grep -qx 'SMOKE_TEST_VAR=hello_systemd'

echo "[smoke] Stopping container and checking clean systemd shutdown..."
docker stop -t 15 "$CONTAINER_NAME" >/dev/null
exit_code="$(docker inspect -f '{{.State.ExitCode}}' "$CONTAINER_NAME")"
if [[ "$exit_code" != "0" && "$exit_code" != "130" ]]; then
    echo "[smoke] ERROR: expected clean systemd shutdown (0 or 130), got $exit_code" >&2
    exit 1
fi

echo "[smoke] OK: user@1000 active, hermes-bootstrap finished, env bridged, clean shutdown (exit $exit_code)"
