# syntax=docker/dockerfile:1

# LeafWiki is built from the pinned upstream source tarball (sha256-verified)
# instead of copying the ghcr.io binary: the published v0.15.2 binary is built
# with Go 1.27.4 / x/net v0.62 and fails the HIGH/CRITICAL image scan
# (CVE-2026-97044/97048/97049/97050/97053, fixed in Go 1.27.5 / x/net v0.64),
# and ghcr.io/perber/leafwiki denies anonymous pulls anyway. Build mirrors
# upstream's Dockerfile.builder, with the Go version bumped to 1.27.5 and
# `go get golang.org/x/net@v0.64.0`. Bump = new tag + tarball sha256 below.
ARG LEAFWIKI_VERSION=0.15.2
ARG LEAFWIKI_SRC_SHA256=d548f6af405bcbe307964b0816a103b78c2ea549365e7029544bbe8748b36718

FROM node:26-alpine@sha256:5f34ae846dc28d3666d2929d94301a3cf79ca946c36f467525ee869dfb171e33 AS leafwiki-frontend
ARG LEAFWIKI_VERSION
ARG LEAFWIKI_SRC_SHA256
RUN apk add --no-cache curl ca-certificates \
    && mkdir -p /src \
    && curl -fsSL "https://github.com/perber/leafwiki/archive/refs/tags/v${LEAFWIKI_VERSION}.tar.gz" -o /tmp/lw.tar.gz \
    && echo "${LEAFWIKI_SRC_SHA256}  /tmp/lw.tar.gz" | sha256sum -c - \
    && tar xzf /tmp/lw.tar.gz -C /src --strip-components=1
WORKDIR /src/ui/leafwiki-ui
RUN npm ci --ignore-scripts \
    && VITE_API_URL=/ APP_VERSION=${LEAFWIKI_VERSION} npm run build

FROM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS leafwiki-builder
ARG LEAFWIKI_VERSION
ARG LEAFWIKI_SRC_SHA256
RUN apk add --no-cache curl ca-certificates \
    && mkdir -p /src \
    && curl -fsSL "https://github.com/perber/leafwiki/archive/refs/tags/v${LEAFWIKI_VERSION}.tar.gz" -o /tmp/lw.tar.gz \
    && echo "${LEAFWIKI_SRC_SHA256}  /tmp/lw.tar.gz" | sha256sum -c - \
    && tar xzf /tmp/lw.tar.gz -C /src --strip-components=1
WORKDIR /src
COPY --from=leafwiki-frontend /src/ui/leafwiki-ui/dist ./internal/http/dist
RUN go get golang.org/x/net@v0.64.0 \
    && go mod download \
    && CGO_ENABLED=0 go build -trimpath -tags nomsgpack \
        -ldflags="-s -w -X github.com/perber/wiki/internal/http.EmbedFrontend=true -X github.com/perber/wiki/internal/http.Environment=production -X main.Version=${LEAFWIKI_VERSION}" \
        -o /out/leafwiki ./cmd/leafwiki \
    && test -s /out/leafwiki

FROM public.ecr.aws/amazonlinux/amazonlinux:2023-minimal

