# syntax=docker/dockerfile:1
# =============================================================================
# Xray-core :: single-file Railway deployment
#
# Everything needed lives in this one Dockerfile: it downloads and
# checksum-verifies the pinned official Xray-core release, generates
# config.json and the startup script IN the image (heredocs below — no
# other files required), and runs as a non-root user with a fast, clean
# startup. Upload this file to Railway and deploy: no other files, no
# manual editing.
# =============================================================================

ARG XRAY_VERSION=v26.3.27
ARG ALPINE_VERSION=3.24

# -----------------------------------------------------------------------------
# Stage 1/2 — fetcher: download the official static binary and verify its
# SHA-256 against Xray's own published digest before ever unpacking it.
# -----------------------------------------------------------------------------
FROM alpine:${ALPINE_VERSION} AS fetcher
ARG XRAY_VERSION
ARG TARGETARCH

RUN apk add --no-cache curl unzip
WORKDIR /build

RUN case "${TARGETARCH}" in \
      amd64) echo "64" > /tmp/xray_arch ;; \
      arm64) echo "arm64-v8a" > /tmp/xray_arch ;; \
      *) echo "Unsupported architecture: ${TARGETARCH}" >&2; exit 1 ;; \
    esac

RUN set -eu; \
    XRAY_ARCH="$(cat /tmp/xray_arch)"; \
    ASSET="Xray-linux-${XRAY_ARCH}.zip"; \
    BASE_URL="https://github.com/XTLS/Xray-core/releases/download/${XRAY_VERSION}"; \
    echo "Fetching ${ASSET} (${XRAY_VERSION})"; \
    curl -fsSL -o xray.zip "${BASE_URL}/${ASSET}"; \
    curl -fsSL -o xray.zip.dgst "${BASE_URL}/${ASSET}.dgst"; \
    EXPECTED_SHA256="$(grep '^SHA2-256=' xray.zip.dgst | cut -d= -f2 | tr -d ' ')"; \
    ACTUAL_SHA256="$(sha256sum xray.zip | cut -d' ' -f1)"; \
    [ "${EXPECTED_SHA256}" = "${ACTUAL_SHA256}" ] || { echo "CHECKSUM MISMATCH - aborting build" >&2; exit 1; }; \
    unzip -q xray.zip xray geoip.dat geosite.dat -d /build/out; \
    chmod +x /build/out/xray

# -----------------------------------------------------------------------------
# Stage 2/2 — runtime: minimal Alpine, non-root user, config + entrypoint
# generated in-image, healthcheck, auto-start.
# -----------------------------------------------------------------------------
FROM alpine:${ALPINE_VERSION} AS runtime

RUN apk add --no-cache ca-certificates && \
    addgroup -S xray && \
    adduser -S -D -H -G xray -s /sbin/nologin xray && \
    mkdir -p /app/data /app/run && \
    chown -R xray:xray /app

COPY --from=fetcher --chown=xray:xray /build/out/xray /usr/local/bin/xray
COPY --from=fetcher --chown=xray:xray /build/out/geoip.dat /app/data/geoip.dat
COPY --from=fetcher --chown=xray:xray /build/out/geosite.dat /app/data/geosite.dat

# ---- config.json is generated right here, in the image (template with -----
# ---- ${PORT}/${UUID}/${WS_PATH}/${LOG_LEVEL} placeholders — no secrets) ---
COPY --chown=xray:xray <<'XRAY_CONFIG_JSON' /app/config.template.json
{
  "log": {
    "loglevel": "${LOG_LEVEL}",
    "access": "none",
    "error": "none",
    "dnsLog": false,
    "maskAddress": "quarter"
  },

  "dns": {
    "servers": [
      {
        "address": "https://1.1.1.1/dns-query",
        "domains": [],
        "skipFallback": true
      },
      {
        "address": "https://8.8.8.8/dns-query",
        "domains": [],
        "skipFallback": true
      },
      "1.1.1.1",
      "1.0.0.1"
    ],
    "queryStrategy": "UseIPv4",
    "disableCache": false,
    "disableFallback": false,
    "tag": "dns-in"
  },

  "inbounds": [
    {
      "tag": "inbound-vless-ws",
      "listen": "0.0.0.0",
      "port": ${PORT},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}",
            "email": "tester@railway.internal",
            "level": 0
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "xhttpSettings": {
          "path": "${WS_PATH}",
          "mode": "packet-up"
        },
        "sockopt": {
          "tcpFastOpen": true,
          "tcpKeepAliveInterval": 30,
          "tcpNoDelay": true
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": false
      }
    }
  ],

  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": {
        "domainStrategy": "UseIPv4v6"
      },
      "streamSettings": {
        "sockopt": {
          "tcpFastOpen": true,
          "tcpKeepAliveInterval": 30,
          "tcpNoDelay": true
        }
      }
    },
    {
      "tag": "block",
      "protocol": "blackhole",
      "settings": {
        "response": {
          "type": "http"
        }
      }
    }
  ],

  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "type": "field",
        "ip": ["geoip:private"],
        "outboundTag": "block"
      },
      {
        "type": "field",
        "protocol": ["bittorrent"],
        "outboundTag": "block"
      },
      {
        "type": "field",
        "network": "tcp,udp",
        "outboundTag": "direct"
      }
    ]
  },

  "policy": {
    "levels": {
      "0": {
        "handshake": 4,
        "connIdle": 180,
        "uplinkOnly": 2,
        "downlinkOnly": 4,
        "bufferSize": 512,
        "statsUserUplink": false,
        "statsUserDownlink": false
      }
    },
    "system": {
      "statsInboundUplink": false,
      "statsInboundDownlink": false,
      "statsOutboundUplink": false,
      "statsOutboundDownlink": false
    }
  }
}
XRAY_CONFIG_JSON

