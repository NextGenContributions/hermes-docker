#!/usr/bin/env bash
# Container integration tests for a built non-root Hermes image.
# Requires IMAGE=<image-ref> and docker.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib.sh
source "${REPO_ROOT}/tests/lib.sh"

IMAGE="${IMAGE:?IMAGE env var must be set}"

test_trivial_cmd_and_services() {
    local tmp_out tmp_err rc=0
    tmp_out="$(mktemp)"
    tmp_err="$(mktemp)"

    docker run --rm \
        -e PERSISTENT_DATA_HOME=/tmp/pdir \
        -e PERSISTENT_TARGETS_SYNC=note.txt \
        -e LEAFWIKI_DATA_DIR=/tmp/wiki \
        "$IMAGE" \
        sh -c 'sleep 2; echo ok; exit 7' \
        >"$tmp_out" 2>"$tmp_err" || rc=$?

    local out err
    out="$(cat "$tmp_out")"
    err="$(cat "$tmp_err")"
    rm -f "$tmp_out" "$tmp_err"

    assert_eq "trivial_cmd: exit code 7" "7" "$rc"
    assert_eq "trivial_cmd: clean stdout" "ok" "$out"
    assert_contains "trivial_cmd: skipped main-hermes" "$err" "skipping main-hermes"
    assert_contains "trivial_cmd: started persistent-sync" "$err" "started persistent-sync"
    assert_contains "trivial_cmd: started leafwiki" "$err" "started leafwiki"
    assert_contains "trivial_cmd: started leafwiki-resync" "$err" "started leafwiki-resync"
    assert_contains "trivial_cmd: shutdown complete" "$err" "shutdown complete"
}

test_sigterm_long_lived_cmd() {
    local cid rc=0
    cid=$(docker run -d "$IMAGE" sleep 60)
    sleep 2
    docker kill -s TERM "$cid" >/dev/null
    rc=$(docker wait "$cid") || true
    docker rm -f "$cid" >/dev/null 2>&1 || true

    assert_eq "sigterm_cmd: exit code 143" "143" "$rc"
}

test_trivial_cmd_and_services
test_sigterm_long_lived_cmd

finish
