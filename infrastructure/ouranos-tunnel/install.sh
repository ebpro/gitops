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
#      the unit's User when root) + the autossh binary must be executable;
#      failures are WARNINGs, not blockers — the service retries on its own,
#      and a refused install is worse than a self-healing one.
#   2. backs up the existing /etc/systemd/system/autossh-tunnel.service
#      (timestamped .bak) — rollback recipe in README.md.
#   3. installs scripts to /usr/local/libexec/ouranos-tunnel/ and the unit
#      (same name => drop-in replacement).
#   4. daemon-reload, enable (idempotent), restart-or-start.
#   5. post-checks: poll (up to ~45 s — the resolver alone can take 25 s on a
#      slow SMS day) for unit active + http://127.0.0.1:8001/v1/models
#      answering 401/200 (401 = live vLLM rejecting the keyless probe). On
#      failure the ERROR line prints the exact rollback command.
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

# --- 1b. pre-flight: autossh binary executable (review P1, 2026-12-17:
#      /usr/bin/autossh is the dpkg-canonical path on compute-lsis-2, measured
#      2026-12-17 — /usr/lib/autossh/autossh is the real binary it wraps;
#      enforce the fact instead of trusting it) ---
AUTOSSH_BIN="${OURANOS_AUTOSSH:-/usr/bin/autossh}"
if [ -x "$AUTOSSH_BIN" ]; then
  log "pre-flight OK: autossh at $AUTOSSH_BIN"
else
  log "WARNING: autossh not executable at $AUTOSSH_BIN — the service will"
  log "WARNING: crash-loop until fixed (install package 'autossh', or export"
  log "WARNING: OURANOS_AUTOSSH=<path> before running this installer)."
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
# Startup budget: the resolver alone can take SSH_TOTAL_TIMEOUT (25 s) on a
# slow SMS day before the child starts (review P1, 2026-12-17 — a single probe
# at ~10 s was a false-negative gate that could abort a healthy install).
# Poll up to POST_CHECK_WAIT seconds for BOTH conditions before declaring
# failure; on failure print the exact rollback command (review P2).
if [ "$DRY" -eq 0 ]; then
  POST_CHECK_WAIT="${OURANOS_POST_CHECK_WAIT:-45}"
  gate_ok=0
  waited=0
  code=""
  while [ "$waited" -lt "$POST_CHECK_WAIT" ]; do
    if systemctl is-active --quiet "$UNIT_NAME"; then
      code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 5 "$HEALTH_URL" 2>/dev/null || true)"
      case "$code" in
        401|200) gate_ok=1; break ;;
      esac
    fi
    sleep 3
    waited=$((waited + 3))
  done
  if [ "$gate_ok" -eq 1 ]; then
    log "unit active + tunnel healthy: $HEALTH_URL -> HTTP $code (live vLLM, gated in ~${waited}s)"
  else
    log "ERROR: post-check failed after ${waited}s (unit: $(systemctl is-active "$UNIT_NAME" 2>/dev/null || echo '?'), probe HTTP '${code:-none}')"
    log "ERROR: check: journalctl -u $UNIT_NAME -n 30"
    if [ -n "${BAK:-}" ]; then
      log "rollback: sudo cp -a '$BAK' '$UNIT' && sudo systemctl daemon-reload && sudo systemctl restart $UNIT_NAME"
    else
      log "rollback: restore the unit backup noted above (no backup existed — fresh install)"
    fi
    exit 1
  fi
  CACHE_NODE="$(sudo -u "$UNIT_USER" sh -c 'cat "$HOME/.cache/ouranos-tunnel/node" 2>/dev/null' || true)"
  log "tunnel currently pointing at: ${CACHE_NODE:-<unknown>}"
fi
log "DONE$( [ "$DRY" -eq 1 ] && echo ' (dry-run — nothing changed)' )"
