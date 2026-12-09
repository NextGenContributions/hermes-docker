#!/usr/bin/env bash
set -euo pipefail

ENV_FILE="/run/hermes-container.env"

# Bridge container environment variables to systemd units and user@1000.service
# via tmpfs so secrets never touch the image or persistent volume.
umask 027
: > "$ENV_FILE"
while IFS= read -r -d '' entry; do
    key="${entry%%=*}"
    val="${entry#*=}"
    case "$key" in
        HOME|USER|LOGNAME|PATH|PWD|OLDPWD|SHLVL|_|HOSTNAME|TERM|'') continue ;;
    esac
    if [[ "$val" == *$'\n'* ]]; then
        continue
    fi
    printf '%s=%s\n' "$key" "$val" >> "$ENV_FILE"
done < <(env -0)
chown root:hermes "$ENV_FILE"
chmod 0640 "$ENV_FILE"

# Ensure /home/hermes exists and is owned by UID 1000 (e.g., fresh host bind mount).
if [[ ! -d /home/hermes ]]; then
    mkdir -p /home/hermes
fi
if [[ "$(stat -c '%u' /home/hermes)" != "1000" ]]; then
    chown hermes:hermes /home/hermes
fi
for skel in /etc/skel/.bash_logout /etc/skel/.bash_profile /etc/skel/.bashrc; do
    base="$(basename "$skel")"
    if [[ -f "$skel" && ! -e "/home/hermes/$base" ]]; then
        cp -a "$skel" "/home/hermes/$base"
        chown hermes:hermes "/home/hermes/$base"
    fi
done

mkdir -p /var/lib/systemd/linger
touch /var/lib/systemd/linger/hermes

exec /usr/sbin/init "$@"
