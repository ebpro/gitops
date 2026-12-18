#!/usr/bin/env bash
#
# resolve-ouranos-node.sh — print the SLURM node currently running the
# ouranos vLLM job (OPS-24).
#
# Contract (OPS-24, Fix scope): squeue --name=qwen-vllm -t R -o %N
# --noheader | head -1. compute-lsis-2 has NO squeue/sbatch binaries
# (measured 2026-12-17), so the query runs over ssh on the SMS
# (sms.lis-lab.fr), same pattern as the Mac pm2 watchdog in ~/.dotfiles.
#
# Semantics:
#   -t R   only RUNNING jobs — a PENDING job has no node yet, and pointing
#          the tunnel at a stale node is exactly the bug OPS-24 closes.
#   stdout is EITHER a bare node name (exit 0) OR nothing (exit 3).
#   Diagnostics go to stderr, so "$(resolve-ouranos-node.sh)" is pipeline-safe.
#
# ssh auth: publickey only. GSSAPIAuthentication=no is load-bearing: from some
# execution contexts (agent sandboxes) the GSSAPI attempt stalls ~15-20 s before
# failing (measured 2026-12-17, OPS-24 T2), which blows the resolve budget and
# makes watchdogs rebuild tunnels mid-auth. publickey is the intended method.
#
# Env overrides (test seams): OURANOS_SMS_USER, OURANOS_SMS_HOST,
# OURANOS_JOB_NAME, OURANOS_SSH_CONNECT_TIMEOUT, OURANOS_SSH_TOTAL_TIMEOUT.
set -u

SMS_USER="${OURANOS_SMS_USER:-emmanuel.bruno}"
SMS_HOST="${OURANOS_SMS_HOST:-sms.lis-lab.fr}"
JOB_NAME="${OURANOS_JOB_NAME:-qwen-vllm}"
SSH_CONNECT_TIMEOUT="${OURANOS_SSH_CONNECT_TIMEOUT:-10}"
SSH_TOTAL_TIMEOUT="${OURANOS_SSH_TOTAL_TIMEOUT:-25}"

log() { printf '%s resolve-ouranos-node: %s\n' "$(date '+%F %T')" "$*" >&2; }

case "${1:-}" in
  -h|--help)
    cat <<EOF
Usage: $(basename "$0")
Prints the node running job '$JOB_NAME' (RUNNING only) on stdout.
Env overrides: OURANOS_SMS_USER, OURANOS_SMS_HOST, OURANOS_JOB_NAME,
  OURANOS_SSH_CONNECT_TIMEOUT (default 10), OURANOS_SSH_TOTAL_TIMEOUT (default 25).
Exit codes: 0 = node printed; 2 = bad usage; 3 = resolution failed
  (job not RUNNING, SMS unreachable, or unexpected output).
EOF
    exit 0
    ;;
  "") ;;
  *) log "unknown argument: $1 (see --help)"; exit 2 ;;
esac

out="$(timeout "$SSH_TOTAL_TIMEOUT" ssh \
  -o BatchMode=yes \
  -o GSSAPIAuthentication=no \
  -o PreferredAuthentications=publickey \
  -o ConnectTimeout="$SSH_CONNECT_TIMEOUT" \
  -o StrictHostKeyChecking=accept-new \
  "$SMS_USER@$SMS_HOST" \
  "squeue --name='$JOB_NAME' -t R -o %N --noheader 2>/dev/null" 2>/dev/null \
  | head -n1 | tr -d '[:space:]')"

if [[ "$out" =~ ^node[0-9]+$ ]]; then
  printf '%s\n' "$out"
else
  log "resolution failed: job '$JOB_NAME' not RUNNING or SMS unreachable (got: '${out:-<empty>}')"
  exit 3
fi
