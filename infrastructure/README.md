# Infrastructure

All database credentials and sensitive configuration are managed via External Secrets backed by HashiCorp Vault.

## Vault Secret Paths

| Vault Path | Key | Used By |
|---|---|---|
| `secret/data/postgresql/harbor` | `password` | Harbor, harbor-postgresql |
| `secret/data/postgresql/nexus` | `password` | ~~Nexus, nexus-postgresql~~ — chaîne DB décommissionnée 2026-12-09 (étape 5) ; **feuille Vault purgée durement 2026-12-10** (`vault kv metadata delete secret/postgresql/nexus`, vérifié : lecture post-delete = erreur/not-found) |
| `secret/data/postgresql/keycloak` | `password` | Keycloak, keycloak-db |
| `secret/data/postgresql/backstage` | `username` + `password` + `jwtSecret` + `giteaToken` + `giteaClientID` + `giteaClientSecret` + `keycloakClientID` + `keycloakClientSecret` | Backstage — l'ESO `backstage-secrets` extrait la feuille entière via `dataFrom` (+ `keycloak` + `grafana/backstage`) ; clés mesurées 2026-12-09 |
| ~~`secret/data/postgresql/pact-broker`~~ | `password` | RETIRÉ (3b65bc6, 2026-09-07) — le broker consomme le secret convention `pact-broker-db-app` géré par l'opérateur CNPG ; le dict Vault n'est câblé par aucun ESO |
| `secret/data/postgresql/link-shortener` | `url` + `username` + `password` | link-shortener deployment, link-shortener-db (CNPG `linkshortener` app user) |
| ~~`secret/data/velero/s3`~~ | `accessKeyId` + `secretAccessKey` | ABSENT mesuré 2026-12-05 (feuille jamais semée) ; remplacé par `secret/garage/backup-creds` consommé par le CronJob `traefik-acme-backup` (kubernetes/observability/traefik-acme-backup.yaml) |
| `secret/data/grafana` | `adminPassword` | Kube-Prometheus-Stack |
| `secret/data/sonarqube/monitoring` | `passcode` | SonarQube |
| `secret/data/grafana/backstage` | `grafanaApiKey` | Backstage (ESO `backstage-secrets`, `dataFrom`) — remplace la ligne périmée `secret/data/backstage` (ABSENT mesuré 2026-12-09 ; `jwtSecret`+`giteaToken` vivent sous `postgresql/backstage`) |
| `secret/data/keycloak` | `adminPassword` + `realmSecret` | Keycloak admin |
| `secret/data/ci-runner` | `token` | Jobs one-shot via API Woodpecker (bot `ci-runner` — JAMAIS le compte humain) |
| `secret/data/pact-broker-write-user` | `username` + `password` | ESO `pact-broker-write-user` (ns pact-broker) + job seed `pact-credentials-to-woodpecker` → globaux Woodpecker |

## Secrets Tooling

- **Vault → gopass mirror** — `infrastructure/secrets/mirror_vault_to_gopass.py` mirrors OIDC client-secret leaves from Vault (in-cluster, via `kubectl exec -i vault-0`) into the admin-host gopass store, so agents and rotation jobs with gopass access can consume them without a Vault token. Hard HITL gate: `--dry-run` → human review → `--yes`; proofs are sha256[:12]/length/boolean only, values never printed. Runbook, conventions and extension procedure: `docs/vault-gopass-mirror.md`.

## CloudNativePG Clusters

PostgreSQL instances are deployed via **CloudNativePG (CNPG)** operator as `Cluster` resources. DNS resolution: `<cluster-name>-rw.<namespace>.svc.cluster.local:5432` (read-write/primary; a read-only `<cluster-name>-ro` variant is also created by the operator)

### Cluster Specifications

**sonarqube-db** (`sonarqube` namespace)
- 20Gi PVC with `local-path` storage
- 400 max connections
- CPU: 250m/500m (req/limit), Memory: 512Mi/1Gi
- Service: `sonarqube-db-rw`

**nexus-db** (`nexus` namespace) — ❌ DÉCOMMISSIONNÉ 2026-12-09 (étape 5, soak Barman 15 backups completed 25/11→09/12 ; chaîne DB retirée du git, PVC `nexus-db-1`+`data-nexus-nexus3-0` supprimés data-level)
- ~~20Gi PVC with `local-path` storage~~
- ~~300 max connections~~
- ~~CPU: 250m/500m (req/limit), Memory: 512Mi/1Gi~~
- ~~Service: `nexus-db-rw`~~
- ~~**En fin de vie** — étape 5 de docs/nexus-decommission.md, après soak Barman 14j.~~

**backstage-db** (`backstage` namespace)
- 10Gi PVC with `local-path` storage
- 200 max connections
- CPU: 250m/500m (req/limit), Memory: 512Mi/1Gi
- Service: `backstage-db-rw`

**keycloak-db** (`keycloak` namespace)
- 20Gi PVC with `local-path` storage
- 500 max connections
- CPU: 500m/1000m (req/limit), Memory: 1Gi/2Gi
- Service: `keycloak-db-rw`