# ---- entrypoint.sh is generated right here too: renders the template, ----
# ---- runs a startup config-test, prints the client URI, execs xray -------
COPY --chown=xray:xray <<'XRAY_ENTRYPOINT_SH' /app/entrypoint.sh
#!/bin/sh
# entrypoint.sh — renders config.template.json using environment variables,
# runs a startup config-test, prints a ready-to-use client URI, then execs
# Xray as PID 1's direct child (clean/fast SIGTERM handling on redeploy).
# POSIX sh only (Alpine's /bin/sh is busybox ash) — no bashisms.
set -eu

TEMPLATE="/app/config.template.json"
RENDERED="/app/run/config.json"

# ---- Startup sanity check ---------------------------------------------
command -v xray >/dev/null 2>&1 || { echo "FATAL: xray binary missing from image" >&2; exit 1; }

# ---- Resolve configuration from environment, with sane defaults --------
# Railway injects PORT for any service with public networking enabled.
: "${PORT:=8080}"

: "${WS_PATH:=/xray-ws}"
case "${WS_PATH}" in
  /*) : ;;
  *) WS_PATH="/${WS_PATH}" ;;
esac

: "${LOG_LEVEL:=warning}"

# Domain used only for the informational client-URI banner below — this is
# a startup-time string lookup, it does not touch the request path and has
# zero effect on latency/throughput. Prefers an explicit DOMAIN (e.g. your
# custom domain), falls back to Railway's auto-injected public domain,
# falls back to a generic placeholder.
: "${DOMAIN:=${RAILWAY_PUBLIC_DOMAIN:-<your-service>.up.railway.app}}"
DOMAIN="${DOMAIN#https://}"
DOMAIN="${DOMAIN#http://}"
DOMAIN="${DOMAIN%%/*}"

# UUID is the VLESS client identity. If not supplied, generate one for this
# run only (prints a loud warning) so a first deploy still comes up; set
# UUID as a Railway variable to keep it stable across restarts/redeploys.
if [ -z "${UUID:-}" ]; then
  UUID="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || true)"
  if [ -z "${UUID}" ]; then
    echo "FATAL: UUID not set and could not be auto-generated." >&2
    echo "       Set the UUID variable (a v4 UUID) in Railway and redeploy." >&2
    exit 1
  fi
  echo "############################################################"
  echo "# NOTICE: No UUID variable set - generated one for THIS run"
  echo "#         only; it changes on every restart. Set UUID in"
  echo "#         Railway's Variables tab to make it durable."
  echo "############################################################"
fi

# ---- Render the template ------------------------------------------------
# Plain `sed` (no envsubst/gettext) keeps the image free of extra packages.
# '|' is the delimiter since WS_PATH contains '/'.
sed \
  -e "s|\${PORT}|${PORT}|g" \
  -e "s|\${UUID}|${UUID}|g" \
  -e "s|\${WS_PATH}|${WS_PATH}|g" \
  -e "s|\${LOG_LEVEL}|${LOG_LEVEL}|g" \
  "${TEMPLATE}" > "${RENDERED}"

# ---- Startup check: validate before committing to the real process -----
if ! xray run -test -c "${RENDERED}" >/tmp/xray-test.log 2>&1; then
  echo "FATAL: generated config.json failed Xray's built-in config test:" >&2
  cat /tmp/xray-test.log >&2
  exit 1
fi

# ---- Friendly startup banner (stdout -> `railway logs`) -----------------
echo "============================================================"
echo " Xray-core started - listening 0.0.0.0:${PORT}"
echo "   transport : XHTTP (mode=packet-up), path=${WS_PATH}"
echo "   log level : ${LOG_LEVEL}"
echo "------------------------------------------------------------"
echo " Client URI:"
echo "   vless://${UUID}@${DOMAIN}:443?encryption=none&security=tls&type=xhttp&path=${WS_PATH}&host=${DOMAIN}&mode=packet-up#railway-xray"
echo "============================================================"

# exec replaces this shell with Xray (PID 1) so SIGTERM from Railway/Docker
# reaches it directly -> fast, clean shutdown instead of a forwarding delay.
exec xray run -c "${RENDERED}"
XRAY_ENTRYPOINT_SH

RUN chmod 555 /usr/local/bin/xray /app/entrypoint.sh && \
    chmod 444 /app/config.template.json /app/data/geoip.dat /app/data/geosite.dat && \
    chmod 700 /app/run

USER xray:xray
WORKDIR /app

# XRAY_LOCATION_ASSET tells Xray where geoip.dat/geosite.dat live.
# PORT/WS_PATH/LOG_LEVEL below are defaults for local `docker run` testing —
# Railway overrides PORT automatically; UUID/DOMAIN have no default on
# purpose (see entrypoint.sh: UUID auto-generates with a warning if unset,
# DOMAIN falls back to Railway's own RAILWAY_PUBLIC_DOMAIN).
ENV XRAY_LOCATION_ASSET=/app/data \
    LOG_LEVEL=warning \
    WS_PATH=/xray-ws \
    PORT=8080

EXPOSE 8080

# Raw proxy protocols don't return clean HTTP 200s, so health is checked at
# the TCP level rather than via Railway's HTTP healthcheckPath (explained in
# the deployment notes — short version: it would false-fail on this kind of
# service).
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD nc -z 127.0.0.1 "${PORT}" || exit 1

ENTRYPOINT ["/app/entrypoint.sh"]
