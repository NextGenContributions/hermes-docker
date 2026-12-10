# hermes-docker

A thin Amazon Linux 2023 Docker image that installs [Hermes Agent](https://hermes-agent.nousresearch.com/docs/getting-started/installation) on first start into a persistent `/home/hermes` volume, using the official source installer instead of baking Hermes code into the image.

By default (`docker-compose.yml`), it runs in **supervised mode**: one unprivileged UID `1000` container per workload (`bootstrap`, `gateway`, `dashboard`, `leafwiki`, `resync`) with no `systemd` and no `privileged: true`. A single-container `systemd` PID 1 setup is kept as a documented alternative in `docker-compose.systemd.yml`.

## Quick start

Copy the example environment file, add your LLM provider key (and a dashboard auth token if you want the deprecated standalone dashboard), and start the stack:

```bash
cp .env.example .env
chmod 600 .env
# Edit .env and set at least one LLM provider key (e.g. OPENAI_API_KEY)
docker compose up -d
```

On a fresh volume, the one-shot `bootstrap` container takes roughly 4 minutes while the official installer downloads pinned Python 3.14, Node, pnpm, ripgrep, ffmpeg, and default plugins into `/home/hermes`. Once `bootstrap` exits `0`, Compose starts the four long-running containers (`gateway`, `dashboard`, `leafwiki`, `resync`). Watch progress and individual service logs with:

```bash
docker compose logs -f bootstrap
docker compose logs -f gateway
docker compose logs -f dashboard
docker compose logs -f leafwiki
docker compose logs -f resync
```

`docker compose down` stops and removes the containers while keeping the `hermes-home` volume intact. `docker compose down -v` deletes `hermes-home` and permanently destroys all Hermes code, config, keys, memories, and sessions.

> **Do not scale `gateway` beyond 1 replica.** All services share the single `hermes-home` volume; running multiple `gateway` containers against the same state directory will conflict.

When `Bootstrap complete` appears, check the services and open the endpoints bound to `127.0.0.1`:

| Endpoint | URL | Auth required | Notes |
| --- | --- | --- | --- |
| Gateway Webapp | `http://127.0.0.1:9120` | Yes (non-loopback) | Replacement for the standalone dashboard |
| Standalone Dashboard | `http://127.0.0.1:9119` | Yes (see `.env.example`) | Deprecated; stays inactive without auth |
| OpenAI-compatible API | `http://127.0.0.1:8642` | `API_SERVER_KEY` | Disabled unless `API_SERVER_ENABLED=1` |
| Leafwiki | `http://127.0.0.1:9000` | `LEAFWIKI_ADMIN_PASSWORD` | Enabled by default (`/home/hermes/.hermes/leafwiki`); set `LEAFWIKI_DATA_DIR=` to disable |

## How it works

The container image (1.82 GB built) contains Amazon Linux 2023 minimal, `systemd`, and CLI tools—no Hermes Agent code, no `uv` virtual environments, and no `rclone` sync scripts. Everything Hermes installs lives inside a Docker named volume (`hermes-home`) mounted at `/home/hermes`.

### Which mode do I want?

| Mode | Compose file | Shape | Supervision & restarts | Privileges |
| --- | --- | --- | --- | --- |
| **Supervised (default)** | `docker-compose.yml` | 1 one-shot (`bootstrap`) + 4 workload containers (`gateway`, `dashboard`, `leafwiki`, `resync`) | Nothing inside the image restarts a dead process; the container exits and Docker Compose or an external supervisor (e.g. OpenShell) restarts it. `gateway` is `restart: unless-stopped`; the opt-in workloads are `restart: on-failure` so they stay stopped when deliberately disabled (no dashboard auth, `LEAFWIKI_DATA_DIR=`). | Unprivileged (UID `1000`, `init: true`, no `privileged: true`) |
| **Systemd PID 1 (alternative)** | `docker-compose.systemd.yml` | Single container (`hermes-agent`) | `systemd --user` with linger (`Restart=` in unit files), inspected via `journalctl --user -u ...`. | Requires `privileged: true` and `cgroup: private` |

Both compose files use `name: hermes-agent`, so switching between them reuses the same `hermes-home` volume.

### Supervised mode (default)

In supervised mode, `scripts/container-entrypoint.sh` dispatches each container's subcommand directly without `systemd`, `systemctl`, or `loginctl`. If invoked as `root`, it ensures `/home/hermes` ownership (`1000:1000`), writes the container env bridge, and drops to `hermes` (`1000:1000`) via `setpriv` before `exec`. Each long-running service sets `init: true` so `SIGTERM` is forwarded cleanly to the `exec`'d process.

**Supervisor semantics:** Nothing inside the container restarts a crashed or exited process—when a workload exits, its container exits and Compose (`restart: unless-stopped`) or OpenShell brings it back. By contrast, `docker-compose.systemd.yml` delegates process restarts to `systemd --user` unit `Restart=` policies inside a single container, and the `legacy` branch used `s6-overlay` / `s6-supervisor.sh`. Healthchecks are omitted in `docker-compose.yml` because there is no `systemd` to query and optional workloads such as `dashboard` may stay stopped when unconfigured.

### Systemd mode (`docker-compose.systemd.yml`)

Start the alternative single-container systemd setup with:

```bash
docker compose -f docker-compose.systemd.yml up -d
docker exec hermes-agent journalctl -u hermes-bootstrap -f
```

| Step | Component | What happens |
| --- | --- | --- |
| 1 | `scripts/container-entrypoint.sh` | Runs briefly as root, writes container env vars to `/run/hermes-container.env` on tmpfs, ensures `/home/hermes` ownership and linger, then `exec /usr/sbin/init`. |
| 2 | `systemd` (PID 1) | Boots the system manager, mounts tmpfs `/run` and `/tmp`, and starts `user@1000.service` because linger (keeping a user's systemd instance running without an active login) is enabled for `hermes`. |
| 3 | `systemd/10-hermes-container-env` | A user environment generator that reads `/run/hermes-container.env` so `systemd --user` units see `.env` variables without baking secrets into disk. |
| 4 | `hermes-units.service` | Runs on every boot: copies the dashboard/leafwiki units from the image into `~/.config/systemd/user/`, renders the resync timer, enables the services, restarts any service whose unit file changed. It skips the gateway unit once it exists, because upstream owns that file. |
| 5 | `hermes-bootstrap.service` | On first boot (when `/home/hermes/.hermes/.bootstrap-done` is missing), runs `install.sh --non-interactive --no-gateway-service`, calls `hermes-sync-units.sh`, and writes `.bootstrap-done`. Skipped on every later boot. |
| 6 | Enabled user units | `user@1000.service` starts the enabled user services directly on later boots. |

## Services

All Hermes workloads run as systemd user services (services managed by `systemd --user` for UID `1000`, `hermes`) defined by unit files (systemd service configuration files) under `~/.config/systemd/user/`:

| Unit | What it runs | Port | When it starts |
| --- | --- | --- | --- |
| `hermes-gateway.service` | `hermes gateway run --replace` | `9120` (webapp), `8642` (API) | Always on boot |
| `hermes-dashboard.service` | `hermes dashboard --no-open` | `9119` | On boot if loopback or auth provider is set |
| `hermes-leafwiki.service` | `/usr/local/bin/leafwiki` | `9000` | Enabled by default unless `LEAFWIKI_DATA_DIR=` is empty |
| `hermes-leafwiki-resync.timer` | Triggers `hermes-leafwiki-resync.service` (`SIGHUP`) | — | Enabled by default unless `LEAFWIKI_DATA_DIR=` is empty |

`hermes gateway install` refuses to write a user-scope systemd unit inside a container (`Refusing to install a user-scope systemd gateway service inside a container`). This repository therefore ships a seed copy of `hermes-gateway.service`; the first `hermes gateway run` rewrites it to match the installed checkout (`Updated gateway user service definition to match the current Hermes install`), and from then on upstream owns that file. `hermes-units.service` leaves it alone once it exists.

To inspect or control user services from the host, pass `-u hermes` and `XDG_RUNTIME_DIR=/run/user/1000`:

```bash
docker exec -u hermes -e XDG_RUNTIME_DIR=/run/user/1000 hermes-agent \
  systemctl --user status hermes-gateway hermes-dashboard --no-pager

docker exec -u hermes -e XDG_RUNTIME_DIR=/run/user/1000 hermes-agent \
  journalctl --user -u hermes-gateway -n 50 --no-pager

docker exec -u hermes -e XDG_RUNTIME_DIR=/run/user/1000 hermes-agent \
  systemctl --user restart hermes-gateway
```

## Supervised mode (without systemd)

For external supervisors (such as OpenShell) that own PID 1 and run each workload as its own unprivileged process without `--privileged`, `scripts/container-entrypoint.sh` dispatches subcommands directly without `systemd`, `systemctl`, or `loginctl`. If invoked as `root`, each supervised subcommand drops to `hermes` (`1000:1000`) before `exec`; running directly as `--user 1000:1000` also works.

| Command | Behaviour |
| --- | --- |
| `init` (default `CMD`) | Writes `/run/hermes-container.env`, prepares `/home/hermes` and linger, then `exec /usr/sbin/init`. |
| `bootstrap` | Runs first-boot installation into `/home/hermes` without `systemd` (no-op once `.bootstrap-done` and the `hermes` binary exist). |
| `gateway` | `exec hermes gateway run --replace` as `hermes`. |
| `dashboard` | Runs the auth guard (`hermes-dashboard-check.sh`), then `exec hermes dashboard --no-open`. |
| `leafwiki` | Runs the `LEAFWIKI_DATA_DIR` guard (`hermes-leafwiki-check.sh`), then `exec leafwiki`. |
| `resync` | Runs the foreground `SIGHUP` loop every `LEAFWIKI_RESYNC_FREQ` (stops cleanly on `SIGTERM`). |
| `env` | Prints the container environment bridge (`/run/hermes-container.env`, or `~/.hermes/.container-env` `0600` when `/run` is not writable as `hermes`). |

```bash
# 1. First-boot install into the volume (safe to re-run on every start)
docker run --rm --init -v hermes-home:/home/hermes \
  ghcr.io/nextgencontributions/hermes-docker:latest bootstrap

# 2. Run the gateway in supervised mode (no --privileged, no systemd)
docker run -d --init -v hermes-home:/home/hermes -p 9120:9120 \
  ghcr.io/nextgencontributions/hermes-docker:latest gateway
```

## The volume

`docker-compose.yml` mounts a single named volume (`hermes-home`) at `/home/hermes`. A standard Hermes source install writes across multiple directories inside `$HOME`, so keeping all of `/home/hermes` in one volume preserves both application state and systemd enablement symlinks across image upgrades:

| Path | Contents |
| --- | --- |
| `/home/hermes/.hermes` | Hermes checkout (`hermes-agent/`), `config.yaml`, `.env`, `state.db`, sessions, memories, skills, `.bootstrap-done` |
| `/home/hermes/.local` | `bin/hermes` wrapper, `uv`, and PM-managed Python/Node toolchains |
| `/home/hermes/.config` | `systemd/user/` unit files and `default.target.wants/` symlinks, `gh/` CLI config |
| `/home/hermes/.cache` | Package and download caches |

`docker compose stop` followed by `start`, and `docker compose down` followed by `up -d`, both keep `hermes-home` intact. Running `docker compose down -v` deletes `hermes-home` and permanently destroys all Hermes code, config, keys, memories, and sessions.

Back up or restore the volume using a throwaway container and `tar`:

```bash
# Backup
docker run --rm -v hermes-agent_hermes-home:/data -v "$PWD":/backup \
  public.ecr.aws/amazonlinux/amazonlinux:2023-minimal \
  tar -czf /backup/hermes-home-backup.tar.gz -C /data .

# Restore into an existing volume
docker run --rm -v hermes-agent_hermes-home:/data -v "$PWD":/backup \
  public.ecr.aws/amazonlinux/amazonlinux:2023-minimal \
  tar -xzf /backup/hermes-home-backup.tar.gz -C /data
```

If you replace `hermes-home:/home/hermes` with a host bind mount (such as `./data:/home/hermes`), Docker does not copy `/etc/skel` files on first mount and the directory may start owned by `root`. `scripts/container-entrypoint.sh` fixes `/home/hermes` top-level ownership to `1000:1000` and copies missing `.bash*` files automatically, but any pre-existing files inside a bind mount must already be readable by UID `1000`.

## Ports and auth

Every published port in `docker-compose.yml` binds to `127.0.0.1` on the host by default:

| Service | Container port | Host bind variable | Host port variable | Container port variable |
| --- | --- | --- | --- | --- |
| Standalone Dashboard | `9119` | `HERMES_DASHBOARD_BIND` | `HERMES_DASHBOARD_HOST_PORT` | `HERMES_DASHBOARD_PORT` |
| Gateway Webapp | `9120` | `HERMES_WEBAPP_BIND` | `HERMES_WEBAPP_HOST_PORT` | — (fixed in `config.yaml`) |
| API Server | `8642` | `API_SERVER_BIND` | `API_SERVER_HOST_PORT` | `API_SERVER_PORT` |
| Leafwiki | `9000` | `LEAFWIKI_BIND` | `LEAFWIKI_HOST_PORT` | `LEAFWIKI_PORT` |

`hermes dashboard` is deprecated in favor of the gateway Webapp on port `9120` and has no built-in service installer. Inside a container it must bind `0.0.0.0` to be reachable through Docker port forwarding, and Hermes refuses non-loopback binds unless an auth provider is configured (see the [webapp auth documentation](https://hermes-agent.nousresearch.com/docs/user-guide/features/webapp-auth)). `hermes-dashboard.service` uses `ExecCondition=/usr/local/bin/hermes-dashboard-check.sh` and `RestartPreventExitStatus=78` so it stays cleanly inactive instead of crash-looping when no credentials are configured. Set `HERMES_DASHBOARD_SESSION_TOKEN` or `HERMES_DASHBOARD_BASIC_AUTH_*` in `.env` to enable it.

## Leafwiki

[Leafwiki](https://github.com/perber/leafwiki) is enabled by default, storing its data at `/home/hermes/.hermes/leafwiki` inside the volume. Set `LEAFWIKI_DATA_DIR=` (explicitly empty) in `.env` or container environment to disable Leafwiki and its resync timer.

| Variable | Default | Purpose |
| --- | --- | --- |
| `LEAFWIKI_DATA_DIR` | `/home/hermes/.hermes/leafwiki` | Directory for wiki data inside the volume; set `LEAFWIKI_DATA_DIR=` (empty) to disable Leafwiki |
| `LEAFWIKI_HOST` | `0.0.0.0` | Listen address inside the container |
| `LEAFWIKI_PORT` | `9000` | Listen port inside the container |
| `LEAFWIKI_JWT_SECRET` | unset | JWT signing secret for Leafwiki auth |
| `LEAFWIKI_ADMIN_PASSWORD` | unset | Initial admin password |
| `LEAFWIKI_ALLOW_INSECURE` | unset | Set `true` when serving plain HTTP behind loopback or a local proxy |
| `LEAFWIKI_RESYNC_FREQ` | `1h` | Timer interval for `hermes-leafwiki-resync.timer` (plain seconds or systemd spans such as `30m`, `1h`, `6h`) |

When enabled, `hermes-leafwiki-resync.timer` periodically triggers `hermes-leafwiki-resync.service`, which sends `SIGHUP` to `leafwiki` so it rescans Markdown files edited outside the web UI.

## Tools in the image

| Tool | Version | Why it is there |
| --- | --- | --- |
| `gh` | `2.106.1` | [GitHub CLI](https://github.com/cli/cli/releases) for PRs, issues, and repo workflows |
| `openshell` | `0.1.12` | [OpenShell CLI](https://github.com/ai-openshell/openshell/releases) for managing OpenShell sandboxes and gateways |
| `soffice` | `26.8.3.1` | Headless [LibreOffice](https://www.documentfoundation.org/download/) (`--convert-to pdf` verified) for Office document conversion |
| `pdftotext` | `24.08.0` | `poppler-utils` for PDF text and page extraction |
| `blogwatcher-cli` | `0.2.1` | [blogwatcher-cli](https://github.com/julientant/blogwatcher-cli) for RSS/Atom feed monitoring |
| `leafwiki` | `v0.15.2` | [Leafwiki](https://github.com/perber/leafwiki) Markdown wiki server |
| `vim` | AL2023 repo | Terminal editor (`vim-enhanced`) |
| `git`, `curl`, `tar`, `gzip`, `find` | AL2023 repo | Required by the Hermes installer and agent shell tools |
| `jq`, `unzip`, `xz`, `less`, `openssh-clients`, `procps-ng`, `util-linux` | AL2023 repo | JSON processing, archive extraction, paging, SSH git, and process/user tools |
| `systemd`, `loginctl` | AL2023 repo | PID 1 service manager and user-session linger |

LibreOffice `26.8.3` from the TDF RPM bundle occupies 731 MB in `/opt`—the single largest contributor to the 1.82 GB image size. To build a smaller image without Office conversion, comment out the LibreOffice `RUN` block and the `libX*`/`cups-libs`/`fontconfig`/`freetype`/`nss`/`nspr` packages in `Dockerfile`.

## Updating

Hermes updates and base-image updates are independent:

| What you want to update | Command | What changes |
| --- | --- | --- |
| Hermes Agent, Python/Node tools, skills | `docker compose exec -u hermes -it gateway /home/hermes/.local/bin/hermes update` (or `docker exec -u hermes -it hermes-agent /home/hermes/.local/bin/hermes update` in systemd mode) | Updates `/home/hermes/.hermes/hermes-agent` and toolchains inside the volume |
| OS packages, `systemd`, `gh`, `soffice`, `leafwiki` | `docker compose pull && docker compose up -d` (or `docker compose up -d --build`) | Replaces the container image while keeping `/home/hermes` intact |

## Security notes

The default supervised setup (`docker-compose.yml`) runs without `privileged: true`: each workload drops to UID `1000` (`hermes`) before `exec`. The alternative `systemd` PID 1 setup (`docker-compose.systemd.yml`) still requires `privileged: true` because `systemd` in AL2023 needs full container privileges under Docker; a privileged container's `root` has full capabilities on the host kernel, so treat that mode's container boundary as an isolation convenience rather than a security sandbox. Published ports bind to `127.0.0.1` by default; if you expose the Webapp or API remotely, run on a dedicated host and terminate TLS over a VPN or tunnel rather than setting `*_BIND=0.0.0.0` on a public interface. See the [Hermes Docker guide](https://hermes-agent.nousresearch.com/docs/user-guide/docker) for upstream deployment notes.

## What changed from `legacy`

The previous multi-flavor, `rclone`-synced setup is preserved on branch `legacy` (`git checkout legacy` to inspect or use it).

| Area | `legacy` | Current (`main`) |
| --- | --- | --- |
| Base image | `nousresearch/hermes-agent` | `public.ecr.aws/amazonlinux/amazonlinux:2023-minimal` |
| Image flavors | 3 (`Dockerfile`, `nonroot`, `nonroot-openshell`) | 1 (`Dockerfile`) |
| Supervision | `s6-overlay` and custom `s6-supervisor.sh` | `systemd` PID 1 + `systemd --user` with linger |
| Persistence | `rclone` sync/link scripts copying to `/opt/data` | Single `/home/hermes` Docker volume |
| Python / Node packages | `uv add` and `npm install -g` baked into image | Installed and managed by Hermes in `/home/hermes` |
| LibreOffice | Debian `libreoffice-core-nogui` | TDF `26.8.3` RPM bundle in `/opt` + X11/NSS/font libs |

## What surprised us

| Symptom | Cause | Fix |
| --- | --- | --- |
| Capability-only container (`--cap-add SYS_ADMIN/SYS_TIME --security-opt seccomp=unconfined`) exited 255 with empty logs | `systemd` in AL2023 requires full container privileges under Docker | Use `privileged: true` and `cgroup: private` |
| `docker compose config` rejected `cgroupns: private` (`services.t.cgroupns false schema`) | The Compose schema names the cgroup namespace key `cgroup` | Use `cgroup: private` in `docker-compose.yml` |
| `dnf list` / `--downloadonly` failed during image build | In `amazonlinux:2023-minimal`, `dnf` is a symlink to `microdnf` | Use `microdnf install -y --setopt=install_weak_deps=0` |
| `No package matches 'libreoffice-core-nogui'` | AL2023 has no LibreOffice packages (`libreoffice-core-nogui` is Debian-only); `soffice` also died on missing `libXinerama.so.1`, `libssl3.so`, `libX11-xcb.so.1` | Install TDF `26.8.3` RPMs with `rpm -Uvh --nodeps` plus the 22 measured X11/NSS/font libs |
| `user@1000.service` failed with `status=224/PAM` on the GitHub runner (worked on Fedora with the same image) | The stock `systemd-user` PAM stack includes `system-auth`, whose `pam_unix` account check cannot read the shadow entry in the minimal image | Ship `/etc/pam.d/systemd-user` with a permit-only stack (`pam_permit` + optional `pam_systemd`); nothing in the container needs PAM to authenticate |
| `hermes gateway install` refused to run in the container | Upstream CLI blocks user-scope unit writes when it detects a container | Ship `systemd/hermes-gateway.service` and enable it directly via `systemctl --user` |
| `hermes-dashboard` crash-looped with exit `78/CONFIG` when `.env` had dummy credentials | `ExecCondition` saw non-empty placeholder vars, then `hermes dashboard` rejected the invalid hash | Add `RestartPreventExitStatus=78` and leave auth vars commented in `.env.example` |
| `network-online.target` stalled boot | Containers without a network manager often never activate `network-online.target` | Order bootstrap `After=network.target` and retry `curl` with exponential backoff |

## Troubleshooting

| Problem | Likely cause | What to do |
| --- | --- | --- |
| `bootstrap` fails or `gateway` refuses to start on first boot | Transient network failure fetching `install.sh`, Python, or plugins | Check `docker compose logs -f bootstrap` (or `docker exec hermes-agent journalctl -u hermes-bootstrap -n 100 --no-pager` in systemd mode); `bootstrap` only writes `.bootstrap-done` on success, so `docker compose up -d` retries cleanly. |
| `dashboard` restarts or `hermes-dashboard.service` is `inactive (dead)` | Expected when no auth provider is configured for `0.0.0.0` | Set `HERMES_DASHBOARD_SESSION_TOKEN` or `HERMES_DASHBOARD_BASIC_AUTH_*` in `.env`, then `docker compose up -d`. |
| Webapp answers `Hermes is unavailable — The Webapp is not built` | The official installer ships the webapp source but does not build the bundle. First-boot bootstrap now builds it; a volume created before that fix still lacks it, and `hermes-bootstrap.service` never runs again once `.bootstrap-done` exists | Build it once inside the running container: `docker exec -u hermes -e HOME=/home/hermes <container> /home/hermes/.local/bin/hermes webapp --build-only` (supervised: `hermes-agent-gateway-1`; systemd: `hermes-agent`), then reload the page |
| `systemctl --user` prints `Failed to connect to bus` | Using `systemctl` in supervised mode, or missing `XDG_RUNTIME_DIR` in systemd mode | In supervised mode there is no `systemd`—use `docker compose logs` / `docker compose restart <service>`. In `docker-compose.systemd.yml` mode, run `docker exec -u hermes -e XDG_RUNTIME_DIR=/run/user/1000 hermes-agent systemctl --user ...`. |
| `Bind for 127.0.0.1:9119 failed: port is already allocated` | Another service on the host is using `9119`, `9120`, `8642`, or `9000` | Override `HERMES_DASHBOARD_HOST_PORT`, `HERMES_WEBAPP_HOST_PORT`, `API_SERVER_HOST_PORT`, or `LEAFWIKI_HOST_PORT` in `.env`. |
| Accidentally ran `docker compose down -v` | `-v` deletes the `hermes-home` named volume | Restore from your `tar` backup (see "The volume"); otherwise `docker compose up -d` performs a fresh install. |