ARG TARGETARCH
# bump:github-checksums repo=cli/cli tag-prefix=v checksums=gh_{ver}_checksums.txt
ARG GH_VERSION=2.108.0
# Manual bumps (no # bump: annotations on purpose): LibreOffice's per-arch
# sha256s and /opt/libreoffice26.8 path are inline in its RUN layer, and
# OPENSHELL_VERSION is fleet-critical (upgrade with openshell-fleet, not
# automatically - its per-arch sha256s are inline in the install layer).
ARG LIBREOFFICE_VERSION=26.8.3
ARG OPENSHELL_VERSION=0.1.12
# Pinned at 2.44.6 (no weekly bump annotation): aws-cli 2.44.11 bundles its own
# setuptools 70.3.0 under dist/setuptools, which trivy flags HIGH
# (CVE-2025-47273, fixed 78.1.1) and the scanner gate fails on. Bump manually
# once a release's bundle is clean (or overlay setuptools>=78.1.1 there too).
ARG AWS_CLI_VERSION=2.44.6
ARG AWS_CLI_SHA256_AMD64=b708499fae77c88d3ba061ca06ac1b0391f2a743b5f23f1f727a78dff33b5b42
ARG AWS_CLI_SHA256_ARM64=3bcfe314760883f68a7791f9bdb1db6adc6f389f7f3c7fb5c2f0320e383983e6
# bump:github-sha256 repo=github/copilot-cli tag-prefix=v asset-amd64=copilot-linux-x64.tar.gz asset-arm64=copilot-linux-arm64.tar.gz
ARG COPILOT_VERSION=1.0.129
ARG COPILOT_SHA256_AMD64=b505a3226876543e5f24a20fe00916b80ece8d349a78e7ab6d37dcb368bddf87
ARG COPILOT_SHA256_ARM64=cf54443fc1a324fa72eb1a5a94f22f622252b54bf43af7c9d8e892f155ea6701
# bump:agy
ARG AGY_VERSION=1.5.29
ARG AGY_BUILD=4984632496750592
ARG AGY_SHA512_AMD64=c1a8daa2fba8a7e03d2281c524bf48ff8f76d83d8f91b8dda24d9638b913eed3c98a83bc7b2d3e46ca285ce908bc363ac0d04332a37b53ffa24bab989f892c26
ARG AGY_SHA512_ARM64=040fbdca9f8baac95744e03d5861229745861d694ef59c5c52d24b9fc430e31f99f3a355debac8692dde8a9f260e2a85842c9611d0df4dc52cf92149b3ec1b3b
# bump:pypi package=oci-cli
ARG OCI_CLI_VERSION=3.99.1
ARG OCI_CLI_WHEEL_SHA256=3a1821bcfaf644b01a5dbac22c6bcafccaa76846059bf160bc6c6a9e40a93861
# Cloudflare CLI toolset (see "Cloudflare CLIs" layer below).
# Node is pinned by the official tarball + SHASUMS256 sha256; npm packages are
# version-pinned (registry install; transitive deps resolve from the registry).
# bump:nodejs
ARG NODE_VERSION=24.24.0
ARG NODE_SHA256_AMD64=e18f625c59096773a08eabc889e41a9b44a265478ca3ad36441b66f8216dde17
ARG NODE_SHA256_ARM64=1d72b6c0f94bed300f455af7a57c373b1b899cf6768c51176b336a200db5de31
# bump:npm package=cf arg=CF_CLI
ARG CF_CLI_VERSION=1.4.0
# bump:npm package=wrangler
ARG WRANGLER_VERSION=4.177.0
# bump:github-sha256 repo=cloudflare/cloudflared tag-prefix= asset-amd64=cloudflared-linux-amd64 asset-arm64=cloudflared-linux-arm64
ARG CLOUDFLARED_VERSION=2026.12.2
ARG CLOUDFLARED_SHA256_AMD64=758796d8fdea3c095a6899865e50a7a80b99d12d63a6e0e881ac14dcb1da51c2
ARG CLOUDFLARED_SHA256_ARM64=4dcab96c353485a9b7f3919c2762f2875560553469460c821a696b6f16e2d947
# bump:github-sha256 repo=cloudflare/cf-terraforming tag-prefix=v asset-amd64=cf-terraforming_{ver}_linux_amd64.tar.gz asset-arm64=cf-terraforming_{ver}_linux_arm64.tar.gz
ARG CF_TERRAFORMING_VERSION=0.33.0
ARG CF_TERRAFORMING_SHA256_AMD64=9bd1ce1766e5d05477deb26fd67adca1bbef9d6261df015fd618c42d98927d65
ARG CF_TERRAFORMING_SHA256_ARM64=9942f15b6581fbddac6ff959986b96cb2755bf5a133da2f4107e63c6c12263b6

SHELL ["/bin/bash", "-euo", "pipefail", "-c"]

