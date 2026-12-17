#!/usr/bin/env bash
#
# install.sh — install the OPS-24 ouranos-tunnel stack on THIS host
# (compute-lsis-2). Idempotent. Requires root: bruno has no passwordless
# sudo (OPS-24 contract), so run it from your own terminal:
#
#   sudo infrastructure/ouranos-tunnel/install.sh            # real install
#   infrastructure/ouranos-tunnel/install.sh --dry-run       # preview, no root needed
#
# What it does:
#   1. pre-flight (read-only): resolver must return a node over ssh (run as
#      the unit's User when root); failure is a WARNING, not a blocker — the
#      service retries on its own, and a refused install is worse than a
#      self-healing one.
#   2. backs up the existing /etc/systemd/system/autossh-tunnel.service
#      (timestamped .bak) — rollback recipe in README.md.
#   3. installs scripts to /usr/local/libexec/ouranos-tunnel/ and the unit
#      (same name => drop-in replacement).
#   4. daemon-reload, enable (idempotent), restart-or-start.
#   5. post-checks: unit active + http://127.0.0.1:8001/v1/models answers
#      401/200 (401 = live vLLM rejecting the keyless probe).
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBEXECDIR="/usr/local/libexec/ouranos-tunnel"
UNIT="/etc/systemd/system/autossh-tunnel.service"
UNIT_NAME="autossh-tunnel.service"
UNIT_USER="bruno"
HEALTH_URL="http://127.0.0.1:8001/v1/models"
DRY=0

case "${1:-}" in
  --dry-run) DRY=1 ;;
  "") ;;
  -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
  *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;;
esac

run() {
  if [ "$DRY" -eq 1 ]; then printf 'DRY-RUN: %s\n' "$*"; else "$@"; fi
}

log() { printf '%s install: %s\n' "$(date '+%F %T')" "$*"; }

# --- privilege gate (after --dry-run parsing: dry-run needs no root) ---
if [ "$(id -u)" -ne 0 ] && [ "$DRY" -eq 0 ]; then
  log "not root — re-exec under sudo (will prompt for your password)"
  exec sudo "$0" "$@"
fi

# --- 1. pre-flight: resolver reachable as the unit user ---
log "pre-flight: resolving the ouranos vLLM node (read-only)"
if [ "$(id -u)" -eq 0 ]; then
  NODE="$(sudo -u "$UNIT_USER" "$SRC/resolve-ouranos-node.sh" || true)"
else
  NODE="$("$SRC/resolve-ouranos-node.sh" || true)"
fi
if [ -n "$NODE" ]; then
  log "pre-flight OK: job resolves to $NODE"
else
  log "WARNING: resolver returned nothing (job PENDING or SMS unreachable)."
  log "WARNING: installing anyway — the service re-resolves every cycle."
fi

# --- 2. backup existing unit ---
if [ -f "$UNIT" ]; then
  BAK="$UNIT.bak-$(date +%Y%m%d%H%M%S)"
  run cp -a "$UNIT" "$BAK"
  log "backed up existing unit to $BAK"
else
  log "no existing unit at $UNIT (fresh install)"
fi

# --- 3. install files ---
run mkdir -p "$LIBEXECDIR"
run install -m 0755 "$SRC/resolve-ouranos-node.sh" "$LIBEXECDIR/resolve-ouranos-node.sh"
run install -m 0755 "$SRC/ouranos-tunnel-run.sh"   "$LIBEXECDIR/ouranos-tunnel-run.sh"
run install -m 0644 "$SRC/autossh-tunnel.service"  "$UNIT"

# --- 4. reload + (re)start ---
run systemctl daemon-reload
run systemctl enable "$UNIT_NAME"
# is-active is read-only — safe (and informative) in dry-run too: the unit IS
# active in production, so the real path is a restart, and the dry-run must
# preview that, not a start.
if systemctl is-active --quiet "$UNIT_NAME"; then
  log "unit currently active — restart will cause a brief :8001 blip"
  run systemctl restart "$UNIT_NAME"
else
  run systemctl start "$UNIT_NAME" 2>/dev/null || log "WARNING: start failed (see journalctl -u $UNIT_NAME)"
fi

# --- 5. post-checks (never in dry-run) ---
if [ "$DRY" -eq 0 ]; then
  sleep 5
  if systemctl is-active --quiet "$UNIT_NAME"; then
    log "unit is active"
  else
    log "ERROR: unit NOT active — journalctl -u $UNIT_NAME -n 30"; exit 1
  fi
  code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 5 "$HEALTH_URL" 2>/dev/null || true)"
  case "$code" in
    401|200) log "tunnel healthy: $HEALTH_URL -> HTTP $code (live vLLM)" ;;
    *)       log "ERROR: tunnel probe got HTTP '$code' — check: journalctl -u $UNIT_NAME -n 30"; exit 1 ;;
  esac
  CACHE_NODE="$(sudo -u "$UNIT_USER" sh -c 'cat "$HOME/.cache/ouranos-tunnel/node" 2>/dev/null' || true)"
  log "tunnel currently pointing at: ${CACHE_NODE:-<unknown>}"
fi
log "DONE$( [ "$DRY" -eq 1 ] && echo ' (dry-run — nothing changed)' )"
