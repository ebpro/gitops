# cache-server — résilience SPOF : évaluation et décision (OPS-64)

> Document OPS-64 (2026-12-26). Spike lancé par la ruling OPS-57 (2026-12-21).
> Compagnon de `docs/cache-server.md` (OPS-62, branche `agent/OPS-62`, non fusionnée au 2026-12-26) :
> ce document ne remplace pas la posture SPOF y documentée — il tranche la question « faut-il
> durcir, comment, et quand ».

## 1. Objet et correction d'une prémisse du ticket

Le ticket OPS-64 (faits OPS-57, 2026-12-21) posait : « Cold fallback works (cost = re-download /
upstream sync) ». **Cette prémisse est incorrecte en l'état** (analyse OPS-62 §4, vérifiée
2026-12-22) :

- il n'existe **aucun fallback runtime** : l'URL du cache est fixe au niveau du scale-set ; si le
  cache-server est injoignable pendant un job, rien ne bascule vers le cache GitHub hébergé ;
- le step cache de `ci-shareable-maven.yml` (gh-actions-shared-java) n'a **pas de
  `continue-on-error`** → une erreur de restore remonte en `core.setFailed` → **le job échoue** ;
- le seul fallback est **configurationnel** : retirer la variable des 4 scale-sets (rollback git)
  ramène le runner au comportement stock. Le « cold fallback cost » (NVD 10–30 min, `~/.m2`
  re-téléchargé — OPS-57) est le coût d'un runner **non câblé**, pas d'une panne du cache-server.

Conséquence pour la décision : la posture « accept SPOF » doit inclure le mécanisme de fallback
(rollback config ± `continue-on-error`), pas seulement un constat.

## 2. État vérifié (2026-12-26, lectures read-only)

| Fait | Preuve |
|---|---|
| 1 réplica, stratégie `Recreate`, pas d'affinity/nodeSelector ; ressources 100m/256Mi → 500m/512Mi | `kubectl get deploy cache-server -n ci -o jsonpath` (2026-12-26) |
| PVC RWO `local-path` 5Gi ; PV reclaim **Delete** sur `/var/lib/rancher/k3s/storage/pvc-…ci_cache-server-data` (compute-lsis-2) | `kubectl get pvc/pv -n ci` + `kubernetes/ci/cache-server-pvc.yaml` |
| Image digest-pinned `ghcr.io/falcondev-oss/github-actions-cache-server@sha256:58bc6ae6…` — **multi-arch** linux/amd64 + linux/arm64 | manifest OCI via `ghcr.io/v2` (2026-12-26) |
| Config : `STORAGE_DRIVER=s3` (Garage `actions-cache`), `DB_DRIVER=sqlite` (`/data/cache.db`), cap 10 GiB, issuer OIDC épinglé | `kubernetes/ci/cache-server-configmap.yaml` (OPS-62, `3c51464`) |
| **Inertie mesurée** : `cache_requests_total{hit}=0`, `{miss}=0`, `cache_uploads_total=0`, `cache_storage_bytes=0` — depuis le déploiement (2026-10-01, 86 j) | `:3000/metrics` via `kubectl exec` (2026-12-26) |
| Index `/data/cache.db` = 94 208 octets, daté du 1er octobre ; `du /data` = 100 Ko | `kubectl exec` (2026-12-26) ; OPS-57 : bucket `actions-cache` = 0 objets (2026-12-21) |
| Pod courant : 0 restart / 4 j 21 h, sur compute-lsis-2. Historique : 11 restarts / 81 j (OPS-57) | `kubectl get pod -n ci` (2026-12-26) |
| Garage : `garage-0` (StatefulSet 1 réplica, `dxflrs/amd64_garage:v2.3.0`), PVC data 20Gi + meta 5Gi `local-path-hdd` sur /mnt/hdd — **même nœud** | `kubectl get sts,pvc -n garage` (2026-12-26) |
| Chaîne entière épinglée à compute-lsis-2 : pod cache + PVC + garage-0 | combinaison des lignes ci-dessus |
| Câblage : 4 scale-sets (org/arm/large/ai-review) portent `ACTIONS_RESULTS_URL=http://cache-server.ci.svc:3000/` ; le fork upstream lit `CUSTOM_ACTIONS_RESULTS_URL` | grep `helm/releases/arc/` + doc upstream + OPS-62 §1 — **hypothèse** (pas un fait vérifié) : `CUSTOM_ACTIONS_RESULTS_URL` a 0 occurrence dans le repo (grep 2026-12-26) ; l'inertie mesure prouve « jamais correctement câblé » plutôt que « jamais utilisé » — le path complet n'a jamais vu de trafic réel ; première preuve = cutover OPS-62 inc-2, à instrumenter (`cache_requests_total` > 0) |
| Capacité : garage DataAvail 517 GiB (contexte ticket) ; bucket `actions-cache` 20Gi ; cap 10 GiB = 50 % ; éiction LRU vers 90 % ; purge > 90 j | ticket OPS-64 + OPS-62 §3 |