# Install CLI tools, installer prerequisites,
# and the shared libraries required by headless LibreOffice.
RUN microdnf install -y --setopt=install_weak_deps=0 \
        shadow-utils \
        vim-enhanced \
        poppler-utils \
        git \
        tar \
        gzip \
        findutils \
        ca-certificates \
        libatomic \
        util-linux \
        procps-ng \
        python3 \
        python3-pip \
        python3.11 \
        python3.11-pip \
        unzip \
        xz \
        which \
        jq \
        less \
        openssh-clients \
        libXinerama \
        libX11 \
        libXext \
        libXrender \
        libSM \
        libICE \
        libXt \
        libXrandr \
        libXcursor \
        libXfixes \
        libXi \
        libX11-xcb \
        libxcb \
        libxkbcommon \
        libxkbcommon-x11 \
        cups-libs \
        fontconfig \
        freetype \
        dbus-libs \
        nss \
        nspr && \
    microdnf clean all && \
    rm -rf /var/cache/dnf /var/cache/yum

# Install GitHub CLI from official release tarball (arch-aware via TARGETARCH).
RUN tmpdir="$(mktemp -d)" && \
    curl -fsSL "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${TARGETARCH}.tar.gz" \
        -o "${tmpdir}/gh.tar.gz" && \
    curl -fsSL "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_checksums.txt" \
        -o "${tmpdir}/checksums.txt" && \
    (cd "$tmpdir" && grep "gh_${GH_VERSION}_linux_${TARGETARCH}.tar.gz" checksums.txt | sed "s/gh_${GH_VERSION}_linux_${TARGETARCH}.tar.gz/gh.tar.gz/" | sha256sum -c -) && \
    tar -xzf "${tmpdir}/gh.tar.gz" -C "$tmpdir" --strip-components=2 "gh_${GH_VERSION}_linux_${TARGETARCH}/bin/gh" && \
    install -m 0755 "${tmpdir}/gh" /usr/local/bin/gh && \
    rm -rf "$tmpdir"

# Install AWS CLI v2 from the versioned official zip (arch-aware, sha256-pinned).
# The installer lays down /opt/aws-cli/v2/<ver>/ and symlinks /usr/local/bin/aws;
# openshell-fleet policy binaries must list both the symlink path and the real
# dist binary (identity follows the executed image).
RUN case "$TARGETARCH" in \
        amd64) aws_arch="x86_64"; sha="${AWS_CLI_SHA256_AMD64}" ;; \
        arm64) aws_arch="aarch64"; sha="${AWS_CLI_SHA256_ARM64}" ;; \
        *) echo "Unsupported TARGETARCH: $TARGETARCH" >&2; exit 1 ;; \
    esac && \
    tmpdir="$(mktemp -d)" && \
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${aws_arch}-${AWS_CLI_VERSION}.zip" \
        -o "${tmpdir}/awscliv2.zip" && \
    echo "${sha}  ${tmpdir}/awscliv2.zip" | sha256sum -c - && \
    unzip -q "${tmpdir}/awscliv2.zip" -d "${tmpdir}" && \
    "${tmpdir}/aws/install" -i /opt/aws-cli -b /usr/local/bin && \
    aws --version | grep -qF "aws-cli/${AWS_CLI_VERSION}" && \
    rm -rf "${tmpdir}"

# Install GitHub Copilot CLI (pinned, sha256-verified).
# Same pins as NextGenContributions/agent-dev-image so both sandbox images
# carry the same agent CLIs. No harness wrapper here: inside hermes-main the
# credentials arrive through Hermes providers, not /run/agent-secrets.
RUN case "${TARGETARCH}" in \
        amd64) arch="x64"; sha="${COPILOT_SHA256_AMD64}" ;; \
        arm64) arch="arm64"; sha="${COPILOT_SHA256_ARM64}" ;; \
        *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac && \
    tmpdir="$(mktemp -d)" && \
    curl -fsSL "https://github.com/github/copilot-cli/releases/download/v${COPILOT_VERSION}/copilot-linux-${arch}.tar.gz" \
        -o "${tmpdir}/copilot.tar.gz" && \
    echo "${sha}  ${tmpdir}/copilot.tar.gz" | sha256sum -c - && \
    tar -xzf "${tmpdir}/copilot.tar.gz" -C "${tmpdir}" copilot && \
    install -m 0755 "${tmpdir}/copilot" /usr/local/bin/copilot && \
    copilot --version | grep -qF "${COPILOT_VERSION}" && \
    rm -rf "${tmpdir}"

