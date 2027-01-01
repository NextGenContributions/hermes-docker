# Changelog

## [1.0.3] - 2026-12-27

### Changed

- docs: sync Policy Advisor guide (always allow_encoded_slash:true; fleet base policy-wide)
- image: bake Policy Advisor guide at /etc/openshell/skills (0.1.12 injection not visible in sandboxes)
- Merge pull request #16 from NextGenContributions/feat/cloud-clis
- feat: add AWS, Copilot, Antigravity and Oracle CLIs


## [Unreleased]

### Added

- Weekly tool-version bumper (`scripts/bump-versions.py` + `.github/workflows/weekly-bump.yml`, Saturday 18:00 UTC before the Sunday release slot): Docker digest pins, GitHub-release sha256 pins (gh, copilot, cloudflared, cf-terraforming), aws-cli, PyPI (oci-cli), npm (cf, wrangler) and Node.js; agy, OpenShell and LibreOffice stay manual.
- Cloudflare CLI toolset: `cf` 1.4.0 and `wrangler` 4.177.0 (npm, on a dedicated Node 24.24.0 at `/opt/cloudflare/bin/node`), `cloudflared` 2026.12.2 and `cf-terraforming` 0.33.0 — all pin-verified. See `openshell-fleet` for the matching `cloudflare_cli` egress policy and `cloudflare` provider profile.
- AWS CLI v2 2.44.6, GitHub Copilot CLI 1.0.124, Antigravity CLI (agy) 1.5.29 and Oracle Cloud CLI (oci) 3.99.0, all pinned and checksum-verified, matching the tool set in `agent-dev-image` (which already carried copilot/agy and now also gains gh/aws/oci).

## [1.0.2] - 2026-12-20

### Changed

- Merge pull request #15 from NextGenContributions/feat/env-sync-supervisor
- feat(entrypoint): restore profile env sync and add service supervisor
- chore: drop blogwatcher-cli from the image


## [1.0.1] - 2026-12-13

### Changed

- Pin verified scan notification release
- Use reusable scan policy and alerts
- Refresh package cache for every release


All notable changes to this project are documented in this file. The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and versions follow [Semantic Versioning](https://semver.org/).

## [1.0.0] - 2026-12-11

### Changed

- Run workloads under an external supervisor and remove the single-container service-manager flavor.
- Add automated image security scans and software and cryptography bills of materials.
