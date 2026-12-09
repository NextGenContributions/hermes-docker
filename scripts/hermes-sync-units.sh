#!/usr/bin/env bash
# Install/refresh the Hermes systemd user units from the image and bring the
# enabled ones up. Runs on every boot (hermes-units.service) and once more from
# the first-boot bootstrap, so a new image updates the unit files that live on
# the persistent volume instead of leaving the old ones behind.
set -euo pipefail

log() {
    printf '[hermes-units] %s\n' "$*"
}

UNIT_SRC=/usr/local/share/hermes
UNIT_DST="$HOME/.config/systemd/user"
UNITS=(
    hermes-gateway.service
    hermes-dashboard.service
    hermes-leafwiki.service
    hermes-leafwiki-resync.service
    hermes-leafwiki-resync.timer
)

# Nothing to manage until Hermes is installed (first boot: bootstrap installs it
# and calls this script again afterwards).
if [[ ! -x "$HOME/.local/bin/hermes" ]]; then
    log "hermes is not installed yet; not touching the units"
    exit 0
fi

# Wait for the user D-Bus socket so `systemctl --user` works reliably.
for _ in $(seq 1 60); do
    if [[ -S "/run/user/1000/bus" ]]; then
        break
    fi
    sleep 0.5
done
if [[ ! -S "/run/user/1000/bus" ]]; then
    log "ERROR: /run/user/1000/bus did not appear in time"
    exit 1
fi

install -d "$UNIT_DST"

resync_freq="${LEAFWIKI_RESYNC_FREQ:-1h}"
if [[ "$resync_freq" =~ ^[0-9]+$ ]]; then
    resync_freq="${resync_freq}s"
fi

changed=()
for unit in "${UNITS[@]}"; do
    # The gateway unit is owned by upstream: `hermes gateway run` rewrites it to
    # match the installed checkout ("Updated gateway user service definition to
    # match the current Hermes install"). We only seed it when it is missing,
    # because `hermes gateway install` refuses to write a user-scope unit inside
    # a container. Overwriting it here would fight upstream on every boot.
    if [[ "$unit" == "hermes-gateway.service" && -f "$UNIT_DST/$unit" ]]; then
        continue
    fi

    rendered="$(mktemp)"
    cp -f "$UNIT_SRC/$unit" "$rendered"
    if [[ "$unit" == "hermes-leafwiki-resync.timer" ]]; then
        sed -i \
            -e "s|^OnActiveSec=.*|OnActiveSec=${resync_freq}|" \
            -e "s|^OnUnitActiveSec=.*|OnUnitActiveSec=${resync_freq}|" \
            "$rendered"
    fi
    if ! cmp -s "$rendered" "$UNIT_DST/$unit"; then
        cp -f "$rendered" "$UNIT_DST/$unit"
        changed+=("$unit")
        log "installed $unit"
    fi
    rm -f "$rendered"
done

systemctl --user daemon-reload

# A unit file that changed while its service was running only takes effect after
# a restart (daemon-reload alone does not restart anything). Do this before the
# enable/start block, so a unit that was not running yet is simply started once
# instead of being started and then immediately restarted.
for unit in "${changed[@]}"; do
    if systemctl --user is-active --quiet "$unit"; then
        log "restarting $unit to pick up the new unit file"
        systemctl --user restart "$unit"
    fi
done

leafwiki_data_dir="${LEAFWIKI_DATA_DIR-$HOME/.hermes/leafwiki}"
if [[ -n "$leafwiki_data_dir" ]]; then
    log "LEAFWIKI_DATA_DIR=$leafwiki_data_dir; enabling leafwiki and its resync timer (every ${resync_freq})"
    if [[ "$(id -u)" -eq 0 ]]; then
        install -d -m 0755 -o hermes -g hermes "$leafwiki_data_dir"
    else
        install -d -m 0755 "$leafwiki_data_dir"
    fi
    systemctl --user enable hermes-leafwiki.service hermes-leafwiki-resync.timer
    systemctl --user start hermes-leafwiki.service hermes-leafwiki-resync.timer
else
    # Disable on request: an operator clearing LEAFWIKI_DATA_DIR gets the units
    # turned off on the next boot instead of a service that exits on ExecCondition.
    if systemctl --user is-enabled --quiet hermes-leafwiki.service 2>/dev/null; then
        log "LEAFWIKI_DATA_DIR is empty; disabling leafwiki and its resync timer"
        systemctl --user disable --now hermes-leafwiki.service hermes-leafwiki-resync.timer || true
    fi
fi

log "enabling gateway and dashboard"
systemctl --user enable hermes-gateway.service hermes-dashboard.service
systemctl --user start hermes-gateway.service hermes-dashboard.service

log "units in sync"