# Install Antigravity CLI (agy) (pinned, sha512-verified, named agy on disk).
RUN case "${TARGETARCH}" in \
        amd64) url_arch="linux-x64"; file_arch="linux_x64"; sha="${AGY_SHA512_AMD64}" ;; \
        arm64) url_arch="linux-arm"; file_arch="linux_arm64"; sha="${AGY_SHA512_ARM64}" ;; \
        *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac && \
    tmpdir="$(mktemp -d)" && \
    curl -fsSL "https://storage.googleapis.com/antigravity-public/antigravity-cli/${AGY_VERSION}-${AGY_BUILD}/${url_arch}/cli_${file_arch}.tar.gz" \
        -o "${tmpdir}/agy.tar.gz" && \
    echo "${sha}  ${tmpdir}/agy.tar.gz" | sha512sum -c - && \
    tar -xzf "${tmpdir}/agy.tar.gz" -C "${tmpdir}" antigravity && \
    install -m 0755 "${tmpdir}/antigravity" /usr/local/bin/agy && \
    agy --version | grep -qF "${AGY_VERSION}" && \
    rm -rf "${tmpdir}"

# Install Oracle Cloud CLI (oci) into an isolated venv at /opt/oci-cli.
# Official installs are PyPI wheels (py3-none-any); pin the wheel by sha256
# (downloaded via pip so the CDN path is not hard-coded), then install that
# exact wheel plus its already-downloaded dependencies. The venv interpreter
# is python3.11 (not the system python3.9): oci-sdk pins urllib3==1.26.20 for
# py<3.10 (HIGH-flagged) and aiohttp 3.14 needs >=3.10. aiohttp is pinned to
# 3.14.4 (CVE-2026-111064/111066/123817/128124-128132 fixed) and setuptools is
# upgraded past the venv-seeded 59.6. /usr/local/bin/oci symlinks into the venv.
RUN python3.11 -m venv /opt/oci-cli && \
    /opt/oci-cli/bin/pip install --quiet --disable-pip-version-check --no-cache-dir \
        --upgrade pip "setuptools>=78.1.1" && \
    tmpdir="$(mktemp -d)" && \
    /opt/oci-cli/bin/pip download --quiet --disable-pip-version-check \
        --no-cache-dir -d "${tmpdir}" "oci-cli==${OCI_CLI_VERSION}" "aiohttp==3.14.4" && \
    wheel="$(ls "${tmpdir}"/oci_cli-*.whl)" && \
    echo "${OCI_CLI_WHEEL_SHA256}  ${wheel}" | sha256sum -c - && \
    /opt/oci-cli/bin/pip install --quiet --disable-pip-version-check --no-cache-dir \
        --no-index --find-links "${tmpdir}" "oci-cli==${OCI_CLI_VERSION}" "aiohttp==3.14.4" && \
    ln -sf /opt/oci-cli/bin/oci /usr/local/bin/oci && \
    oci --version | grep -qx "${OCI_CLI_VERSION}" && \
    # pip >= 26 ships its own CycloneDX SBOM (pip/_vendor/bom.cdx.json) that
    # lists build-time setuptools 70.3.0; trivy's sbom analyzer reports it as
    # an installed package (CVE-2025-47273 HIGH) - drop the non-runtime file.
    rm -f /opt/oci-cli/lib/python3.11/site-packages/pip/_vendor/bom.cdx.json && \
    rm -rf "${tmpdir}"

