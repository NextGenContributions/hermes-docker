#!/usr/bin/env python3
"""Re-sync OpenShell provider handles into Hermes env files.

OpenShell does not give a sandbox real credentials. It injects *handles*
(`openshell:resolve:env:<KEY>`) into the workload's environment and resolves
them to real values at egress, in its proxy. Handles are minted per sandbox
create, and Hermes reads `.env` with override=True, so a stale handle (or a
missing line) in the volume's `.env` beats the live environment.

This restores the legacy (`legacy` branch, entrypoint.nonroot-openshell.sh)
routing, unchanged:

  <KEY>                  -> $HERMES_HOME/.env and every
                            $HERMES_HOME/profiles/<name>/.env (shared secrets:
                            OpenRouter, Firecrawl, Brave, ...)
  PROFILE_<NAME>_<KEY>   -> profiles/<name>/.env only, as <KEY>, overriding
                            the shared value (per-profile secrets, e.g. the
                            Slack bot/app tokens for that profile's app;
                            NAME uppercased, '-' -> '_')
  PROFILE_DEFAULT_<KEY> -> main .env only, overriding the shared value

Discovery is runtime-based: every env var whose value starts with
`openshell:resolve:env:` is injected. No key names are hard-coded.
Idempotent: keys are replaced in place, duplicates collapsed, other lines
preserved, mode 0600 kept, missing .env files skipped.
"""

import os
import re
import sys

PLACEHOLDER = "openshell:resolve:env:"


def write_env(path: str, pairs: dict[str, str]) -> None:
    if not os.path.isfile(path):
        print(f"[hermes-sync-env] sync: {path} missing; skipping", file=sys.stderr)
        return
    out, seen = [], set()
    for line in open(path).read().splitlines():
        m = re.match(r"^#?\s*([A-Z0-9_]+)=", line)
        if m and m.group(1) in pairs:
            key = m.group(1)
            if key in seen:
                continue
            seen.add(key)
            out.append(f"{key}={pairs[key]}")
        else:
            out.append(line)
    for key, value in pairs.items():
        if key not in seen:
            out.append(f"{key}={value}")
    tmp = path + ".tmp"
    with open(tmp, "w") as fh:
        fh.write("\n".join(out) + "\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
    print(f"[hermes-sync-env] sync: {path}: wrote {len(pairs)} key(s)", file=sys.stderr)


def main() -> int:
    home = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("HERMES_HOME") or "/home/hermes/.hermes"
    injected = {k: v for k, v in os.environ.items() if v.startswith(PLACEHOLDER)}
    if not injected:
        print("[hermes-sync-env] sync: no injected keys found", file=sys.stderr)
        return 0

    shared = {k: v for k, v in injected.items() if not k.startswith("PROFILE_")}

    def own_pairs(name: str) -> dict[str, str]:
        prefix = "PROFILE_" + name.upper().replace("-", "_") + "_"
        return {k[len(prefix):]: v for k, v in injected.items() if k.startswith(prefix)}

    print(f"[hermes-sync-env] sync: {len(injected)} injected key(s) found", file=sys.stderr)

    # 1. Main profile: shared keys, then PROFILE_DEFAULT_* overrides.
    write_env(os.path.join(home, ".env"), {**shared, **own_pairs("default")})

    # 2. Every discovered profile: shared keys, then its own overrides.
    profiles_dir = os.path.join(home, "profiles")
    if os.path.isdir(profiles_dir):
        for name in sorted(os.listdir(profiles_dir)):
            env_path = os.path.join(profiles_dir, name, ".env")
            if os.path.isfile(env_path):
                write_env(env_path, {**shared, **own_pairs(name)})
    return 0


if __name__ == "__main__":
    sys.exit(main())
