#!/usr/bin/env bash
#
# probe-embeddings.sh — OPS-113 probe for the OpenAI-compatible
# /v1/embeddings endpoint consumed by the knowledge-base sync.
#
# WHY (ticket OPS-113, 2027-01-01):
#   The documented endpoint (compute-lsis-1:8003, bge-m3) and its practical
#   replacement (compute-lsis-1:1234, LM Studio nomic-embed-text-v1.5) were
#   BOTH measured down (connection refused, 2027-01-01). No service definition
#   for either lives in any repo — the owner process runs on compute-lsis-1
#   outside GitOps. This probe is the repeatable check that the endpoint is
#   (back) up and that the embedding dimension is MEASURED (length of the
#   returned vector), never assumed — the 768 declared in the stale global
#   codebase-index.json stays unverified until a vector is actually returned.
#
# WHAT IT PROVES (OPS-113 DoD):
#   1. GET /v1/models      -> HTTP 200 + model ids (ids are not secrets)
#   2. POST /v1/embeddings -> HTTP 200 + vector LENGTH + L2 norm + model id.
#      The vector itself is NEVER printed — only its length and norm.
#
# USAGE:
#   ./probe-embeddings.sh                        # default endpoint (:1234)
#   EMBEDDINGS_URL=http://host:port/v1 ./probe-embeddings.sh
#   EMBEDDINGS_API_KEY=... ./probe-embeddings.sh # bearer key, never printed
#   ./probe-embeddings.sh --model <id>           # pin the model id
#   ./probe-embeddings.sh --url http://h:1234/v1 # override endpoint
#
# Portable bash+curl+python3: runs from the session host (compute-lsis-2)
# AND from inside a pod (kubectl cp + kubectl exec) for the k3s-side leg.
#
# KEY HANDLING: the bearer key is read ONLY from $EMBEDDINGS_API_KEY (falling
# back to no Authorization header — LM Studio accepts keyless). It is never
# echoed, logged, or written anywhere. Populate at the call site from the
# secret store, e.g. EMBEDDINGS_API_KEY="$(gopass cat <path>)".
#
# TIMEOUTS (repo command-timeout discipline): every network call carries
# --connect-timeout and --max-time. The embeddings call allows a slow first
# hit (model cold-load) via EMBEDDINGS_MAX_TIME (default 60s).

set -euo pipefail

CONNECT_TIMEOUT="${EMBEDDINGS_CONNECT_TIMEOUT:-5}"
MAX_TIME="${EMBEDDINGS_MAX_TIME:-60}"
URL="${EMBEDDINGS_URL:-http://compute-lsis-1.lis-lab.fr:1234/v1}"
MODEL="${EMBEDDINGS_MODEL:-}"
PROBE_TEXT="${EMBEDDINGS_PROBE_TEXT:-OPS-113 embedding probe}"

while [ $# -gt 0 ]; do
  case "$1" in
    --model) MODEL="${2:?--model needs a value}"; shift 2 ;;
    --url)   URL="${2:?--url needs a value}"; shift 2 ;;
    -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

command -v curl >/dev/null || { echo "curl required" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 required" >&2; exit 1; }

# Empty-array expansion safe under `set -u` on every bash version.
auth_args=()
if [ -n "${EMBEDDINGS_API_KEY:-}" ]; then
  auth_args=(-H "Authorization: Bearer ${EMBEDDINGS_API_KEY}")
fi

where="(host)"
[ -n "${KUBERNETES_SERVICE_HOST:-}" ] && where="(pod)"
echo "== OPS-113 embeddings probe =="
echo "endpoint : ${URL}"
echo "from     : $(hostname) ${where}"
echo "key      : $([ -n "${EMBEDDINGS_API_KEY:-}" ] && echo 'bearer (from env, not printed)' || echo 'none (keyless)')"

# --- 1/2: models ------------------------------------------------------------
models_body="$(mktemp)"
models_code="$(curl -sS -o "$models_body" -w '%{http_code}' \
  --connect-timeout "$CONNECT_TIMEOUT" --max-time 20 \
  ${auth_args[@]+"${auth_args[@]}"} "${URL}/models" 2>/dev/null)" || models_code="000"
echo
echo "[1/2] GET /v1/models -> HTTP ${models_code}"
if [ "$models_code" != "200" ]; then
  echo "  FAIL: expected 200. Body (truncated): $(head -c 200 "$models_body" 2>/dev/null || true)"
  rm -f "$models_body"
  exit 1
fi
model_ids="$(python3 - "$models_body" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
ids = [m.get("id", "?") for m in d.get("data", [])]
print(",".join(ids) if ids else "(none)")
PY
)"
echo "  models: ${model_ids}"
rm -f "$models_body"

if [ -z "$MODEL" ]; then
  MODEL="$(printf '%s' "$model_ids" | cut -d, -f1)"
  if [ "$MODEL" = "(none)" ] || [ -z "$MODEL" ]; then
    echo "FAIL: endpoint served no model id" >&2
    exit 1
  fi
fi
echo "  using model: ${MODEL}"

# --- 2/2: embeddings ----------------------------------------------------------
emb_body="$(mktemp)"
payload="$(python3 -c 'import json,sys; print(json.dumps({"model": sys.argv[1], "input": sys.argv[2]}))' "$MODEL" "$PROBE_TEXT")"
emb_code="$(curl -sS -o "$emb_body" -w '%{http_code}' \
  --connect-timeout "$CONNECT_TIMEOUT" --max-time "$MAX_TIME" \
  ${auth_args[@]+"${auth_args[@]}"} \
  -H 'Content-Type: application/json' \
  -d "$payload" "${URL}/embeddings" 2>/dev/null)" || emb_code="000"
echo
echo "[2/2] POST /v1/embeddings (model=${MODEL}) -> HTTP ${emb_code}"
if [ "$emb_code" != "200" ]; then
  echo "  FAIL: expected 200. Body (truncated): $(head -c 200 "$emb_body" 2>/dev/null || true)"
  rm -f "$emb_body"
  exit 1
fi
python3 - "$emb_body" <<'PY'
import json, math, sys
d = json.load(open(sys.argv[1]))
vec = d["data"][0]["embedding"]
norm = math.sqrt(sum(x * x for x in vec))
print(f"  DIMENSION (vector length) : {len(vec)}")
print(f"  L2 norm                   : {norm:.6f}")
print(f"  model returned            : {d.get('model', '?')}")
PY
rm -f "$emb_body"
echo
echo "PASS: endpoint reachable, dimension MEASURED above — record it, never assume it."
