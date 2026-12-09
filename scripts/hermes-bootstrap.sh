#!/usr/bin/env bash
set -euo pipefail

log() {
    printf '[hermes-bootstrap] %s\n' "$*"
}

if [[ "${HERMES_SKIP_BOOTSTRAP:-0}" == "1" ]]; then
    log "HERMES_SKIP_BOOTSTRAP=1 set; skipping Hermes installation"
    exit 0
fi

export PATH="$HOME/.local/bin:$PATH"

if [[ "${HERMES_NO_SYSTEMD:-0}" == "1" && -f "$HOME/.hermes/.bootstrap-done" && -x "$HOME/.local/bin/hermes" && -d "$HOME/.hermes/hermes-agent" ]]; then
    log "Hermes already bootstrapped; skipping"
    exit 0
fi

if [[ "${HERMES_NO_SYSTEMD:-0}" != "1" ]]; then
    # Wait for the user D-Bus socket so `systemctl --user` works reliably.
    for _ in $(seq 1 30); do
        if [[ -S "/run/user/1000/bus" ]]; then
            break
        fi
        sleep 0.5
    done
    if [[ ! -S "/run/user/1000/bus" ]]; then
        log "ERROR: /run/user/1000/bus did not appear in time"
        exit 1
    fi
fi

if [[ ! -x "$HOME/.local/bin/hermes" || ! -d "$HOME/.hermes/hermes-agent" ]]; then
    log "Installing Hermes Agent via official installer..."
    installer_tmp="$(mktemp /tmp/hermes-install.XXXXXX.sh)"
    trap 'rm -f "$installer_tmp"' EXIT

    attempt=1
    max_attempts=5
    delay=2
    while true; do
        if curl -fsSL https://hermes-agent.nousresearch.com/install.sh -o "$installer_tmp"; then
            break
        fi
        if (( attempt >= max_attempts )); then
            log "ERROR: Failed to download Hermes installer after ${max_attempts} attempts"
            exit 1
        fi
        log "Download failed (attempt ${attempt}/${max_attempts}); retrying in ${delay}s..."
        sleep "$delay"
        attempt=$((attempt + 1))
        delay=$((delay * 2))
    done

    install_args=(--non-interactive --no-gateway-service)
    if [[ -n "${HERMES_CHANNEL:-}" ]]; then
        install_args+=(--channel "$HERMES_CHANNEL")
    fi

    bash "$installer_tmp" "${install_args[@]}"
    rm -f "$installer_tmp"
    trap - EXIT
else
    log "Hermes binary and checkout already present; skipping installer"
fi

if [[ "${HERMES_NO_SYSTEMD:-0}" != "1" ]]; then
    # Unit files, enablement and the first start all live in one place so an image
    # update (which ships new units) refreshes the copies on the volume too.
    log "Syncing systemd user units and starting the services..."
    /usr/local/bin/hermes-sync-units.sh
fi

mkdir -p "$HOME/.hermes"
touch "$HOME/.hermes/.bootstrap-done"
log "Bootstrap complete"
