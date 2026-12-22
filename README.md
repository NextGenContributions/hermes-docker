# hermes-docker

An Amazon Linux 2023 image that installs [Hermes Agent](https://hermes-agent.nousresearch.com/docs/getting-started/installation) at runtime into a persistent `/home/hermes` volume. The image contains no Hermes source code.

## Quick start

```bash
cp .env.example .env
chmod 600 .env
# Configure a provider and any desired workload credentials in .env.
docker compose up -d
docker compose logs -f bootstrap
```

Compose runs a one-shot `bootstrap` followed by separate `gateway`, `dashboard`, `leafwiki` and `resync` containers. Workloads run as UID 1000 without privileged containers; Compose or an external supervisor restarts failed processes. Do not scale `gateway` beyond one replica: all workloads share the same state. `docker compose down` preserves the volume; **`docker compose down -v` deletes it**.

Ports bind to loopback by default: gateway webapp 9120, optional API 8642, deprecated dashboard 9119, and Leafwiki 9000. The dashboard stays stopped unless an authentication provider is configured. Leafwiki is enabled by default; set `LEAFWIKI_DATA_DIR=` to disable it and resync. See `.env.example` for credentials and settings. If exposing services remotely, use authentication and TLS via a VPN or reverse proxy.

## Entrypoint

`/usr/local/bin/container-entrypoint.sh` accepts:

| Command | Behavior |
| --- | --- |
| `bootstrap` | Install Hermes and its webapp into the volume; writes `.hermes/.bootstrap-done` after completion. |
| `gateway` | Run the gateway in the foreground. |
| `dashboard` | Run the dashboard if authentication is configured. |
| `leafwiki` | Run Leafwiki unless disabled. |
| `resync` | Periodically request a Leafwiki rescan; `LEAFWIKI_RESYNC_FREQ` defaults to `1h`. |
| `env` | Print the container environment bridge. |

With no command, the entrypoint reports its intent on stderr, runs `bootstrap` if the marker is absent, then starts `gateway`. Root invocations prepare `/home/hermes` and drop to UID 1000 before starting a workload. The environment bridge is `/run/hermes-container.env` when writable, otherwise `~/.hermes/.container-env` with mode 0600. Protect the volume and bridge: they can contain credentials.

For an external supervisor:

```bash
docker run --rm --init -v hermes-home:/home/hermes IMAGE bootstrap
docker run --rm --init -v hermes-home:/home/hermes IMAGE gateway
```

## Storage and updates

The shared volume contains Hermes configuration, sessions, skills, checkout, tools, and the bootstrap marker. Back it up before upgrades; existing bind-mount contents must be readable by UID 1000. Update the agent separately using `docker compose exec -u hermes gateway /home/hermes/.local/bin/hermes update`. Update image tools and OS packages with `docker compose pull && docker compose up -d`.

The image includes `gh`, `aws`, `copilot`, `agy`, `oci`, `openshell`, `vim`, `soffice`, `pdftotext`, and `leafwiki`. The OpenShell CLI uses a wrapper at `/usr/local/bin/openshell` and the binary at `/usr/local/libexec/openshell/openshell`. AWS CLI lives under `/opt/aws-cli` (symlinked from `/usr/local/bin/aws`) and Oracle CLI in the `/opt/oci-cli` venv (symlinked from `/usr/local/bin/oci`); `openshell-fleet` policies list both the symlink and real binary paths.

## Releases

Versions follow SemVer. **Patch** releases are weekly automated security refreshes, even if there are no other commits. **Minor** releases are manually triggered for important component upgrades such as OpenShell CLI, Leafwiki, the Office bundle, or a base-image jump. **Major** is reserved; none is planned.

Run `scripts/bump-version.sh patch|minor|major` on a clean branch that is not behind its upstream to create a local release commit and annotated tag. The release workflow schedules patch releases on Sundays at 01:17 UTC and supports manual bumps. Published images are scanned by the shared security workflow; `SLACK_WEBHOOK_URL` is optional.
