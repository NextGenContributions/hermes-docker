#!/usr/bin/env bash
# entrypoint.nonroot-openshell.sh
#
# Thin OpenShell wrapper around the base non-root entrypoint.
# Re-syncs OpenShell credential placeholders into .env files, then execs
# /usr/local/bin/entrypoint.nonroot.base.sh.
set -euo pipefail

# OpenShell: re-sync provider placeholders into env files before any service starts.
# OpenShell mints new handles (openshell:resolve:env:<KEY>) per sandbox create. Hermes loads
# .env with override=True, so stale handles there would beat the live environment.
#
# Injected keys are discovered at runtime: every env var whose value is an OpenShell
# placeholder. No key names are hard-coded here.
#   <KEY>                   (no PROFILE_ prefix)  -> $HERMES_HOME/.env and every
#                                                    $HERMES_HOME/profiles/<name>/.env
#   PROFILE_<NAME>_<KEY>    -> profiles/<name>/.env only, as <KEY>, overriding the shared value
#                              (NAME uppercased, '-' -> '_'; PROFILE_DEFAULT_* feeds the main .env)
sync_env_placeholders() {
    local home="${HERMES_HOME:-/opt/data}"
    python3 - "$home" <<'PY' || echo "[entrypoint-nonroot] Warning: placeholder sync failed" >&2
import os, re, sys

home = sys.argv[1]
PLACEHOLDER = "openshell:resolve:env:"
injected = {k: v for k, v in os.environ.items() if v.startswith(PLACEHOLDER)}
shared = {k: v for k, v in injected.items() if not k.startswith("PROFILE_")}


def write_env(path, pairs):
    """Set KEY=value for each pair. Keeps other lines; drops duplicate KEY lines."""
    if not os.path.isfile(path):
        print(f"[entrypoint-nonroot] sync: {path} missing; skipping", file=sys.stderr)
        return
    out, seen = [], set()
    for line in open(path).read().splitlines():
        m = re.match(r"^#?\s*([A-Z0-9_]+)=", line)
        if m and m.group(1) in pairs:
            k = m.group(1)
            if k in seen:
                continue
            seen.add(k)
            out.append(f"{k}={pairs[k]}")
        else:
            out.append(line)
    for k, v in pairs.items():
        if k not in seen:
            out.append(f"{k}={v}")
            seen.add(k)
    tmp = path + ".tmp"
    open(tmp, "w").write("\n".join(out) + "\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
    print(f"[entrypoint-nonroot] sync: {path}: wrote {len(pairs)} key(s)", file=sys.stderr)


def own_pairs(name):
    prefix = "PROFILE_" + name.upper().replace("-", "_") + "_"
    return {k[len(prefix):]: v for k, v in injected.items() if k.startswith(prefix)}


print(f"[entrypoint-nonroot] sync: {len(injected)} injected key(s) found", file=sys.stderr)

# 1. Main profile: shared keys, then PROFILE_DEFAULT_* overrides.
write_env(os.path.join(home, ".env"), {**shared, **own_pairs("default")})

# 2. Every discovered profile: shared keys, then its own PROFILE_<NAME>_* overrides.
profiles_dir = os.path.join(home, "profiles")
if os.path.isdir(profiles_dir):
    for name in sorted(os.listdir(profiles_dir)):
        env_path = os.path.join(profiles_dir, name, ".env")
        if os.path.isfile(env_path):
            write_env(env_path, {**shared, **own_pairs(name)})
PY
}

sync_env_placeholders
exec /usr/local/bin/entrypoint.nonroot.base.sh "$@"