# Install OpenShell CLI from official release tarball (arch-aware via TARGETARCH).
RUN case "$TARGETARCH" in \
        amd64) asset="openshell-x86_64-unknown-linux-musl.tar.gz"; \
               sha="c7a405a031cd2900d04a6489980a01653b6adac003b821dba0d5cc0e46240b5d" ;; \
        arm64) asset="openshell-aarch64-unknown-linux-musl.tar.gz"; \
               sha="8eb74835466f39ca82d053462441680704b858410eacc42a9d5d9b735ea9f6bd" ;; \
        *) echo "Unsupported TARGETARCH: $TARGETARCH" >&2; exit 1 ;; \
    esac && \
    tmpdir="$(mktemp -d)" && \
    curl -fsSL "https://github.com/ai-openshell/openshell/releases/download/v${OPENSHELL_VERSION}/${asset}" \
        -o "${tmpdir}/${asset}" && \
    echo "${sha}  ${tmpdir}/${asset}" | sha256sum -c - && \
    tar -xzf "${tmpdir}/${asset}" -C "$tmpdir" openshell && \
    install -d -m 0755 /usr/local/libexec/openshell && \
    install -m 0755 "${tmpdir}/openshell" /usr/local/libexec/openshell/openshell && \
    rm -rf "$tmpdir" && \
    /usr/local/libexec/openshell/openshell --version | grep -qF "${OPENSHELL_VERSION}"

# /usr/local/bin/openshell is a wrapper, not the binary.
#
# Why: a fleet gateway is published on a Tailscale service name and signs its certificate
# with the fleet CA, which a sandbox does not trust. The CLI's switch for that is
# OPENSHELL_GATEWAY_INSECURE, but `sandbox create --env OPENSHELL_*` is refused as a
# reserved key and Hermes does not export its .env into the environment it hands to tools,
# so the variable cannot reach an agent-initiated call any other way.
#
# Scope: set only for the fleet's own registrations (`-g fleet*`), never for other gateways.
COPY openshell-wrapper.sh /usr/local/bin/openshell
RUN chmod 0755 /usr/local/bin/openshell && \
    /usr/local/bin/openshell --version | grep -qF "${OPENSHELL_VERSION}"

# Cloudflare CLI toolset: cf + wrangler (npm, on a dedicated Node copy),
# cloudflared, cf-terraforming. Research notes and the matching fleet policy /
# provider profile live in openshell-fleet (host/policies, host/providers/cloudflare.yaml).
#
# - Dedicated Node at /opt/cloudflare/bin/node: the binary identity for egress and
#   credential injection (see cloudflare-wrapper.sh). It is deliberately NOT the
#   general node (this image has none); only bin/node is kept out of the tarball.
# - cf and wrangler are installed as one npm project so @cloudflare/workerd-linux-*
#   is shared once instead of twice; miniflare requires workerd at import time even
#   for `wrangler whoami`.
RUN case "$TARGETARCH" in \
        amd64) node_arch="x64" ;; \
        arm64) node_arch="arm64" ;; \
        *) echo "Unsupported TARGETARCH: $TARGETARCH" >&2; exit 1 ;; \
    esac && \
    case "$TARGETARCH" in \
        amd64) node_sha="${NODE_SHA256_AMD64}" ;; \
        arm64) node_sha="${NODE_SHA256_ARM64}" ;; \
    esac && \
    tmpdir="$(mktemp -d)" && \
    curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${node_arch}.tar.xz" \
        -o "${tmpdir}/node.tar.xz" && \
    echo "${node_sha}  ${tmpdir}/node.tar.xz" | sha256sum -c - && \
    tar -xJf "${tmpdir}/node.tar.xz" -C "${tmpdir}" --strip-components=1 \
        "node-v${NODE_VERSION}-linux-${node_arch}/bin/node" \
        "node-v${NODE_VERSION}-linux-${node_arch}/lib/node_modules/npm" && \
    install -d -m 0755 /opt/cloudflare/bin && \
    install -m 0755 "${tmpdir}/bin/node" /opt/cloudflare/bin/node && \
    printf '{"name":"cloudflare-tools","private":true,"overrides":{"ws":"8.23.4"},"dependencies":{"cf":"%s","wrangler":"%s"}}\n' \
        "${CF_CLI_VERSION}" "${WRANGLER_VERSION}" > /opt/cloudflare/package.json && \
    PATH="/opt/cloudflare/bin:$PATH" NPM_CONFIG_CACHE="${tmpdir}/npm-cache" /opt/cloudflare/bin/node "${tmpdir}/lib/node_modules/npm/bin/npm-cli.js" \
        install --prefix /opt/cloudflare --omit=dev --no-audit --no-fund --loglevel=error && \
    /opt/cloudflare/bin/node /opt/cloudflare/node_modules/cf/bin/cf --version | grep -qx "${CF_CLI_VERSION}" && \
    /opt/cloudflare/bin/node /opt/cloudflare/node_modules/wrangler/bin/wrangler.js --version | grep -qx "${WRANGLER_VERSION}" && \
    chmod -R a+rX /opt/cloudflare && \
    rm -rf "${tmpdir}"

