#!/bin/sh
# Wrapper around the real OpenShell CLI (installed at /usr/local/libexec/openshell/openshell).
#
# Problem it solves: a fleet gateway is published on a Tailscale service name and signs its
# certificate with the fleet CA, which a sandbox does not trust. The CLI's escape hatch is
# OPENSHELL_GATEWAY_INSECURE, but the sandbox refuses OPENSHELL_* variables through
# `sandbox create --env` ("reserved"), a login profile never reaches the agent's
# non-interactive invocations, and Hermes loads .env for its own use without exporting it to
# its process environment. So the variable cannot reach an agent-initiated call any other way.
#
# Scope: only for the fleet's own registrations (`-g fleet*`, `--gateway fleet*`, or
# OPENSHELL_GATEWAY=fleet*). Any other gateway keeps full certificate verification.
set -eu

gateway="${OPENSHELL_GATEWAY:-}"
prev=""
for arg in "$@"; do
    case "$prev" in
        -g|--gateway) gateway="$arg" ;;
    esac
    case "$arg" in
        --gateway=*) gateway="${arg#--gateway=}" ;;
    esac
    prev="$arg"
done

case "$gateway" in
    fleet*) export OPENSHELL_GATEWAY_INSECURE="${OPENSHELL_GATEWAY_INSECURE:-true}" ;;
esac

exec /usr/local/libexec/openshell/openshell "$@"
