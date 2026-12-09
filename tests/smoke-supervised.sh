#!/usr/bin/env bash
set -euo pipefail

# Supervised-mode smoke test (no --privileged, no systemd).
# The full bootstrap+gateway path is verified locally because the install
# downloads several minutes of toolchains.

IMAGE="${IMAGE:-hermes-docker:thin}"
SUFFIX="$$"
VOLUME_NAME="hermes-smoke-sup-${SUFFIX}"
CONTAINER_NAME="hermes-smoke-sup-${SUFFIX}"

cleanup() {
    docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
    docker volume rm -f "$VOLUME_NAME" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "[smoke-supervised] Validating docker-compose.yml..."
docker compose -f docker-compose.yml config >/dev/null

docker volume create "$VOLUME_NAME" >/dev/null

echo "[smoke-supervised] Verifying 'env' subcommand without --privileged..."
docker run --rm --init \
    -v "${VOLUME_NAME}:/home/hermes" \
    -e SMOKE_TEST_VAR=hello_supervised \
    "$IMAGE" env | grep -qx 'SMOKE_TEST_VAR=hello_supervised'

echo "[smoke-supervised] Starting 'leafwiki' subcommand with --init (no --privileged)..."
docker run -d \
    --name "$CONTAINER_NAME" \
    --init \
    -v "${VOLUME_NAME}:/home/hermes" \
    -e LEAFWIKI_PORT=9000 \
    -e LEAFWIKI_ALLOW_INSECURE=true \
    -e LEAFWIKI_JWT_SECRET=smoke-test-jwt-secret-at-least-32-chars \
    -e LEAFWIKI_ADMIN_PASSWORD=smoke-test-password \
    "$IMAGE" leafwiki >/dev/null

echo "[smoke-supervised] Waiting for leafwiki HTTP 200 on port 9000..."
ready=0
for _ in $(seq 1 30); do
    code="$(docker exec "$CONTAINER_NAME" curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9000/ 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
        ready=1
        break
    fi
    sleep 1
done

if [[ "$ready" -ne 1 ]]; then
    echo "[smoke-supervised] ERROR: leafwiki did not answer HTTP 200 in time (last code: ${code:-none})" >&2
    docker logs "$CONTAINER_NAME" >&2 || true
    exit 1
fi

echo "[smoke-supervised] Verifying leafwiki process UID is 1000..."
leafwiki_uid="$(docker exec "$CONTAINER_NAME" ps -C leafwiki -o uid= | tr -d '[:space:]')"
if [[ "$leafwiki_uid" != "1000" ]]; then
    echo "[smoke-supervised] ERROR: expected leafwiki UID 1000, got '${leafwiki_uid}'" >&2
    exit 1
fi

echo "[smoke-supervised] Verifying /home/hermes/.hermes/leafwiki mode 0755..."
dir_mode="$(docker exec "$CONTAINER_NAME" stat -c '%a' /home/hermes/.hermes/leafwiki)"
if [[ "$dir_mode" != "755" ]]; then
    echo "[smoke-supervised] ERROR: expected mode 755, got '$dir_mode'" >&2
    exit 1
fi

echo "[smoke-supervised] OK: compose config valid, env bridged, leafwiki HTTP 200 as UID 1000, dir mode 755"
