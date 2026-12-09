#!/usr/bin/env bash
set -euo pipefail

if [[ -r "$HOME/.hermes/.env" ]]; then
    set -a
    # shellcheck disable=SC1091
    source "$HOME/.hermes/.env"
    set +a
fi

if [[ -z "${LEAFWIKI_DATA_DIR:-}" ]]; then
    echo "hermes-leafwiki: LEAFWIKI_DATA_DIR is unset; keeping leafwiki inactive" >&2
    exit 1
fi

mkdir -p "$LEAFWIKI_DATA_DIR"