COPY cloudflare-wrapper.sh /opt/cloudflare/bin/cf-entrypoint
RUN chmod 0755 /opt/cloudflare/bin/cf-entrypoint && \
    for n in cf cloudflare wrangler wrangler2 cf-wrangler; do \
        ln -sf /opt/cloudflare/bin/cf-entrypoint "/usr/local/bin/$n"; \
    done && \
    cf --version | grep -qx "${CF_CLI_VERSION}" && \
    wrangler --version | grep -qx "${WRANGLER_VERSION}"

# cloudflared (Cloudflare Tunnel / Access connector).
RUN case "$TARGETARCH" in \
        amd64) sha="${CLOUDFLARED_SHA256_AMD64}" ;; \
        arm64) sha="${CLOUDFLARED_SHA256_ARM64}" ;; \
        *) echo "Unsupported TARGETARCH: $TARGETARCH" >&2; exit 1 ;; \
    esac && \
    tmpdir="$(mktemp -d)" && \
    curl -fsSL "https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}/cloudflared-linux-${TARGETARCH}" \
        -o "${tmpdir}/cloudflared" && \
    echo "${sha}  ${tmpdir}/cloudflared" | sha256sum -c - && \
    install -m 0755 "${tmpdir}/cloudflared" /usr/local/bin/cloudflared && \
    cloudflared --version | grep -qF "${CLOUDFLARED_VERSION}" && \
    rm -rf "${tmpdir}"

# cf-terraforming (Cloudflare resources -> Terraform HCL / import commands).
RUN case "$TARGETARCH" in \
        amd64) sha="${CF_TERRAFORMING_SHA256_AMD64}" ;; \
        arm64) sha="${CF_TERRAFORMING_SHA256_ARM64}" ;; \
        *) echo "Unsupported TARGETARCH: $TARGETARCH" >&2; exit 1 ;; \
    esac && \
    tmpdir="$(mktemp -d)" && \
    curl -fsSL "https://github.com/cloudflare/cf-terraforming/releases/download/v${CF_TERRAFORMING_VERSION}/cf-terraforming_${CF_TERRAFORMING_VERSION}_linux_${TARGETARCH}.tar.gz" \
        -o "${tmpdir}/cft.tar.gz" && \
    echo "${sha}  ${tmpdir}/cft.tar.gz" | sha256sum -c - && \
    tar -xzf "${tmpdir}/cft.tar.gz" -C "${tmpdir}" cf-terraforming && \
    install -m 0755 "${tmpdir}/cf-terraforming" /usr/local/bin/cf-terraforming && \
    cf-terraforming version | grep -qF "${CF_TERRAFORMING_VERSION}" && \
    rm -rf "${tmpdir}"

