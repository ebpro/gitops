# Apps

Tenant application cells, one directory per service per environment.

## Layout

```
apps/
└── qms/                     # tenant (ADR-024)
    └── dev/                 # environment: dev | staging | prod
        └── catalog-service/ # service cell (all manifests + Flyway SQL ConfigMap)
```

One cell directory = one ArgoCD Application (one GitOps unit). A cell is a
flat directory of plain YAML manifests; ArgoCD applies every `*.yaml` in it.

## ApplicationSet (`qms-apps`)

Defined in `bootstrap/appset-qms.yaml` (component root-synced by the
`gitops-platform` root Application, which syncs only `bootstrap/`).

- Generator: git directories `apps/qms/*/*` (env/services glob).
- Application name: `qms-<env>-<svc>` (e.g. `qms-dev-catalog-service`).
- Template: `project: qms`, source `{{path}}` in
  `https://github.com/ebpro/gitops@main`, destination namespace
  `qms-<env>` on `https://kubernetes.default.svc`.
- Finalizer `resources-finalizer.argocd.argoproj.io` (removing a cell prunes
  its resources), automated prune/selfHeal, ESO `ignoreDifferences`, same
  syncOptions as `bootstrap/appset-manifests.yaml`
  (`CreateNamespace=true`, `ServerSideApply=true`, `ApplyOutOfSyncOnly=true`).

## AppProject `qms`

Defined in `bootstrap/appproject-qms.yaml` (ADR-024 D1/D2):

- `sourceRepos`: ONLY `https://github.com/ebpro/gitops` — no `'*'`.
- `destinations`: ONLY `qms-dev`, `qms-staging`, `qms-prod` on
  `https://kubernetes.default.svc` — no wildcard namespace.
- `clusterResourceWhitelist`: `Namespace` only.
- No `roles` wildcard policies; no Kyverno `ClusterPolicy` (platform tier).

The three namespaces are declared in `bootstrap/qms-namespaces.yaml` with
Pod Security Standards `restricted` (enforce + warn + audit), sync-wave `-1`.

## Human prerequisites (per cell)

1. **Vault DB leaf** — seed `secret/data/postgresql/qms-catalog-dev` with
   keys `username` and `password` BEFORE expecting the cell Healthy:

   ```
   vault kv put secret/postgresql/qms-catalog-dev username=catalog password=<generated>
   ```

   The ExternalSecret `catalog-db-secret` (ns `qms-dev`) extracts that leaf
   into Secret `catalog-db-credentials` (consumed by the CNPG `DatabaseRole`
   `catalog` and the app/Flyway pods). Never commit a secret value.

2. **Harbor pull secret** — `harbor-pull` reads the existing Vault leaf
   `secret/harbor/node-pull` (property `config`); already seeded, no new
   credentials minted.

3. **Service image digest bump (promotion)** — the Deployment carries a
   placeholder digest:

   ```
   harbor.ebruno.fr/quarkus-microservices/ms-catalog-service@sha256:0000…0000  # PLACEHOLDER
   ```

   Until a human replaces it with the promoted immutable digest (ADR-024 D3),
   the pod is `ImagePullBackOff` — Application Synced, NOT Healthy. This is the
   expected intermediate HITL state, not a bug.

4. **Flyway tool image** — `harbor.ebruno.fr/docker-hub-p2c/flyway/flyway:11-alpine`
   pullability through the Harbor pull-through proxy is UNVERIFIED (Harbor API
   needs auth). If it cannot be pulled at sync, cache an alternative and update
   `apps/qms/dev/catalog-service/flyway-job.yaml`.

## Cell ordering (sync waves)

Encode DB → migrate → app ordering inside the cell (no PreSync hook — a
PreSync hook would run before the CNPG Cluster of the same Application):

| Wave | Resources |
|---|---|
| `0` | Namespace labels (bootstrap), CNPG `Cluster` `catalog-db`, `DatabaseRole` `catalog`, ExternalSecrets (DB creds, harbor-pull), ConfigMaps (app config, Flyway SQL), Service, PDB, CiliumNetworkPolicies, ServiceMonitor |
| `1` | Flyway `Job` `catalog-service-flyway` (plain resource, not a hook) |
| `2` | `Deployment` `catalog-service` |

ArgoCD gates waves on health where a health assessment exists; the CNPG
Cluster CR has none, so the Flyway Job absorbs a slow DB start via
`-connectRetries=30` + `backoffLimit: 6`. If wave 1 does not gate wave 2, the
Deployment's `startupProbe` + CrashLoopBackOff backoff converge once
migrations have run.

Jobs are immutable and have no `ttlSecondsAfterFinished` (TTL + selfHeal would
re-run migrations forever). To re-run after a SQL ConfigMap change: delete the
Job (e.g. `kubectl delete job catalog-service-flyway -n qms-dev`) and let
selfHeal recreate it from git.

## Follow-ups (out of scope of the first cell)

- Keycloak per-env realm/client for qms (ADR-024 O1) — `KEYCLOAK_*` env vars
  are intentionally unset; Quarkus OIDC is lazy so the pod stays healthy.
- Barman backups for qms DB cells (no garage backup secret in this cell).
- No Kafka broker in the cell — `KAFKA_BOOTSTRAP_SERVERS` is unset and the
  lazy connector no-ops the outbox.
- OTel is native Quarkus config (`OTEL_*` env in the ConfigMap, exporter
  target `http://alloy.alloy.svc.cluster.local:4318` with `http/protobuf`
  protocol) — NOT an `opentelemetry.io` Instrumentation CR (a javaagent would
  double-instrument).
