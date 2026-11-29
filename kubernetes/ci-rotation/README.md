# ci-rotation — fondations du pipeline de rotation (PR-1)

But : socle d'identité et de registre pour la rotation planifiée des credentials
machine Harbor/Reposilite. **PR-1 ne contient aucun CronJob et ne mute aucun cycle
de vie de credential** — simple préparation, rollback = revert du commit.

## Contenu
- `namespace.yaml` / `serviceaccount.yaml` : namespace et SA dédiés au futur job.
- `fanout-registry-configmap.yaml` : registre non sensible « credential logique →
  clés Vault → destinations GitHub (org/repo) → sources gopass transitoires ».
  Consommé en lecture par PR-3 (job de rotation) et PR-4 (CronJob + alerting).
- App régie par l'ApplicationSet `kubernetes-manifests` (voir
  `bootstrap/appset-manifests.yaml`, entrée `kubernetes/ci-rotation`).

## Identité Vault (créée hors-git, cf. mandat PR-1)
- Policy Vault `ci-rotation` : read/update sur `secret/data/harbor`,
  `secret/data/reposilite`, `secret/data/rotation` — RIEN d'autre.
- Rôle AppRole `ci-rotation` (mount `approle`) : patron calqué sur le rôle ESO
  `vault-approle`, `token_type=service`.
- Secret k8s `ci-rotation/vault-ci-rotation-approle` (clés `role-id`, `secret-id`) :
  créé par `kubectl` hors git. **Règle : le `secret-id` ne vit JAMAIS dans git.**
- État : `secret/rotation/state` (kv v2) — squelette `phase=idle` posé par PR-1.

## Consistance PR-3/PR-4
PR-3 lira ce ConfigMap + le secret d'AppRole, écrira `secret/rotation/state`,
poussera les valeurs vers GitHub via l'API (org + repos listés). PR-4 ajoutera
CronJob + heartbeat/alerting. Aucun des deux ne doit modifier ce registre sans
PR dédiée (la registry est le contrat de fan-out).
