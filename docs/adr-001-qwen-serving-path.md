# ADR-001 — Voie de serve qwen : SLURM + gateway LiteLLM mobile ; pod k3s différé

- **Statut** : Accepted (adopté le 2026-12-19 — merge PR #55, `5439ef2`)
- **Date** : 2026-12-12
- **Tickets** : OPS-2 (décision ici), OPS-3 (restant technique), lane modèles = miroir SLQ
- **Note de convention** : premier ADR du repo — les suivants suivront `docs/adr-NNN-<slug>.md`.

## Contexte

OPS-2 (ex-GOV-28, migré 2026-12-12) portait : « migrer l'inférence qwen (vLLM sous
PM2, hors cluster) vers un pod k3s via ArgoCD ». Depuis, la lane a réellement
évolué et le contexte matériel doit être mesuré, pas supposé.

## Faits motiver (mesurés 2026-12-12, machine 2)

1. **Zéro GPU dans le cluster** — sondes `kubectl get nodes -o json` : aucune
   capacité `nvidia.com/*` sur `compute-lsis-2` ni `lima-k3s-agent` ; aucun
   DaemonSet device plugin ; aucun RuntimeClass GPU. Un pod d'inférence GPU est
   physiquement impossible sans raccordement matériel préalable.
2. **L'A100-80G de la flotte est côté SLURM** (partition `ouranos`,
   `--gres=gpu:a100-80:1`, gestion `sms.lis-lab.fr`) — hors périmètre k3s/ArgoCD.
3. **La voie mobile est déjà vivante et outillée en git** :
   `kubernetes/llm-gateway/slurm/llm-a100-register.sh` — le job SLURM
   s'enregistre lui-même dans la gateway (POST `/model/new` au boot, trap EXIT
   → `/model/delete`, heartbeat 300 s avec re-registre). Le problème propre au
   pod (« le nœud alloué change à chaque job ») est déjà résolu par cette voie.
4. **Les consommateurs sont déjà basculés sur la gateway** : opencode routé via
   litellm in-cluster (`12752b0`), exposition LAN-only `litellm.ebruno.fr`
   (`f57676f`), Open WebUI en `http://litellm.llm-gateway.svc:4000/v1`.
5. **La voie PM2 d'origine n'est plus lisible** : le process tournait sur un hôte
   hors cluster non joignable par les sessions agent ; l'entrée statique
   résiduelle `qwen3.8-27b @ localhost:8001` du configmap gateway est auditée
   dans OPS-3 (retrait ou justification par preuve).
6. **Un pod k3s GPU exigerait, avant tout YAML** : nœud GPU raccordé,
   nvidia-container-toolkit + device plugin + runtime class au niveau host —
   hors GitOps par précédent structurel (Cilium lui-même non adoptable par
   ArgoCD, ruling AGENTS.md 2026-11-12) et hors budget (décision d'achat).
7. **CPU-only dans le cluster ?** 58–98 GiB allocatable, mais un qwen-27B en
   inférence CPU sur ces nœuds = latence inacceptable pour du serve interactif :
   démo trompeuse, écartée.

## Décision

La voie de serve pour l'inférence qwen (toutes versions) est **SLURM (A100) +
enregistrement mobile dans la gateway LiteLLM du cluster**. Le **pod k3s
d'inférence GPU est différé** sine die, jusqu'à l'existence réelle d'un nœud GPU
raccordé et GO humain explicite (device plugin inclus). OPS-2 se clos sur cette
décision ; le reste technique de la lane converge dans **OPS-3**.

## Réponse au spike embarqué d'origine (« où vit la définition d'Application »)

Si un nœud GPU existe un jour, la place d'un workload de serve dans ce repo est :
- **entry dans `bootstrap/appset-helm.yaml`** (AppSet list-based, templates à
  `resources-finalizer`) + valeurs dans `helm/releases/<app>/values.yaml`
  servis par valueURL `?v=N` — le patron des ~25 apps helm ; ou
- **`kubernetes/<domaine>/`** piloté par `appset-manifests.yaml` (git-tree
  AppSet) pour des manifests purs, avec bump `?v=` comme levier de re-render.
- auto-sync : aucune particularité — la chaîne standard `gitops-platform` →
  AppSets → Applications (automated prune+selfHeal) suffit.
- Le vrai gate n'est pas GitOps : c'est host-level (toolkit + plugin + runtime
  class) + la décision matérielle.

## Conséquences

- (+) Aucune nouvelle pile à opérer ; l'A100 reste gérée par son resource
  manager naturel ; la gateway demeure le point d'entrée unique des consommateurs.
- (+) Séparation des lanes propre : cycle de vie modèle = SLQ ; exposition/
  routage = OPS ; plus de ticket « pod k3s » fantôme dans le backlog.
- (−) La dispo du serve dépend du SLURM `ouranos` (point unique de partition) —
  atténué par le heartbeat de re-registre et par des 502 clairs de la gateway
  quand aucun modèle n'est vivant.
- (−) La préemption/le multi-tenant de l'A100 restent régis par SLURM, hors vue
  du cluster : à garder en tête pour les alertes de latence du gateway.

## Validation

Preuves attachées au ticket OPS-2 : sorties de sonde des deux branches de mesure
(GPU capacity absente des deux nœuds ; voie mobile présente en git) + sha de cet
ADR mergé. Restant ouvert de la lane : OPS-3 (backends statiques de la gateway).

## Références

- `kubernetes/llm-gateway/README.md` (topologie + motif d'enregistrement mobile)
- `kubernetes/llm-gateway/slurm/llm-a100-register.sh`
- `ebpro/slurm-qwen3.8` (lane SLQ — vie du modèle sur A100)
- AGENTS.md : ruling non-adoption Cilium (précédent host-vs-GitOps)
