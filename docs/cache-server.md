# cache-server — cache d'actions GitHub pour runners self-hosted

> Document OPS-62 (2026-12-22), **aligné OPS-72 le 2026-12-30** (HA : 2 réplicas
> + index PostgreSQL — décision : `docs/cache-server-resilience.md`, OPS-64, option B).
> Source = le repo ; vérité vivante = le cluster.
> Service : `ghcr.io/falcondev-oss/github-actions-cache-server` v9.8.0 (fork
> maintenu, layout de runner identique au stock — voir OPS-62 / PR quarkus-ci-runner#24).

## 1. À quoi ça sert

Les runners self-hosted ARC (`ebpro-org`, `arm`, `large`, `ai-review`) tournent
les workflows des dépôts `ebpro`. Sans cache-server, `actions/cache` retombe sur
le cache hébergé GitHub (lent, limité, inadapté aux artefacts Maven volumineux).
Le cache-server fournit un cache S3 **interne** au cluster :

- **Index PostgreSQL** (depuis OPS-72, 2026-12-30) sur le Cluster CNPG
  `cache-server-db` (ns `ci`, 1 instance, 2Gi local-path, Barman →
  `s3://backups/cache-server-db`) — `DB_DRIVER: postgres`, host
  `cache-server-db-rw.ci.svc.cluster.local:5432`, base `cacheserver`.
  (Avant : index SQLite mono-fichier sur PVC RWO `cache-server-data` — état
  historisé §4.)
- **Objets** sur Garage (S3) — bucket `actions-cache`, endpoint
  `http://garage.garage.svc.cluster.local:3900`
- **API** `http://cache-server.ci.svc:3000` (ns `ci`), métriques sur `/metrics`

Câblage côté runner : variable d'environnement `CUSTOM_ACTIONS_RESULTS_URL`
(lue par le fork falcondev en début de job — log « Using custom Actions results
URL ») pointant sur l'API. Le runner stock **stock** ignore cette variable et
reste sur le cache GitHub hébergé (état inerte d'origine).

## 2. Topologie et sécurité

| Composant | Fichier git | Rôle |
|---|---|---|
| Deployment (2 réplicas, RollingUpdate maxUnavailable 0, anti-affinity pod, toleration arm64) | `kubernetes/ci/cache-server-deployment.yaml` | le serveur ; image épinglée par digest |
| Service `:3000` | `kubernetes/ci/cache-server-service.yaml` | point d'entrée cluster |
| Cluster CNPG `cache-server-db` + DatabaseRole `cacheserver` + ESO + ScheduledBackup 06:45 UTC | `kubernetes/postgresql/cache-server-db.yaml`, `kubernetes/postgresql/scheduled-backups.yaml` | index PostgreSQL (1 instance, 2Gi local-path) + creds DB (Vault `postgresql/cache-server`) + backup Barman (OPS-72) |
| ConfigMap (12 clés) | `kubernetes/ci/cache-server-configmap.yaml` | config non sensible |
| ExternalSecret | `kubernetes/ci/cache-server-external-secret.yaml` | creds Garage + MANAGEMENT_API_KEY depuis Vault `secret/ci/actions-cache-server` |
| NetworkPolicy (CiliumNetworkPolicy) | `kubernetes/ci/cache-server-netpol.yaml` | ingress : pods runner (`gha-runner-scale-set`) + entités host/remote-node sur `:3000` ; egress : kube-dns, garage `:3900`, CNPG `cache-server-db` `:5432` (OPS-72), GitHub Actions `:443` (JWKS issuer + fallback CIDR `140.82.112.0/20` — le cache DNS Cilium ne peuplait pas les FQDN, mesuré 2026-12-28) |

Durcissement pod : runAsNonRoot 1000, rootFS read-only, capabilities ALL drop,
seccomp RuntimeDefault, pas de token SA monté.

**Scoping (côté serveur, basé sur le token OIDC du job)** : chaque requête de
cache porte le token OIDC du job ; le serveur le vérifie contre les clés JWKS de
l'issuer (`ACTIONS_TOKEN_ISSUER` épinglé = `https://token.actions.githubusercontent.com`,
JWKS découvert dessus, audience volontairement non épinglée = vérification
sautée, `SKIP_TOKEN_VALIDATION` défaut false), lit les scopes repo + refs de
branche accordés, et applique les règles GitHub : un job sauvegarde vers sa
propre branche (PR → `refs/pull/<N>/merge`), restaure depuis sa branche + les
branches de base lisibles. Un job fork/PR **ne peut pas écrire** dans le cache
de la branche de base (précédent d'empoisonnement fd98fcb, ADR-023:20).

**Les caches ne sont ni signés ni chiffrés de bout en bout** (objets S3
extractables par quiconque a les creds Garage) → **jamais de secrets dans un
cache** (règle absolue, cf. plus haut).

## 3. Capacité et eviction

- `CACHE_MAX_SIZE_BYTES: "10737418240"` (10 GiB = 50 % du PVC data Garage 20Gi).
  Non défini = **illimité sur S3** (le driver S3 n'a pas de borne par défaut) —
  d'où le pin explicite.
- Éiction LRU vers 90 % du max après chaque finalize (comportement fork).
- `CACHE_CLEANUP_OLDER_THAN_DAYS: "90"` — purge des entrées-age.

## 4. Posture SPOF (honnête) — résolue côté pod par OPS-72, garage-0 reste

Jusqu'au 2026-12-30 le cache-server était un **monopode assumé** (1 réplica,
`Recreate`, index SQLite sur PVC RWO) : un cache expiré/rébuildable n'avait pas
besoin d'HA. L'évaluation OPS-64 (`docs/cache-server-resilience.md`, option B)
et l'implémentation OPS-72 ont supprimé les SPOF pod/index ; il en reste deux,
assumés. État vérifié 2026-12-30 post-sync (lectures read-only) : 2 réplicas
2/2 Ready, health `healthy`, CNPG `cache-server-db` Cluster in healthy state.

| Fait | Conséquence |
|---|---|
| 2 réplicas, `RollingUpdate` maxUnavailable 0, anti-affinity | rollout **sans downtime** ; plus de verrou PVC RWO ni d'épinglage nœud de l'index |
| Index PostgreSQL multi-écrivains (CNPG) | plus de mono-écrivain SQLite ni de corruption mono-fichier |
| `cache-server-db` = **1 instance** CNPG | l'index reste un SPOF **rétréci** : perte = perte des métadonnées (objets Garage orphelins, rebuild par cold runs) — atténué par Barman (RPO ≤ dernier backup 06:45 UTC), pas de réplica lecture |
| Garage : nœud unique `garage-0`, PVC data 20Gi | le backend objets **reste un SPOF** de même classe (option D OPS-64 = hors périmètre) |
| Cred DB via ESO `cache-server-db-credentials` (Vault `postgresql/cache-server`) | feuille Vault prérequis HITL : absente au seed initial (mesuré 2026-12-30) → fenêtre SecretSynced error + restarts, résorbée au seeding |
| Historique | 11 restarts / 81 jours avant l'incident OPS-62 (stabilité correcte pour un service idle) |

**Mode de panne RESTORE — ne pas surestimer le fallback.** Quand le cache-server
est injoignable pendant un job :

1. Le runner ne « retombe » pas silencieusement sur le cache GitHub hébergé :
   `CUSTOM_ACTIONS_RESULTS_URL` est fixe au niveau du scale-set ; l'absence de
   fallback runtime n'existe pas.
2. Le step cache de `ci-shareable-maven.yml` (gh-actions-shared-java) **n'a pas
   de `continue-on-error`** → les erreurs levées côté restore remontent en
   `core.setFailed` → **le job ÉCHOUE** (pas un cold build silencieux).
3. Le seul « fallback » est **configurationnel** : retirer la variable des
   scale-sets ramène le runner au comportement stock (cache GitHub hébergé).
   C'est un rollback git, pas une résilience runtime.

→ Décision ouverte (follow-up) : faut-il `continue-on-error: true` sur le step
cache pour qu'une panne cache-server dégrade en cold build au lieu de tuer le
job ? trade-off : cold build Maven = minutes de plus vs job rouge.

## 5. Runbook

**Santé** (read-only) :
```
kubectl --request-timeout=15s -n ci get pod -l app.kubernetes.io/name=cache-server
kubectl --request-timeout=15s -n ci exec deploy/cache-server -- wget -qO- http://localhost:3000/health
```

**Métriques** (`:3000/metrics`) : `cache_requests_total{hit|miss}`,
`cache_uploads_total`, `cache_storage_bytes`. Un runner câblé qui ne fait que
lire monte `hit`/`miss` — c'est le signal de validation du câblage (une URL sans
slash final tombe en silence sur le cache GitHub, job vert mais compteur à zéro).

**Éditer la config** : le serveur lit sa config via `envFrom` **au démarrage du
pod uniquement**. Un edit git du ConfigMap ne redémarre rien → bump de
l'annotation `checksum/config` du pod template (= 12 premiers hex du sha256 du
fichier configmap, convention llm-gateway ; recalculer à chaque edit).

**Rollback** : revert du commit git (Golden Rules — jamais de `kubectl patch`).
ArgoCD réconcilie ; depuis OPS-72 la stratégie `RollingUpdate` rend le rollout
sans downtime (§4).

**Ne jamais** : exposer le Service hors du cluster (MANAGEMENT_API_KEY = seule
protection, pas de TLS) ; supprimer/resetter la DB `cache-server-db` sans vider
Garage d'abord (objets orphelins). Le scaling > 1 réplica est désormais
**supporté** (driver postgres, OPS-72) — la contrainte « SQLite RWO = 1 seul
réplica » est historisée.

## 6. Lacunes connues (follow-ups, hors OPS-62)

- `continue-on-error` du step cache : décision ouverte (§4).
- Câblage starter (`quarkus-microservices-starter`) et `ci-actions` : scope
  séparé (décision utilisateur 2026-12-21, « infra seule + follow-up »).
- Commentaire périmé dans `gh-actions-shared-java` (parle du cache GitHub
  hébergé) : à mettre à jour au prochain passage.
- Lignes d'ignore grype à expiry dans `.grype/grype.yaml` (runner repo) :
  surveillance.