# Install LibreOffice TDF RPM bundle into /opt (arch-aware via TARGETARCH).
# The tarball is pinned by SHA-256 and the build fails if verification fails.
# Reason: the TDF *mirror pool* is unreliable from CI. Measured on the amd64
# runner, every attempt against the mirrorbrain redirector ended in
# `curl: (60) ... unable to get local issuer certificate` while the arm64
# runner succeeded, so retries alone cannot fix it — the redirect picked a
# mirror with a broken certificate chain. Try direct mirrors in turn and keep
# the first download whose checksum matches.
RUN case "$TARGETARCH" in \
        amd64) lo_dir="x86_64"; lo_arch="x86-64"; \
               lo_sha256="432c9da50c588cbf69c9f18d20f7e86497cb2f54e478ee3dbfbd0cb74dfd8993" ;; \
        arm64) lo_dir="aarch64"; lo_arch="aarch64"; \
               lo_sha256="41a09c1e1f117bda5de842eae96f558cde2d0da431da90247378a4b071b98acd" ;; \
        *) echo "Unsupported TARGETARCH: $TARGETARCH" >&2; exit 1 ;; \
    esac && \
    tmpdir="$(mktemp -d)" && \
    lo_path="stable/${LIBREOFFICE_VERSION}/rpm/${lo_dir}/LibreOffice_${LIBREOFFICE_VERSION}_Linux_${lo_arch}_rpm.tar.gz" && \
    got=0 && \
    for base in \
        "https://mirror.download.org/tdf/libreoffice" \
        "https://mirrors.dotsrc.org/tdf/libreoffice" \
        "https://ftp.osuosl.org/pub/tdf/libreoffice" \
        "https://ftp.fau.de/tdf/libreoffice" \
        "https://download.documentfoundation.org/libreoffice" ; do \
        if curl -fsSL --retry 2 --retry-all-errors --retry-delay 2 --connect-timeout 20 \
                "${base}/${lo_path}" -o "${tmpdir}/lo.tar.gz" && \
           echo "${lo_sha256}  ${tmpdir}/lo.tar.gz" | sha256sum -c - >/dev/null 2>&1 ; then \
            echo "LibreOffice bundle: ${base}"; got=1; break ; \
        fi ; \
        echo "LibreOffice bundle: ${base} unavailable, trying the next mirror" ; \
    done && \
    [ "$got" = 1 ] && \
    tar -xzf "${tmpdir}/lo.tar.gz" -C "$tmpdir" && \
    rpm -Uvh --nodeps "${tmpdir}"/LibreOffice_*_Linux_*_rpm/RPMS/*.rpm && \
    ln -sf /opt/libreoffice26.8/program/soffice /usr/local/bin/soffice && \
    rm -rf "$tmpdir"

# External single-binary tools.
COPY --from=leafwiki-builder /out/leafwiki /usr/local/bin/leafwiki

# Create unprivileged hermes user (uid/gid 1000).
RUN groupadd -g 1000 hermes && \
    useradd -u 1000 -g 1000 -m -s /bin/bash hermes && \
    printf '%s\n' 'export PATH="$HOME/.local/bin:$PATH"' > /etc/profile.d/hermes-path.sh && \
    chmod 0644 /etc/profile.d/hermes-path.sh

# Install bootstrap and workload helpers.
COPY scripts/ /usr/local/bin/
# Policy Advisor guide baked at the paths OpenShell documents for its own
# injection (/etc/openshell/skills/...). On OpenShell 0.1.12 that injection
# was not visible inside mock sandboxes (2026-12-25), so bake it: agents can
# always read it here. Canonical copy: host/policy-advisor-guide.md in
# openshell-fleet; keep the two in sync when editing.
COPY policy-advisor-guide.md /etc/openshell/skills/policy_advisor.md
COPY policy-advisor-guide.md /etc/openshell/skills/policy-advisor/SKILL.md
RUN chmod 0755 \
    /usr/local/bin/container-entrypoint.sh \
    /usr/local/bin/hermes-bootstrap.sh \
    /usr/local/bin/hermes-dashboard-check.sh \
    /usr/local/bin/hermes-dashboard-run.sh \
    /usr/local/bin/hermes-leafwiki-check.sh \
    /usr/local/bin/hermes-leafwiki-resync.sh \
    /usr/local/bin/hermes-sync-env.py \
    /usr/local/bin/hermes-supervisor.sh \
    /usr/local/bin/hermes-healthcheck.sh

ENV LEAFWIKI_DATA_DIR=/home/hermes/.hermes/leafwiki \
    COPILOT_AUTO_UPDATE=false

ENTRYPOINT ["/usr/local/bin/container-entrypoint.sh"]
