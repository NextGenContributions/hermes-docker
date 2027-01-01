#!/bin/sh
# Cloudflare CLI wrapper: cf / cloudflare / wrangler / wrangler2 / cf-wrangler.
#
# Why a wrapper: cf and wrangler are npm packages, so the process that opens the
# socket is the Node runtime, and OpenShell attributes egress *and* credential
# injection to the executed image. They run on a dedicated Node copy at
# /opt/cloudflare/bin/node — that path (never the general /usr/local/bin/node) is
# the binary identity listed in the fleet's cloudflare_cli policy group and in the
# cloudflare provider profile. A project-local wrangler started with your own node
# therefore gets no Cloudflare egress; use these wrappers instead.
#
# Telemetry is switched off here on purpose: the fleet policy keeps
# sparrow.cloudflare.com (wrangler) blocked, and `sandbox exec` strips image ENV,
# so the switch has to come from the wrapper.
set -eu
export CF_SEND_TELEMETRY=false \
       WRANGLER_SEND_METRICS=false \
       DO_NOT_TRACK=1 \
       NO_UPDATE_NOTIFIER=1 \
       NPM_CONFIG_UPDATE_NOTIFIER=false
# Child node processes (cf hands off to the project's wrangler) must resolve the
# same dedicated node, or they lose their binary identity mid-run.
PATH="/opt/cloudflare/bin:$PATH"
export PATH
case "${0##*/}" in
  cf|cloudflare) entry=cf/bin/cf ;;
  wrangler|wrangler2) entry=wrangler/bin/wrangler.js ;;
  cf-wrangler) entry=wrangler/bin/cf-wrangler.js ;;
  *) echo "cloudflare wrapper: unknown command name '${0##*/}'" >&2; exit 64 ;;
esac
exec /opt/cloudflare/bin/node "/opt/cloudflare/node_modules/${entry}" "$@"