## 3. Analyse du SPOF — ce qui casse vraiment

Points de défaillance uniques, par ordre d'impact :

1. **Le nœud compute-lsis-2** — pod cache-server, PVC (local-path = lien de nœud) et garage-0 y
   sont épinglés. Sa perte fait tomber la chaîne entière d'un coup.
2. **Le pod cache-server / l'index sqlite** — mono-écrivain, sur RWO ; une corruption d'index =
   perte de tout le cache (les objets Garage survivent mais orphelins — OPS-62 §4).
3. **garage-0, nœud unique** — le backend objets est lui-même un SPOF de même classe.

Rayon d'exploitation : **CI uniquement** (cache des 4 tiers ARC). Aucun impact production. Le cache
est reconstruisible (coût cold : OPS-57). Fréquence des pannes : rare et brève (restart pod =
secondes ; reboot nœud = minutes ; `Recreate` = tout rollout est un downtime).

**Aujourd'hui le SPOF est théorique** : service mesuré inerte (0 requête en 86 j). Il le devient le
jour où le câblage OPS-62 (inc-2) passe le cache en service.

## 4. Options évaluées

### A — Accepter le SPOF + posture documentée (statu quo formalisé)

- Effort : nul. Posture : OPS-62 §4 (en attente de fusion) + ce document.
- Fallback : configurationnel (rollback git de la variable des scale-sets). Complément recommandé :
  `continue-on-error: true` sur le step cache → une panne dégrade en cold build au lieu de tuer le
  job (décision ouverte OPS-62 §4 ; trade-off : cold Maven = minutes vs job rouge).
- Risque résiduel : une fois le cache en service, toute indisponibilité cache-server casse les jobs
  qui l'utilisent (sans `continue-on-error`) ; le nœud reste le SPOF de la chaîne.

### B — Migration DB sqlite → PostgreSQL (CNPG) + replicas — la recette HA upstream

- Upstream (doc officielle, consultée 2026-12-26) : `DB_DRIVER=postgres` → « Many » replicas,
  « Recommended for production » ; variables `DB_POSTGRES_DATABASE/HOST/PORT/USER/PASSWORD` (ou
  `DB_POSTGRES_URL`) ; migrations jouées au démarrage du serveur. Le guide ARC upstream : « pour
  plusieurs replicas du cache server, utilisez S3 + PostgreSQL » — le stockage est **déjà** S3.
- Pattern repo : `kubernetes/postgresql/link-shortener-ci-db.yaml` (Cluster + DatabaseRole + ESO,
  ns `ci`, backup Barman → `s3://backups` via `garage-backup-creds`, image
  `postgresql:18.4-system-trixie`).
- Surface du changement : ConfigMap (`DB_DRIVER=postgres` + `DB_POSTGRES_*` via secret ESO),
  Deployment (replicas 1→2, `Recreate`→`RollingUpdate`, retrait du PVC, anti-affinity pod),
  retrait de `cache-server-pvc.yaml`. Image multi-arch (mesurée) → replicas schedulables sur les
  deux nœuds **sous réserve de la toleration `kubernetes.io/arch=arm64:NoSchedule`** (lima-k3s-agent
  est tainted ; sans toleration les deux replicas restent sur compute-lsis-2 — cf. §6 étape 3).
- **Aucune migration de données** : cache inerte (0 objet, index de 94 208 octets) → démarrage à
  froid sur une base neuve. Le PVC a un reclaim `Delete` (mesuré) et ne contient que l'index → son
  retrait est sans perte ; les objets vivent dans Garage (S3), inchangés.
- Ce que B supprime : SPOF pod, mono-écrivain sqlite/corruption, épinglage nœud du RWO, downtime de
  rollout.
- Ce que B **ne supprime pas** : le SPOF garage-0 (backend objets) → la HA de bout en bout exige
  l'option D.
- Effort : faible — un ticket follow-up, quelques heures.

### C — Leader election — ÉCARTÉ (preuve)

- La doc consultée (`gha-cache-server.falcondev.io/database-drivers` + guide ARC, 2026-12-26)
  cantonne sqlite à « One » replica et **ne décrit aucun** mécanisme de leader election dans
  cache-server — claim d'absence fondée sur la consultation de ces pages, pas sur une preuve
  d'inexistence absolue ; la réponse HA upstream est postgres/mysql + replicas multiples. Il n'y a
  rien à configurer : l'option n'existe pas en amont.

