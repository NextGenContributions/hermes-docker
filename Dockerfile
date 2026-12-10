# syntax=docker/dockerfile:1

# v0.2.1
FROM ghcr.io/julientant/blogwatcher-cli:0.2.1@sha256:e7a5d0cb2dcb94602ea89623236331219755bc4ff97ea4d3a9a7ae8a2ca7d36e AS blogwatcher

# v0.15.2
FROM ghcr.io/perber/leafwiki:v0.15.2@sha256:9b99a1cdab68ba529c9614774122429ace5b0c39c70fbce5109cbd9d1b9fef95 AS leafwiki

FROM public.ecr.aws/amazonlinux/amazonlinux:2023-minimal

ARG TARGETARCH
ARG GH_VERSION=2.106.1
ARG LIBREOFFICE_VERSION=26.8.3
ARG OPENSHELL_VERSION=0.1.12

SHELL ["/bin/bash", "-euo", "pipefail", "-c"]

# Install systemd, user-manager dependencies, CLI tools, installer prerequisites,
# and the shared libraries required by headless LibreOffice.
RUN microdnf install -y --setopt=install_weak_deps=0 \
        systemd \
        dbus \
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
COPY --from=blogwatcher /blogwatcher-cli /usr/local/bin/blogwatcher-cli
COPY --from=leafwiki /app/leafwiki /usr/local/bin/leafwiki

# Create unprivileged hermes user (uid/gid 1000) with systemd linger enabled.
RUN groupadd -g 1000 hermes && \
    useradd -u 1000 -g 1000 -m -s /bin/bash hermes && \
    mkdir -p /var/lib/systemd/linger && \
    touch /var/lib/systemd/linger/hermes && \
    printf '%s\n' 'export PATH="$HOME/.local/bin:$PATH"' > /etc/profile.d/hermes-path.sh && \
    chmod 0644 /etc/profile.d/hermes-path.sh

# Install bootstrap, service helpers, and systemd units.
COPY scripts/ /usr/local/bin/
RUN chmod 0755 \
    /usr/local/bin/container-entrypoint.sh \
    /usr/local/bin/hermes-bootstrap.sh \
    /usr/local/bin/hermes-sync-units.sh \
    /usr/local/bin/hermes-dashboard-check.sh \
    /usr/local/bin/hermes-dashboard-run.sh \
    /usr/local/bin/hermes-leafwiki-check.sh \
    /usr/local/bin/hermes-leafwiki-resync.sh \
    /usr/local/bin/hermes-healthcheck.sh

COPY systemd/10-hermes-container-env /usr/lib/systemd/user-environment-generators/10-hermes-container-env
COPY systemd/pam.d-systemd-user /etc/pam.d/systemd-user
RUN chmod 0755 /usr/lib/systemd/user-environment-generators/10-hermes-container-env && \
    chmod 0644 /etc/pam.d/systemd-user

COPY systemd/hermes-bootstrap.service /etc/systemd/system/hermes-bootstrap.service
COPY systemd/hermes-units.service /etc/systemd/system/hermes-units.service
RUN mkdir -p /etc/systemd/system/multi-user.target.wants && \
    ln -sf /etc/systemd/system/hermes-bootstrap.service /etc/systemd/system/multi-user.target.wants/hermes-bootstrap.service && \
    ln -sf /etc/systemd/system/hermes-units.service /etc/systemd/system/multi-user.target.wants/hermes-units.service

RUN install -d -m 0755 /usr/local/share/hermes
COPY systemd/hermes-gateway.service /usr/local/share/hermes/hermes-gateway.service
COPY systemd/hermes-dashboard.service /usr/local/share/hermes/hermes-dashboard.service
COPY systemd/hermes-leafwiki.service /usr/local/share/hermes/hermes-leafwiki.service
COPY systemd/hermes-leafwiki-resync.service /usr/local/share/hermes/hermes-leafwiki-resync.service
COPY systemd/hermes-leafwiki-resync.timer /usr/local/share/hermes/hermes-leafwiki-resync.timer

ENV LEAFWIKI_DATA_DIR=/home/hermes/.hermes/leafwiki

STOPSIGNAL SIGRTMIN+3
ENTRYPOINT ["/usr/local/bin/container-entrypoint.sh"]
CMD ["init"]
