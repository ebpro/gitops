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
- Backends **statiques** : `configmap.yaml` (localhost:8001 via tunnel SSH,
  chat.lis-lab.fr).

## Backends mobiles (SLURM / partition `ouranos`, A100)

**ÉTAT 2026-12-24 : BLOQUÉ** — le schéma d'enregistrement mobile ne fonctionne pas dans la topologie actuelle. Trois blocages indépendants mesurés :

1. **Réseau** : node09 → gateway `10.2.248.31:4000` = timeout ; nœud login SLURM → gateway = timeout. Seul le chemin inverse (login → node09:8000) fonctionne (c'est le chemin du tunnel SSH existant). L'enregistrement et le callback sont inaccessibles.

2. **Endpoint désactivé** : `POST /model/new` répond **500** — `STORE_MODEL_IN_DB` n'est pas positionné (confirmé absent du git + env live). La DB est câblée (DATABASE_URL), mais l'endpoint d'enregistrement est désactivé par défaut dans LiteLLM. La section ci-dessous décrivait un mode "memory-only, pas de DB" **incompatible** avec le fonctionnement réel de `/model/new` (qui exige le mode DB).

3. **Wrapper jamais invoqué** : le job A100 en production (SLURM 57268 `qwen-vllm`, RUNNING depuis 2026-12-17) est lancé par `run.sbatch` / `qwen38ctl`, qui **n'appellent jamais** `slurm/llm-a100-register.sh`.

**Chemin de remplacement aujourd'hui fonctionnel** : tunnel SSH `autossh` (PID utilisateur `bruno`, non géré par git, non-supervisé, meurt au reboot) depuis compute-lsis-2 vers node09:8000 ; entrée statique `localhost:8001` dans le configmap. Le backend répond et sert l'inférence (200 completions mesurées 2026-12-24).

Pour rendre l'enregistrement mobile viable, il faudrait : (a) nouvelles routes réseau SLURM ↔ k3s (hors repo, décision humaine/réseau), (b) activer `STORE_MODEL_IN_DB=true` dans deployment.yaml (hors Strict Scope OPS-3, sémantique DB-persisted), (c) câbler le wrapper dans le job SLURM (côté SLURM, hors repo).


## Limites connues / décisions

- `hostNetwork` + `localhost:8001` dans le configmap = backend vLLM via **tunnel SSH**
  (autossh, non géré par git, meurt au reboot) depuis compute-lsis-2 vers node09:8000 ;
  si le tunnel tombe, retirer l'entrée ou relancer le tunnel manuellement.
- Pas de Redis/DB litellm : Volontaire (mono-replica, configs éphémères).

Historique : remis à 1 réplica 2026-12-10 (décision capacité `280ba50` levée
par l'opérateur) ; le backend A100 ouranos est depuis **statique** (tunnel SSH +
entrée configmap) — l'enregistrement mobile SLURM étant bloqué, cf. section
« Backends mobiles » ci-dessus (OPS-3, 2026-12-24).