### D — HA de bout en bout (garage multi-nœuds + cache-server HA) — HORS PÉRIMÈTRE

- Garage est mono-nœud par design (design A' : PVC sur /mnt/hdd de compute-lsis-2). Le passer en
  multi-nœuds exige 3 machines (le cluster en a 2) — projet d'infra, décision humaine séparée.
- Cité uniquement pour borner la décision : aucune option « cache-server » ne rend la chaîne
  SPOF-free tant que garage-0 est seul.

### Synthèse

| Critère | A accepter | B postgres + replicas | C leader election | D full HA |
|---|---|---|---|---|
| Support upstream | — | ✅ documenté | ❌ inexistant | — |
| Effort | nul | faible | — | élevé (3 machines) |
| Supprime le SPOF pod/sqlite | ❌ | ✅ | — | ✅ |
| Supprime le SPOF garage | ❌ | ❌ | — | ✅ |
| Bénéfice aujourd'hui (inerte) | — | nul | — | nul |
| Bénéfice une fois en service | panne = job rouge (ou cold si coe) | pannes rares/brèves | — | — |

## 5. Décision

**Accepter le SPOF pour l'instant (option A) et file l'option B en effort follow-up — à exécuter
AVANT la mise en service du cache ; dépendance board dure : le ticket B bloque OPS-62 inc-2.**

Raisonnement :

1. Service mesuré **inerte** (0 requête en 86 j, bucket vide) — avec la réserve §2 (l'inertie peut
   venir d'un câblage inopérant plutôt que d'un non-usage) ; la décision repose sur le coût futur
   faible et le rayon CI-only, pas sur l'usage courant. Durcir aujourd'hui serait du gold-plating.
2. Rayon d'exploitation CI-only, cache reconstruisible, pannes rares et brèves.
3. L'option B est peu coûteuse et sans migration de données **tant que le cache est vide** ; elle
   doit être fusionnée **avant** la mise en service du cache. Cette mise en service est un
   événement de cycle de vie identifié : l'arrivée de l'image runner OPS-62 (inc-2) exige la
   suppression/re-création de l'`AutoScalingRunnerSet` CR (commentaire
   `helm/releases/arc/org-scale-set-values.yaml:91-94`) — point de non-retour où B doit déjà être
   en place. D'où la dépendance board dure : le ticket B **bloque** OPS-62 inc-2. Réserve : B ne
   supprime pas le SPOF garage-0 (§4B) — le gate ne protège que l'index sqlite.
4. La prémisse « cold fallback » du ticket est corrigée (§1) : le fallback est configurationnel ;
   le levier de résilience le moins cher est le `continue-on-error` du step cache (décision ouverte
   OPS-62 §4) — à trancher et inscrire dans la checklist de cutover OPS-62 inc-2, avec le tripwire
   `cache_requests_total` > 0 comme preuve que le cache est réellement en service.

Posture documentée en attendant B (alignée sur OPS-62 §4) :

- cache-server = monopode assumé (cache = reconstruisible, CI-only) ;
- panne en service : job rouge au step cache (sans `continue-on-error`) → rollback git de la
  variable des scale-sets (fallback stock) ; ou cold build si `continue-on-error` adopté ;
- **jamais** : scaler > 1 réplica (sqlite RWO), supprimer le PVC sans vider Garage d'abord
  (règle valable hors fenêtre B — à jour : bucket vide, index de 94 Ko jetable, cf. §6 étape 4),
  exposer le Service hors du cluster (pas de TLS ; protections app-level = validation du token
  GitHub via issuer épinglé + MANAGEMENT_API_KEY pour l'API de management ; ingress déjà restreint
  par `cache-server-netpol.yaml` à `arc-runners`/host/remote-node).

## 6. Plan d'implémentation follow-up (option B)

Ticket à file sur le projet gitops (OPS) — **dépendance board dure : ce ticket bloque OPS-62
inc-2**, l'activation du cache exigeant la re-création de l'`AutoScalingRunnerSet` CR (cf. §5
raisonnement 3).
Git-only, ArgoCD réconcilie (Golden Rules).

1. **CNPG** `cache-server-db`, ns `ci` — `kubernetes/postgresql/cache-server-db.yaml` : Cluster
   (1 instance, 2Gi `local-path`, image `postgresql:18.4-system-trixie`, backup Barman →
   `s3://backups/cache-server-db` via `garage-backup-creds`, `enableSuperuserAccess: true`) +
   DatabaseRole `cacheserver` + ESO (Vault `secret/postgresql/cache-server`, pattern
   `link-shortener-ci-db.yaml`).
