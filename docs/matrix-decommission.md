# Matrix (Synapse + Element) → démantèlement — runbook

> Décision humaine 2026-12-04 : **suppression sèche immédiate** — pas de soak. Patron : nexus-decommission.md.
> Tout se fait par git, **zéro commande live** sur une ressource ArgoCD-managed ; les exceptions possibles sont des actes
> hors-git listés au §4, exécutables par l'humain seul. Recalculer les références `fichier:ligne` avant chaque geste.

## 0. Décision & preuves (mesurées dans la DB matrix-db, 2026-12-04)

- 70 MB ; **12 884 events** au total sur 3 rooms : room dominante **12 819 events dont 12 810 par le bot
  `@alertmanager`** (le bot était l'essentiel du trafic — la room servait à l'alerting, pas à des humains) et 9 events
  humains ; les deux autres rooms : 50 et 15 events. **0 média**. Dernier event 06:50 UTC = machine.
- Backups Barman **15/15 sains** — et pourtant le choix « sèche » emporte aussi leur purge (préfixe garage, §4) :
  contrairement au soak Barman 14 j de nexus-db, **rien ne survit**. Accepté par l'humain au vu de la composition.

## 1. État des lieux (grep sur le tip 2026-12-04)

- **12 fichiers dédiés** : 10 sous `kubernetes/matrix/` (6 synapse dont README, 4 element) +
  `kubernetes/postgresql/matrix-db.yaml` + `kubernetes/postgresql/synapse-oidc-external-secret.yaml`.
- **3 apps concernées** : `element` + `synapse` — déclarées par les entrées `bootstrap/appset-manifests.yaml:25-26`,
  et le template de l'AppSet porte `resources-finalizer.argocd.argoproj.io` (:41-42) → **leur retrait EST cascade**
  (loi du 3 déc. vérifiée sur nexus : le finalizer fait mourir les workloads, pas les orpheliner). La chaîne DB part
  par l'app vivante `postgresql-manifests` (`bootstrap/app-postgresql.yaml`) → **prune normal** — retirer des ressources
  d'une app vivante fonctionne, contrairement au retrait d'App.
- Le kustomization synapse inclut son ESO (`kubernetes/matrix/synapse/kustomization.yaml:5`) → **mort groupée**,
  pas d'orphelinat de secret dans la chaîne matrix.
- ESO/EI hors chaîne : **rien** (prouvé au grep `matrix|synapse` sur `kubernetes/`).

## 2. Vague 1 — FAITE (commit `f030e3b`, non poussée au moment de la rédaction du doc)

Ré-routage alerting AVANT la mort de synapse : default `receiver: matrix` → `famille-matrix`
(`helm/releases/kube-prometheus/values.yaml`), sub-routes + receivers `matrix`/`matrix-critical` retirés,
webhooks locaux `kubernetes/alertmanager/alertmanager-config/alertmanager-webhook.yaml` supprimés,
bump `?v=18→19` sur la valueURL (`bootstrap/appset-helm.yaml:83`, loi du cache ArgoCD).
**Gardien d'ordre : pousser la vague 1 et vérifier le routage famille live avant de pousser la vague 2.**

## 3. Vague 2 — À POUSSER, liste fermée dans cet ordre

| # | Commit | Contenu | Effet / gates |
|---|---|---|---|
| A | appset entries + `kubernetes/matrix/` | retirer `appset-manifests.yaml:25-26` + `git rm -r kubernetes/matrix/` (12 fichiers → les 10 dédiés matrix) | Apps `element`+`synapse` supprimées → **cascade** (finalizer §1). Gate : `grep -c "kubernetes/matrix" bootstrap/appset-manifests.yaml` = 0 ; YAML OK |
| B | chaîne DB | `git rm kubernetes/postgresql/matrix-db.yaml kubernetes/postgresql/synapse-oidc-external-secret.yaml` + bloc `matrix-db-backup` hors de `scheduled-backups.yaml:75-83` | App vivante `postgresql-manifests` → prune du Cluster CNPG (PVC 10Gi → local-path, cf §4) + ESO + ScheduledBackup. Gate : grep `matrix` dans kubernetes/postgresql/ = 0 |
| C | **quinet atomique** (un seul commit) | 2 ingress hors (`kubernetes/ingress/{synapse,element-web}-ingress.yaml`) ; client `synapse` hors des **deux** sources Keycloak (`kubernetes/keycloak-realm/platform-realm-configmap.yaml:1696` + `bootstrap/keycloak-reconciler/configmap.yaml:466-475`) ; sonde `sso-canary-synapse` hors (`sso-canary-probes.yaml:610`) ; sonde `edge-dns-matrix` hors (`fwd-dns-canary-probes.yaml:169`) ; module `dns-matrix` hors (`blackbox-exporter.yaml:102`) + **bump `configRevision` "3"→"4"** (`blackbox-exporter.yaml:199`) | Retirer l'un sans les autres = `SSOCanaryRedirectDrift`/`EdgeDnsCanary` critical contre une route morte (piège nexus §3.2 re-mesuré 2026-12-02 : blackbox ne recharge pas son CM à chaud — sans le bump, la sonde fantôme continue). Gate : 36 sondes → 34 (25 sso-canary → 24, 11 edge → 10), YAML OK |
| D | rangements | entrée allowlist synapse hors de `.gitleaks.toml:17-19` (dead path une fois le fichier disparu) ; entités `synapse`/`element`/`matrix-db` hors de `kubernetes/backstage-catalog/entities.yaml:603-625,846` ; ledger prose : AGENTS.md sections Matrix + bullet SSO-only → note historique, `docs/services.md`, et les commentaires **désormais faux** `fwd-dns-canary-alerts.yaml:7-9` + `sso-canary-alerts.yaml:7` (ils citent les receivers matrix/matrix-critical morts depuis la vague 1) | Aucun effet runtime. Gate : grep `matrix` résiduel = §5 uniquement |

