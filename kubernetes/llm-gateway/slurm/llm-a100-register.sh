#!/usr/bin/env bash
# llm-a100-register.sh — exposer un serveur vLLM lancé sur un job SLURM
# (partition `ouranos`, A100 mobile d'un node à l'autre) derrière la passerelle
# LiteLLM du cluster k3s, SANS connaître d'avance le node alloué.
#
# Principe (enregistrement auto côté job, pattern « registration ») :
#   job SLURM (node N alloué) → vLLM sur N:PORT → POST /model/new vers la
#   passerelle (http://10.2.248.31:4000 — litellm en hostNetwork sur le
#   plan de contrôle, joignable depuis le LAN du labo) avec
#   api_base=http://<IP_du_node>:<PORT>/v1. Les consommateurs (Open WebUI,
#   CI) ne voient qu'un endpoint stable : litellm.llm-gateway.svc:4000.
#
# Enregistrement en MÉMOIRE (pas de DB sur ce litellm) : il disparaît si la
# passerelle redémarre → une boucle d'heartbeat le re-crée si absent.
# Au exit du job (fin, cancel, préemption), un trap supprime le modèle.
#
# Prérequis côté job :
#   LITELLM_URL=http://10.2.248.31:4000       # ou http://compute-lsis-2.lis-lab.fr:4000
#   LITELLM_MASTER_KEY=***                       # Vault secret/llm-gateway key litellmMasterKey (gopass/vault, jamais commité)
#   jq ou python3 dispo sur le node (python3 utilisé ici).
#
# Usage A — wrapper complet (démarre le backend, le registre, le surveille) :
#   ./llm-a100-register.sh serve --model qwen-a100 --port 8002 -- \
#       python -m vllm.entrypoints.openai.api_server --model /models/qwen --port 8002
# Usage B — backend déjà lancé ailleurs, juste la registration :
#   ./llm-a100-register.sh register --model qwen-a100 --port 8002
set -euo pipefail

LITELLM_URL="${LITELLM_URL:-http://10.2.248.31:4000}"
HEARTBEAT_SECS="${HEARTBEAT_SECS:-300}"
MODEL=""; PORT="8002"; CMD=()

while [ $# -gt 0 ]; do
  case "$1" in
    serve|register) MODE="$1"; shift ;;
    --model) MODEL="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --) shift; CMD=("$@"); break ;;
    *) echo "argument inconnu: $1" >&2; exit 2 ;;
  esac
done
[ -n "${MODEL:-}" ] || { echo "--model requis" >&2; exit 2; }
NODE_IP="$(hostname -I | awk '{print $1}')"
API_BASE="http://${NODE_IP}:${PORT}/v1"

_register() {
  local resp
  resp=$(curl -sf -X POST "$LITELLM_URL/model/new" \
    -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" -H 'Content-Type: application/json' \
    -d "{\"model_name\":\"${MODEL}\",\"litellm_params\":{\"model\":\"hosted_vllm/${MODEL}\",\"api_base\":\"${API_BASE}\"}}") \
    || { echo "[register] échec POST /model/new (passerelle injoignable ?)" >&2; return 1; }
  MODEL_ID=$(printf %s "$resp" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("model_id",""))')
  echo "[register] $MODEL -> $API_BASE (model_id=$MODEL_ID)"
}
_present() {
  curl -sf -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" "$LITELLM_URL/v1/models" \
    | grep -q "\"id\":\"$MODEL\""
}
_unregister() {
  [ -n "${MODEL_ID:-}" ] && curl -s -X POST "$LITELLM_URL/model/delete" \
    -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" -H 'Content-Type: application/json' \
    -d "{\"model_id\":\"$MODEL_ID\"}" >/dev/null || true
  echo "[register] retiré: $MODEL"
}
trap _unregister EXIT

if [ "${MODE:-register}" = serve ]; then
  [ ${#CMD[@]} -gt 0 ] || { echo "commande backend manquante après --" >&2; exit 2; }
  "${CMD[@]}" & BACKEND_PID=$!
  for i in $(seq 1 120); do
    curl -sf "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1 && break
    kill -0 $BACKEND_PID || { echo "[serve] backend mort au démarrage" >&2; exit 1; }
    sleep 5
  done
fi
_register

# heartbeat : re-registration si la passerelle a redémarré (purge mémoire).
( while :; do
    sleep "$HEARTBEAT_SECS"
    _present || { echo "[heartbeat] modèle absent — re-registration"; _register || true; }
  done ) & HB_PID=$!

if [ "${MODE:-register}" = serve ]; then
  wait $BACKEND_PID
  kill $HB_PID 2>/dev/null || true
else
  wait $HB_PID
fi
