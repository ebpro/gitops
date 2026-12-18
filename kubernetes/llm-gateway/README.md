# llm-gateway (LiteLLM)

Passerelle OpenAI-compatible unique pour les LLM. Consommateurs : Open WebUI
(`OPENAI_API_BASE_URL=http://litellm.llm-gateway.svc:4000/v1`), CI, agents.

## Topologie

- 1 replica, **hostNetwork** sur `compute-lsis-2` (nodeSelector hostname) →
  joignable **des hôtes du labo** sur `http://10.2.248.31:4000` (hostNetwork
  bypass les CiliumNetworkPolicies ; l'accès est filtré par la clé master,
  pas par le réseau — reste en LAN). En cluster : `litellm.llm-gateway.svc:4000`.
- Clés : Vault `secret/llm-gateway` (`litellmMasterKey`, `vllmApiKey`,
  `lisLabApiKey`) → ESO → Secret. Jamais commitées.
- Backends **statiques** : `configmap.yaml` (compute-lsis-1:8002, localhost:8001,
  chat.lis-lab.fr).

## Backends mobiles (SLURM / partition `ouranos`, A100)

Le node alloué par SLURM changeant à chaque job, on n'écrit **aucune** IP fixe
dans le configmap : le job **s'enregistre lui-même** dans la passerelle.

```
job sbatch (ouranos, gres=gpu)           k3s
  vllm :8002 sur le node alloué  ──POST /model/new──▶  litellm :4000
  trap EXIT                      ──POST /model/delete─▶  (memory-only)
  heartbeat 300 s                ── GET /v1/models ───▶  re-registre si absent
```

Utiliser `slurm/llm-a100-register.sh` (wrapper `serve` ou simple `register`)
avec `LITELLM_URL` + `LITELLM_MASTER_KEY` repris du Vault/gopass dans
l'environnement du job. Enregistrations = **en mémoire** : un restart de la
passerelle les efface, l'heartbeat les restaure sous 5 min ; pas de DB à gérer.

## Limites connues / décisions

- `hostNetwork` + `localhost:8001` dans le configmap = un backend vLLM posé
  sur l'hôte compute-lsis-2 lui-même ; si ce backend n'existe plus, retirer
  son entrée (le gateway démarre quand même, le modèle répond 500 à l'usage).
- Pas de Redis/DB litellm : Volontaire (mono-replica, configs éphémères).

Historique : remis à 1 réplica 2026-12-10 (décision capacité `280ba50` levée
par l'opérateur, avec l'A100 ouranos en backend dynamique).
