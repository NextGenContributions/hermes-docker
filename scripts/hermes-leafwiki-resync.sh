#!/usr/bin/env bash
set -euo pipefail

pkill -SIGHUP -x leafwiki 2>/dev/null || true