2. **ConfigMap** `cache-server` : `DB_DRIVER=postgres` + `DB_POSTGRES_HOST=cache-server-db-rw.ci.svc.cluster.local`,
   `DB_POSTGRES_PORT=5432`, `DB_POSTGRES_DATABASE`/`DB_POSTGRES_USER`/`DB_POSTGRES_PASSWORD` via le
   secret ESO (envFrom) ; **bump de l'annotation `checksum/config`** (règle OPS-62 : la config n'est
   lue qu'au démarrage du pod).
3. **Deployment** `cache-server` : `replicas: 2`, stratégie `RollingUpdate`, retrait du volume PVC
   `data` (`/data` peut rester un `emptyDir`), `podAntiAffinity` preferred + **toleration
   `kubernetes.io/arch=arm64:NoSchedule`** (pattern `helm/releases/arc/arm-scale-set-values.yaml:52-56`
   — sans elle les deux replicas restent épinglés sur compute-lsis-2, seul nœud non tainted ;
   image multi-arch vérifiée → le pod tourne sur lima-k3s-agent).
4. **Retrait** de `kubernetes/ci/cache-server-pvc.yaml` (PV reclaim `Delete` mesuré ; contenu =
   index de 94 208 octets jetable, cache inerte ; objets Garage intouchés).
5. **Validation** : 2 pods `Running` sur nœuds distincts ; un job de test fait bouger
   `cache_requests_total` ; rollout sans downtime (RollingUpdate) ; les deux Applications ArgoCD
   concernées repassent Synced/Healthy : `kubernetes/ci` (AppSet manifests) **et**
   `postgresql-manifests` (path `kubernetes/postgresql`, `bootstrap/app-postgresql.yaml` — c'est
   elle qui porte le nouveau Cluster CNPG).

Estimation : un ticket, effort faible (quelques heures). Risque principal : oubli du bump
`checksum/config` (la config ne serait pas re-lue) — couvert par l'étape 2.

## 7. Risques résiduels et points ouverts

- **garage-0 mono-nœud** : SPOF persistant tant que l'option D n'est pas décidée (hors périmètre
  OPS-64).
- **`docs/cache-server.md` (OPS-62) non fusionné** : la posture SPOF de référence vit sur la
  branche `agent/OPS-62` (commit `e48f69c`) ; ce document la complète, pas ne la remplace. **Pour
  le mergeur** : fusionner OPS-62 (ou inliner son §4 ici) avant ou avec OPS-64, sinon la posture
  citée est illisible depuis `main`.
- **`continue-on-error` du step cache** : décision ouverte (OPS-62 §4) — recommandé comme
  complément de posture au moment de la mise en service.
- **Écart de câblage** (`ACTIONS_RESULTS_URL` dans git vs `CUSTOM_ACTIONS_RESULTS_URL` lu par le
  fork) : domaine OPS-62 inc-2 ; cohérent avec l'inertie mesurée.
- Limite de vérification OPS-64 : le step cache de `ci-shareable-maven.yml` (repo Gitea séparé, API
  par authentification) n'a pas pu être re-vérifié indépendamment ici — la source est l'analyse
  OPS-62 §4.

## 8. Preuves (2026-12-26)

- `kubectl get deploy cache-server -n ci -o jsonpath` → replicas/strategy/resources/affinity/volumes (§2).
- `kubectl get pvc/pv -n ci` → RWO local-path 5Gi, reclaim Delete, chemin PV (§2).
- `kubectl exec deploy/cache-server -- wget -qO- http://localhost:3000/metrics` → 4 compteurs à 0 (§2).
- `kubectl exec deploy/cache-server -- du -sh /data; ls -la /data` → 100K, cache.db 94 208 octets daté Oct 1 (§2).
- `kubectl get sts,pvc -n garage` → garage-0, 20Gi + 5Gi local-path-hdd (§2).
- `kubectl get nodes` → compute-lsis-2 amd64 Ready, lima-k3s-agent arm64 Ready (§2).
- Manifest OCI `ghcr.io/v2/falcondev-oss/github-actions-cache-server/manifests/sha256:58bc6ae6…` → linux/amd64 + linux/arm64 (§2).
- Docs upstream (2026-12-26) : `gha-cache-server.falcondev.io/database-drivers` (sqlite = One, postgres/mysql = Many, « Recommended for production »), `…/database-drivers/postgres` (`DB_POSTGRES_*`), `…/guides/actions-runner-controller` (« S3 + PostgreSQL » pour plusieurs replicas), README org (le runner stock écrase l'URL du cache → fork requis).
- Git : `353351b` (câblage initial), `3c51464` (OPS-62 pin issuer + cap), `e48f69c` = `docs/cache-server.md` sur branche `agent/OPS-62` (non fusionnée).
- OPS-57 (2026-12-21) : 11 restarts / 81 j ; bucket 0 objets ; NVD cold 10–30 min.