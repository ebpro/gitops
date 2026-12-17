#!/usr/bin/env bash
#
# ouranos-tunnel-run.sh — ExecStart of autossh-tunnel.service on compute-lsis-2
# (OPS-24). Replaces the hardcoded-node ExecStart that broke on every SLURM
# job migration (node07 stale for ~7 days until the 2026-12-17 manual hotfix
# to node09; job 57268 ends Dec 24 and will move again).
#
# Design — "autossh loop with re-resolution" (OPS-24 Fix scope, option 2):
#   resolve node -> run autossh in foreground (child) -> every CHECK_INTERVAL:
#     * health-probe http://127.0.0.1:$LOCAL_PORT/v1/models — vLLM answers
#       401 to a keyless probe (200 when auth is off); BOTH prove the tunnel
#       reaches a LIVE vLLM. No API key ever touches this host: the key lives
#       only in the litellm gateway (Vault -> ESO -> Secret).
#     * re-resolve the node; if it CHANGED, rebuild the tunnel (migration
#       auto-follow, <= CHECK_INTERVAL + ssh timeout ~ 45s < 60s acceptance).
#     * if unhealthy FAIL_THRESHOLD times in a row: re-resolve and rebuild
#       (covers dead child, dead forward, stale node).
#     * if resolution fails (job PENDING / SMS down): cool off
#       RESOLVE_COOLDOWN_CHECKS cycles, then retry — never kill a healthy
#       tunnel on a resolver blip.
#
# State: resolved node cached in $STATE_DIR/node (observability + the
# acceptance probe; the loop itself is stateless).
#
# Test seams (env): OURANOS_RESOLVER, OURANOS_LOCAL_PORT, OURANOS_STATE_DIR,
# OURANOS_CHECK_INTERVAL, OURANOS_FAIL_THRESHOLD, OURANOS_RESOLVE_COOLDOWN_CHECKS,
# OURANOS_AUTOSSH, OURANOS_SMS_USER, OURANOS_SMS_HOST — used by the
# test-port harness (see README.md §Validation); defaults are the production ones.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESOLVER="${OURANOS_RESOLVER:-$HERE/resolve-ouranos-node.sh}"

SMS_USER="${OURANOS_SMS_USER:-emmanuel.bruno}"
SMS_HOST="${OURANOS_SMS_HOST:-sms.lis-lab.fr}"
LOCAL_PORT="${OURANOS_LOCAL_PORT:-8001}"
SERVICE_PORT="${OURANOS_SERVICE_PORT:-8000}"
AUTOSSH="${OURANOS_AUTOSSH:-/usr/bin/autossh}"
STATE_DIR="${OURANOS_STATE_DIR:-$HOME/.cache/ouranos-tunnel}"
CHECK_INTERVAL="${OURANOS_CHECK_INTERVAL:-20}"
FAIL_THRESHOLD="${OURANOS_FAIL_THRESHOLD:-2}"
RESOLVE_COOLDOWN_CHECKS="${OURANOS_RESOLVE_COOLDOWN_CHECKS:-3}"

# autossh: do not treat "no connection yet at startup" as fatal (old unit
# carried the same env).
export AUTOSSH_GATETIME="${AUTOSSH_GATETIME:-0}"

HEALTH_URL="http://127.0.0.1:$LOCAL_PORT/v1/models"
CHILD_PID=""

mkdir -p "$STATE_DIR"
log() { printf '%s ouranos-tunnel: %s\n' "$(date '+%F %T')" "$*"; }

resolve_node() { "$RESOLVER"; }   # node name on stdout; empty + rc!=0 on failure

healthy() {
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 5 "$HEALTH_URL" 2>/dev/null)" || true
  # 401 = live vLLM rejecting the keyless probe; 200 = live vLLM without auth.
  # 000/5xx = tunnel or backend dead.
  [ "$code" = "401" ] || [ "$code" = "200" ]
}

stop_child() {
  if [ -n "$CHILD_PID" ]; then
    kill "$CHILD_PID" 2>/dev/null || true
    wait "$CHILD_PID" 2>/dev/null || true
    CHILD_PID=""
  fi
}

on_term() { log "signal received — stopping child"; stop_child; exit 0; }
trap on_term TERM INT

start_child() {
  local node="$1"
  log "starting autossh: -L $LOCAL_PORT:$node.lis-lab.fr:$SERVICE_PORT via $SMS_HOST"
  "$AUTOSSH" -M 0 -N \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    -o ExitOnForwardFailure=yes \
    -o ConnectTimeout=10 \
    -o GSSAPIAuthentication=no \
    -o PreferredAuthentications=publickey \
    -o StrictHostKeyChecking=accept-new \
    -L "$LOCAL_PORT:$node.lis-lab.fr:$SERVICE_PORT" \
    "$SMS_USER@$SMS_HOST" &
  CHILD_PID=$!
  printf '%s\n' "$node" > "$STATE_DIR/node"
}

TARGET="$(resolve_node || true)"
if [ -n "$TARGET" ]; then
  log "resolved $TARGET at startup"
  start_child "$TARGET"
else
  log "WARN: cannot resolve node at startup (job pending? SMS down?); retrying in loop"
fi

fails=0
cooldown=0
while sleep "$CHECK_INTERVAL"; do
  child_alive=0
  if [ -n "$CHILD_PID" ] && kill -0 "$CHILD_PID" 2>/dev/null; then child_alive=1; fi

  if [ "$child_alive" -eq 1 ] && healthy; then
    # Migration watch: the tunnel is up, but is it pointing at the CURRENT node?
    node="$(resolve_node || true)"
    if [ -n "$node" ] && [ "$node" != "$TARGET" ]; then
      log "MIGRATED ${TARGET:-<none>} -> $node — rebuilding tunnel"
      stop_child
      start_child "$node"
      TARGET="$node"
    fi
    if [ "$fails" -ne 0 ]; then log "endpoint recovered"; fi
    fails=0
    # cooldown exists ONLY to space out resolve retries after a resolve failure
    # (review P2, 2026-12-17): a stale cooldown would otherwise delay the next
    # rebuild by RESOLVE_COOLDOWN_CHECKS cycles after recovery.
    cooldown=0
    continue
  fi

  fails=$((fails + 1))
  log "tunnel unhealthy (child_alive=$child_alive, x$fails)"
  if [ "$fails" -lt "$FAIL_THRESHOLD" ]; then continue; fi
  if [ "$cooldown" -gt 0 ]; then cooldown=$((cooldown - 1)); continue; fi

  node="$(resolve_node || true)"
  if [ -z "$node" ]; then
    log "resolve failed — cooling off ~$((RESOLVE_COOLDOWN_CHECKS * CHECK_INTERVAL))s"
    fails=0
    cooldown="$RESOLVE_COOLDOWN_CHECKS"
    continue
  fi
  if [ "$node" != "$TARGET" ]; then
    log "MIGRATED ${TARGET:-<none>} -> $node — rebuilding tunnel"
  else
    log "node unchanged ($node) — rebuilding tunnel (dead child or stale forward)"
  fi
  stop_child
  start_child "$node"
  TARGET="$node"
  fails=0
done
