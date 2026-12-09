#!/usr/bin/env bash
set -euo pipefail

systemctl is-active --quiet user@1000.service
test -f /home/hermes/.hermes/.bootstrap-done
runuser -u hermes -- env XDG_RUNTIME_DIR=/run/user/1000 \
    systemctl --user is-active --quiet hermes-gateway.service