**pact-broker-db** (`pact-broker` namespace)
- 5Gi PVC with `local-path` storage
- 200 max connections
- CPU: 250m/500m (req/limit), Memory: 512Mi/1Gi
- Service: `pact-broker-db-rw`

**harbor-db** (`harbor` namespace)
- 20Gi PVC with `local-path` storage
- 300 max connections
- CPU: 250m/500m (req/limit), Memory: 512Mi/1Gi
- Service: `harbor-db-rw`
- Harbor chart consumes CNPG-generated creds from the `harbor-db-superuser` secret (the `secret/data/postgresql/harbor` Vault path + `harbor-postgresql-auth` ExternalSecret are legacy/unused)

**open-webui-db** (`open-webui` namespace)
- 5Gi PVC with `local-path` storage
- 200 max connections
- CPU: 250m/500m (req/limit), Memory: 512Mi/1Gi
- Service: `open-webui-db-rw`

**link-shortener-ci-db** (`ci` namespace)
- 4Gi PVC with `local-path` storage
- 100 max connections
- ScheduledBackup `0 30 5 * * *` — ajouté post-audit, finding #1 clos 2026-12-03

### CNPG Management
- Managed via raw K8s manifests in `kubernetes/postgresql/`, synced by ArgoCD
- ExternalSecrets for app-user credentials, Vault-backed
- Debug via: `kubectl exec -it <cluster>-1 -n <ns> -- psql -U postgres -d <dbname>`. `enableSuperuserAccess` is **true** on all clusters.

## Storage Classes
- **local-path** — Primary storage for most stateful workloads (CNPG, Nexus, etc.)
- **nfs-client** — For shared/file-based workloads that need cross-node access
- **garage** — bucket `backups` VIVANT (mesuré 2026-12-05, plus « future ») : 11 destinations barman CNPG (`kubernetes/postgresql/*.yaml`, endpoint `http://garage.garage.svc:3900`) + sauvegarde `traefik-acme` (CronJob `kubernetes/observability/traefik-acme-backup.yaml`) ; **désarmé 2026-12-07** : artefacts `helm/releases/velero/` + entrées script + orphelins `kubernetes/docker-hub/velero` retirés du git ; le bucket garage `backups` est consommé par Barman (11 destinations) + le CronJob `traefik-acme-backup`

## Operator Stack
| Operator          | Status      | Namespace                      | Purpose                        |
|-------------------|-------------|--------------------------------|--------------------------------|
| CloudNativePG     | ✅ Deployed | cnpg-system                    | PostgreSQL lifecycle           |
| External Secrets  | ✅ Deployed | external-secrets               | Vault → K8s Secrets            |
| Kyverno           | ✅ Deployed | kyverno                        | Policy enforcement             |
| OpenTelemetry     | 🚧 Deployed | opentelemetry-operator-system  | Observability instrumentation  |
| VPA               | 🚧 Deployed | vpa                            | Resource recommendations       |
| Velero            | ❌ DÉARMÉ 2026-12-07 | —                         | backup = Barman→garage + CronJob traefik-acme |
| KEDA              | ❌ DECLINED 2026-12-08 (runners déjà autoscalés par ARC/EphemeralRunnerSet + agents Woodpecker ; workloads stateful mono-répliques = zéro cas d'usage ; pattern velero : l'ledger ne promet que ce qu'il fera) | — | — |
| Descheduler       | ❌ Planned  | kubesphere                     | Pod placement optimization     |
| Keycloak          | 🚧 Deployed  | keycloak                       | Central SSO / Identity Provider |

## Node Operations Tooling
- **`infrastructure/node-fence/`** — `fence-runner-node.sh`, the control-plane-side SOP for fencing a K3s CI runner node without freezing ARC (GitHub Actions) runners. It applies the fence in one gesture (cordon + `quarantine=true` label + deleting the ARC runner **pods** still bound to the node, never their `EphemeralRunner`/`EphemeralRunnerSet` CRs) because `cordon` does not evict already-scheduled pods and ghost runner pods silently pin `maxRunners`. It runs **control-plane-side** (on an admin host where the API server is reachable, not on the node being fenced) and needs no RBAC change — the git-managed `node-ops` ServiceAccount already carries the rights it uses. Operator runbook: `infrastructure/node-fence/README.md`; the laptop-side lifecycle tooling is `infrastructure/laptop/`.

## SSO & Identity
Central authentication via Keycloak (CodeCentric Operator) → GitOps-managed.

### Identity Groups
| Keycloak Group | ArgoCD Role | Grafana Role |
|---|---|---|
| `platform-admins` | `admin` | `Admin` |
| `platform-engineers` | `role:platform-engineers` | `Editor` |
| `developers` | `role:developers` | `Editor` |
| `readonly` | `role:readonly` | `Viewer` |

### Authentication Fallback
Apps without OAuth2 native SSO front **Traefik ForwardAuth** middleware backed by **oauth2-proxy** → Keycloak OIDC. oauth2-proxy v7 emits a `GAP-Auth` response header (user email), copied to the upstream by `authResponseHeaders`: SonarQube CE reads it natively (`sonar.web.sso.*Header=Gap-Auth`, CE 26+), Nexus OSS via the custom `rutauth` capability (see AGENTS.md).