## 4. Gestes hors-git obligatoires (exécutables par l'humain seul — non-exécutables par les agents)

- **Client Keycloak `synapse`** : le reconciler ne fait que **PUT les clients listés** — un client retiré du git
  **vit éternellement** dans le realm. DELETE via admin API (`/admin/realms/platform/clients/{id}`), preuve post-geste.
- **Préfixe garage `s3://backups/matrix-db`** : les 15 backups Barman sains sont purgés (décision §0). Vérifier aussi
  le Secret `matrix-backup-s3` — référencé `matrix-db.yaml:18-24`, **jamais défini en git** (hors-bande, classe
  nexus §2.3).
- **Leaves Vault** `secret/data/matrix/synapse` + `secret/data/oidc/synapse` : orphelins dès la vague 2 B.
- **PVC host dirs** des 2 volumes 10Gi sous `/var/lib/rancher/k3s/storage/` (synapse-data + matrix-db PGDATA) :
  local-path = deleter pod à la suppression du PVC ; **vérifier** qu'ils sont partis (sinon rm d'hôte).
- **DNS OVH** `matrix.ebruno.fr` + `element.ebruno.fr` : en bout de chaîne — un DNS orphelin sans route est un
  fantôme (cf. `harbor-api.ebruno.fr`).
- **acme.json** : rien à faire (les certs Traefik de ces hôtes sont inertes sans route/route morte).
- Secret **`alertmanager-matrix-token`** (ns `kube-prometheus`, consommé par les webhooks tués en vague 1,
  jamais défini en git — découvert à la vérification vague 1) : à supprimer hors-bande.

## 5. Ce qui survit — prouvé indépendant de synapse

- **Miroir famille** : `kubernetes/alertmanager/alertmanager-config/alertmanager-webhook-famille.yaml` —
  `MATRIX_SERVER=https://matrix.famillebruno.net:8443` (lignes 41, 226) : tiers domicilié, pas notre synapse.
- **Module `tcp-famillebruno`** + sa sonde (`fwd-dns-canary-probes.yaml:327`) + sa règle
  (« Relais matrix du domicile », `fwd-dns-canary-alerts.yaml:57`) : nommés matrix, **scopés domicile** — survivent.
- **`sso-canary-inverse`** : anti-cécité, sans lien avec synapse.
- **12ᵉ marqueur OIDC** (`platform-realm-configmap.yaml:2468`) = Gitea-IdP — loin de tout matrix.

## 6. Campagne OIDC — 11ᵉ marqueur : CLOS-PAR-SUPPRESSION

Le marqueur `synapse` (`platform-realm-configmap.yaml:1696`, littéral PENDING-ROTATION) perd sa cible : le relying
party meurt, la rotation n'a plus d'objet. Note honnête : **supprimer n'annule pas l'exposition historique** du
littéral dans l'historique git — mais supprime l'exploitabilité (plus de client qui l'accepte). La **fenêtre macaroon**
(AGENTS.md, condition sine qua non d'une rotation synapse) n'a plus jamais lieu d'être planifiée.

## 7. J+1 EXÉCUTÉ — mesuré 2026-12-04

Tout ce qui devait mourir est mort et chaque mort a sa sortie : app alertmanager-config Synced après `8bc1aa1` et le prune a emporté les 8 resources pendues (les 2 webhooks locaux + services + CM — ArgoCD les revendiquait via ANNOTATION de tracking-id, voir le bullet AGENTS.md du même jour) ; Secret `alertmanager-matrix-token` (114 d, hors-bande, jamais tracké) delete à la main ; `kubectl get pv | grep -iE 'synapse|matrix'` → AUCUN : local-path (reclaim Delete) a purgé les dossiers hôtes lui-même, la « purge PVC host dirs » du §4 est clos-sans-objet ; ns `synapse` + `element` supprimés à la main (vides, plus aucune App) ; routes `matrix.ebruno.fr`/`element.ebruno.fr` → 404 ; flotte `Probe` = 34, zéro résidu matrix/synapse ; CNPG `matrix-db` détruit par son opérateur (NotFound sur cluster/scheduledbackup/es) ; client Keycloak VIVANT `synapse` (id b22c4304-…) DELETE via kcadm realm master → ORACLE authorize `200 → 400` mesuré — le 11ᵉ marqueur est clos avec preuve live, et le realm (sans git) ne porte la trace que dans la présente section.

**Restent à faire (hors portée kubectl/git, ce jour)** : purge garage préfixe `s3://backups/matrix-db` ; suppression feuilles Vault `secret/data/matrix/synapse` + `secret/data/oidc/synapse` ; zones DNS OVH `matrix.ebruno.fr` + `element.ebruno.fr`.
