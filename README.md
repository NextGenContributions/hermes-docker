# hermes-docker

This compose setup builds a custom `hermes-agent` image from the local `Dockerfile` rather than using a published image directly.

## Why this custom image exists

The local Dockerfile is used to install additional dependencies and package extensions required by your Hermes deployment.

This custom image:

- builds from the upstream `nousresearch/hermes-agent` base image
- installs browser, PowerPoint, and document-processing libraries

Use this custom image when your Hermes setup requires the extra packages and runtime configuration that are not included in the upstream base image.

## Published image (multi-arch)

Every push to `main` builds the image for **`linux/amd64` and `linux/arm64`** on
native GitHub runners and publishes a single multi-arch manifest list to GitHub
Packages:

```bash
docker pull ghcr.io/nextgencontributions/hermes-docker:latest
```

The build logic lives in the shared reusable workflow
[`docker-multiarch-template`](https://github.com/NextGenContributions/docker-multiarch-template):
[`.github/workflows/docker-publish.yml`](.github/workflows/docker-publish.yml) in this
repository only supplies the inputs (platforms, tag rules, smoke test). Each
platform is built and smoke-tested on its own architecture, then the manifest is
assembled from the per-platform digests, so nothing is emulated and a broken
architecture cannot take down the other.

Build steps must therefore be architecture-agnostic: use BuildKit's
`$TARGETARCH` instead of hardcoding a suffix (as the `uv` symlink setup does),
and pin base images that publish both architectures.

## Non-root flavor (`Dockerfile.nonroot`)

The default image starts as **root** so s6-overlay can chown the data volume,
remap UIDs and then drop to `hermes`. Sandbox runtimes that hand the workload an
unprivileged UID (OpenShell, `docker run --user`, Fly Machines) cannot perform
that bootstrap, so this repository also publishes a non-root flavor built from
[`Dockerfile.nonroot`](Dockerfile.nonroot):

```bash
docker pull ghcr.io/nextgencontributions/hermes-docker:nonroot          # alias for the default branch
docker pull ghcr.io/nextgencontributions/hermes-docker:sha-abc1234-nonroot
```

It derives from the root image (same tools, same Hermes version) and changes
only what root was needed for:

- `USER hermes` (uid/gid `10000`) from the first instruction at runtime.
- Every writable path (`/opt/data`, XDG cache/config/state/runtime)
  is created and owned at **build** time instead of at boot.
- [`entrypoint.nonroot.sh`](entrypoint.nonroot.sh) runs the base image's stage2
  bootstrap (config seeding, bundled skills sync), exports
  `AGENT_BROWSER_EXECUTABLE_PATH`, and execs [`s6-supervisor.sh`](s6-supervisor.sh)
  (`/usr/local/bin/s6-supervisor`) with `/opt/hermes/docker/main-wrapper.sh "$@"`
  as the foreground workload (`MAIN_CMD`).
- Build-time shims replace `/command/with-contenv` (`exec "$@"`) and
  `s6-setuidgid` (no-op when target UID matches current UID, error otherwise),
  so existing `s6-rc.d` service scripts run unmodified as non-root.

### Non-root supervisor (`s6-supervisor`)

Instead of s6-overlay `/init`, `s6-supervisor` reads the `s6-rc.d` tree directly:

- **What it reads**: expands the bundles in `S6_SUPERVISOR_BUNDLES` (`user user2` by
  default) in dependency order, runs `oneshot` services synchronously, then starts
  `longrun` services in their own process groups and restarts them with exponential
  backoff (honouring `finish` scripts and s6's exit-code `125` permanent-stop rule).
- **What it skips**: skips services listed in `S6_SUPERVISOR_SKIP` (default:
  `main-hermes`, which is a `sleep infinity` placeholder in s6-overlay). If the
  container command is `dashboard`, `entrypoint.nonroot.sh` also adds `dashboard`
  to `S6_SUPERVISOR_SKIP` so two copies do not collide on port `9119`.
- **No init required**: `s6-supervisor` needs no privileges, writes nothing under
  `/run/s6`, does not chown or `setuid`, and makes no PID-1 assumptions — it works
  when the runtime owns PID 1 (`docker --init`, tini, a sandbox's own init) and when
  it is PID 1 itself. That is the difference from s6-overlay, whose `/init` must be
  PID 1 and root.
- **Shutdown behaviour**: when `MAIN_CMD` exits or `SIGTERM`/`SIGINT` arrives,
  `s6-supervisor` forwards the signal to `MAIN_CMD` if still running, stops all
  active services in reverse dependency order (`SIGTERM`, grace period, `SIGKILL`
  fallback, then `finish` / `down`), and exits with `MAIN_CMD`'s exit code (or
  `143`/`130` on signal).

| Variable | Default | Purpose |
| --- | --- | --- |
| `S6_RC_DIR` | `/etc/s6-overlay/s6-rc.d` | Root of the `s6-rc.d` definition tree |
| `S6_SUPERVISOR_BUNDLES` | `user user2` | Ordered space/comma-separated bundles to start |
| `S6_SUPERVISOR_SKIP` | `main-hermes` | Space/comma-separated service names to skip |
| `S6_SUPERVISOR_STOP_GRACE` | `5` | Seconds after `SIGTERM` before `SIGKILL` (unless `timeout-kill` is set) |
| `S6_SUPERVISOR_FINISH_TIMEOUT` | `5` | Seconds for `finish` scripts when `timeout-finish` is absent (`0` = none) |
| `S6_SUPERVISOR_RESTART_DELAY` | `1` | Initial restart delay in seconds |
| `S6_SUPERVISOR_RESTART_MAX_DELAY` | `30` | Maximum exponential backoff delay in seconds |
| `S6_SUPERVISOR_MAX_CRASHES` | `5` | Consecutive rapid crashes before stopping restarts |
| `S6_SUPERVISOR_CRASH_WINDOW` | `60` | Uptime in seconds after which the crash counter resets |
| `S6_SUPERVISOR_LOG_PREFIX` | `[supervisor]` | Prefix for lifecycle logs (written to `stderr`) |

Behaviour differences to be aware of:

- `docker run --user <arbitrary uid>` is still rejected by the base wrapper; the
  baked `hermes` UID (`10000`) is the supported identity.
- `MAIN_CMD` itself is not restarted on exit; its exit code becomes the container's
  exit code.
- The dashboard refuses non-loopback binds without an auth provider, so expose
  it deliberately (loopback plus your own proxy, or set an auth provider).

## Leafwiki service

This image ships [Leafwiki](https://github.com/perber/leafwiki) as optional supervised s6-overlay longrun services. Leafwiki provides a Markdown wiki editor/viewer that's compatible with the wiki that Hermes generates.

- Leafwiki is **only enabled when `LEAFWIKI_DATA_DIR` is set**. If the variable is unset, both the `leafwiki` and `leafwiki-resync` services are disabled.
- The `leafwiki` service runs `/usr/local/bin/leafwiki` as the `hermes` user.
- The `leafwiki-resync` service sends `SIGHUP` to the running `leafwiki` process at the interval configured by `LEAFWIKI_RESYNC_FREQ`. Leafwiki uses this signal to rescan its data directory for Markdown files that were changed outside the wiki UI, so external edits are picked up without restarting the service.
- `LEAFWIKI_DATA_DIR` sets the leafwiki data directory (for example `/opt/data/leafwiki`).

## Persistent data and the custom entrypoint

Hermes performs a lot of read/write activity in its home folder. At times, it can generate a great amount of bloat during its operation. In cloud environments that use network-backed storage such as **Amazon EFS**, this can become expensive because every I/O operation is charged and adds latency.

To reduce that cost, this image uses [`rclone`](https://rclone.org/) inside a custom [`entrypoint.sh`](entrypoint.sh). Important persistent files and folders can either be copied between the network volume and the container's fast local disk, or symlinked directly to the network volume. Synced targets are cached locally while Hermes runs; a background job copies them back to the network volume, and a final copy runs on SIGTERM. Linked targets are read and written straight on the network volume and are not synced by the background job. Volatile, non-critical data never leaves the local disk and is discarded with the container.

### Environment variables

| Variable | Required | Description |
| --- | --- | --- |
| `PERSISTENT_DATA_HOME` | Yes | Root directory on the host (or network volume) where persistent data lives, e.g. `/efs/hermes-data`. |
| `PERSISTENT_TARGETS_SYNC` | No* | Comma-separated list of files and/or folders inside `/opt/data` that should be kept in `$PERSISTENT_DATA_HOME`. Append `/` to a name to treat it as a directory. Entries may also specify a custom sync interval using the format `(target \| freq)`, e.g. `(wiki/ \| 60)`. `freq` follows the same format as `PERSISTENT_TARGETS_SYNC_FREQ` and overrides the default for that target. Spaces around the target, `\|`, and frequency are allowed. |
| `PERSISTENT_TARGETS_SYNC_EXCLUSIONS` | No | Comma-separated list of paths or patterns inside `/opt/data` that should be skipped when syncing directory targets from `PERSISTENT_TARGETS_SYNC`. Paths are translated to be relative to each directory target before being passed to rclone as `--exclude` filters. Append `/` to directory exclusions to exclude them recursively. |
| `PERSISTENT_TARGETS_SYNC_FREQ` | No | Default interval between background syncs from local disk back to `$PERSISTENT_DATA_HOME`. Plain seconds or a suffix of `s`, `m`, `h`, `d`. Defaults to `3600` (1 hour). |
| `PERSISTENT_TARGETS_LINK` | No* | Comma-separated list of files and/or folders inside `/opt/data` that should be **symlinked** directly into `$PERSISTENT_DATA_HOME`. Append `/` to a name to treat it as a directory. Linked targets are not copied by rclone and are not synced by the background service; Hermes reads and writes them straight on the network volume. |
| `ADDITIONAL_PROFILES` | No | Comma-separated list of extra Hermes profile names. For each profile `<name>`, targets are also synced or symlinked between `$PERSISTENT_DATA_HOME/profiles/<name>` and `/opt/data/profiles/<name>`. |
| `LEAFWIKI_DATA_DIR` | No | Path to the leafwiki data directory (for example `/opt/data/leafwiki`). When set, leafwiki and leafwiki-resync are started. When unset, both services stay disabled. |
| `LEAFWIKI_RESYNC_FREQ` | No | Interval at which the `leafwiki-resync` service sends `SIGHUP` to leafwiki so it rescans for Markdown files changed outside the wiki UI. Plain seconds or a suffix of `s`, `m`, `h`, `d`. Defaults to `3600` (1 hour). |
| `RCLONE_TRANSFERS` | No | Number of file transfers to run in parallel. Passed to rclone as `--transfers`. Defaults to `32`. |
| `RCLONE_CHECKERS` | No | Number of checkers to run in parallel. Passed to rclone as `--checkers`. Defaults to `64`. |

*At least one of `PERSISTENT_TARGETS_SYNC` or `PERSISTENT_TARGETS_LINK` must be set for the wrapper to do anything with persistent data.


### Permissions

- **Do not** set `USER hermes` in the Dockerfile and **do not** start the container with `--user`. The Hermes base image is designed to start as root and drop to the `hermes` user internally.
- The wrapper runs **as root** so it can configure rclone, create directories, and `chown` the synced data to the user the Hermes runtime will run as.
- If you remap the `hermes` user with `HERMES_UID`/`HERMES_GID` (or the `PUID`/`PGID` aliases), the wrapper uses the same UID/GID for the persistent volume so ownership stays consistent.
- On EFS and similar network filesystems, the container root must be allowed to create directories and change ownership. If your filesystem is configured with root squashing, either disable it for the mount or set the directory owner on the host to the expected UID/GID before starting the container.

### How it works

At startup the entrypoint reads `PERSISTENT_DATA_HOME`, `PERSISTENT_TARGETS_SYNC`, `PERSISTENT_TARGETS_SYNC_EXCLUSIONS`, `PERSISTENT_TARGETS_LINK`, and `PERSISTENT_TARGETS_SYNC_FREQ`. It then prepares persistent data in two independent ways: **link** targets are symlinked straight to the network volume, and **sync** targets are copied between the network volume and the container's local disk.

If a target is listed in both variables, the link takes precedence and rclone ignores it.

#### Persistent link (`PERSISTENT_TARGETS_LINK`)

These targets are symlinked from `$PERSISTENT_DATA_HOME` into `/opt/data` before Hermes starts.

- A trailing `/` means the target is a directory.
- Source files that do not exist yet get an empty placeholder on the persistent volume so the symlink is not dangling.
- When the target ends with `.db`, any SQLite companion files (`.db-shm` and `.db-wal`) created at runtime are written next to the **real** database on the persistent volume.
- The same targets are linked for each profile in `ADDITIONAL_PROFILES` to `/opt/data/profiles/<profile>`.
- Hermes reads and writes these targets directly on the network volume. They are not copied by the background service.

#### Persistent sync (`PERSISTENT_TARGETS_SYNC`)

The entrypoint configures an rclone `persistent:` alias remote that points to `$PERSISTENT_DATA_HOME`, then copies the remaining sync targets from the persistent volume to `/opt/data` before Hermes starts.

- A trailing `/` means the target is a directory.
- When the target ends with `.db`, the SQLite companion files (`.db-shm` and `.db-wal`) are synced as well.
- The same targets are synced for each profile in `ADDITIONAL_PROFILES` to `/opt/data/profiles/<profile>`.
- Hermes runs with these files on local disk, so runtime I/O for them is local.

##### Sync exclusions (`PERSISTENT_TARGETS_SYNC_EXCLUSIONS`)

Directory targets listed in `PERSISTENT_TARGETS_SYNC` can be partially excluded via `PERSISTENT_TARGETS_SYNC_EXCLUSIONS`.

- Each exclusion is interpreted as a path relative to `/opt/data`. For example, with `PERSISTENT_TARGETS_SYNC: "logs/"` and `PERSISTENT_TARGETS_SYNC_EXCLUSIONS: "logs/temp/"`, the `logs/temp/` directory is skipped during sync.
- Exclusions are translated to be target-relative before being passed to rclone as `--exclude` filters, so each directory target only receives the filters that apply to it.
- Patterns that do not start with a target name are treated as target-relative filters (for example `*.tmp` excludes temporary files inside every synced directory).
- Directory exclusions should end with `/` so rclone recursively excludes the directory and its contents.
- Exclusions only apply to directory sync targets; file targets are synced as a single path and cannot be partially excluded.
- The same exclusions are applied to each profile in `ADDITIONAL_PROFILES`.

#### Background sync and shutdown

After the startup setup, the original Hermes entrypoint `/opt/hermes/docker/entrypoint-dispatch.sh` starts.

- A background service schedules each sync target independently and copies it from `/opt/data` back to `persistent:` when its own interval elapses. Targets without a custom interval use `PERSISTENT_TARGETS_SYNC_FREQ`.
- Link targets are never synced by this service.
- When the container receives `SIGTERM`, the background service stops and one final sync to `persistent:` runs before exit. The service has unlimited finish timeout and `docker-compose.yml` uses a longer `stop_grace_period` so the final upload is not killed before it completes.
- Checksum/hash comparisons are not used because they are expensive over network storage such as EFS; rclone compares by size and modification time instead.

### Example

```yaml
services:
  hermes:
    build: .
    environment:
      PERSISTENT_DATA_HOME: /opt/data/efs
      PERSISTENT_TARGETS_SYNC: "config.yaml,(state.db| 5m),logs/,(memories/| 10m)"
      PERSISTENT_TARGETS_SYNC_EXCLUSIONS: "logs/temp/,memories/cache/*.tmp"
      PERSISTENT_TARGETS_LINK: "SOUL.md, projects.db, wiki/"
      ADDITIONAL_PROFILES: "work,home"
      PERSISTENT_TARGETS_SYNC_FREQ: 1h
    volumes:
      - hermes-network-storage:/opt/data/efs
```

In this example:

- `SOUL.md`, `projects.db`, and `wiki/` are symlinked straight to the network disk. They are read and written directly on `$PERSISTENT_DATA_HOME` and are not handled by the background sync service.
- `config.yaml` and `logs/` are copied from the network disk to `/opt/data` at startup and synced back every hour. `logs/temp/` is excluded from the `logs/` sync.
- `state.db` (plus `state.db-shm` and `state.db-wal`) is synced back every 5 minutes.
- `memories/` is copied from the network disk to `/opt/data` as a directory at startup and synced back every 10 minutes. `memories/cache/*.tmp` is excluded from the `memories/` sync.
- The same targets are also synced or linked for the `work` and `home` profiles under `/opt/data/profiles/work` and `/opt/data/profiles/home`.
- All other Hermes read/write traffic uses the container's local disk.

## OpenShell variant: `Dockerfile.nonroot-openshell`

For running the image under OpenShell (credential-injecting sandbox proxy). Built on the nonroot image, adds two changes:

- Copilot validator accepts OpenShell placeholders (`openshell:resolve:env:<KEY>`). Build fails if the upstream anchor changes.
- Entrypoint re-syncs provider placeholders into `$HERMES_HOME/.env` before dashboard and gateway start.

Entrypoint, Cmd, user, and workdir match the nonroot image.

```bash
docker build -f Dockerfile.nonroot-openshell -t ghcr.io/nextgencontributions/hermes-docker:nonroot-openshell .
```

Check: `validate_copilot_token('openshell:resolve:env:X')` → `(True, 'OK')`; `validate_copilot_token('xyz_bad')` → `False`.
