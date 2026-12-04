#!/usr/bin/env bash
# Local/CI test runner for non-root supervisor, CST specs, and integration tests.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

shellcheck -x s6-supervisor.sh entrypoint.nonroot.sh entrypoint.nonroot-openshell.sh tests/*.sh
bash tests/test_supervisor.sh

if [[ -n "${IMAGE:-}" ]]; then
    arch="${EXPECTED_ARCH:-$(uname -m)}"
    case "$arch" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
    esac
    cst_bin="${CST_BIN:-container-structure-test}"
    if command -v "$cst_bin" >/dev/null 2>&1; then
        "$cst_bin" test --image "$IMAGE" \
            --config tests/cst/nonroot.yaml \
            --config "tests/cst/${arch}.yaml"
    fi
    IMAGE="$IMAGE" bash tests/test_integration.sh
fi
