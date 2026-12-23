# Catalogue des services — URLs, authentification, usage courant

> Généré 2026-12-01 depuis git (tip `9e3d52d`) + AGENTS.md. **Source = le repo ; vérité vivante = le cluster** :
> cette page décrit l'intention commise en GitOps, pas un état vérifié en runtime — en cas de divergence, le cluster a raison.
> **Révisé 2026-12-03** (git tip `4965637`) : ligne Nexus retirée du vivant, fwd-auth 5→4, hosts `garage`/`short` ajoutés, les « à confirmer » résolus par preuve fichier.

## 1. Table maître

| Service | URL | Authentification | À quoi ça sert |
|---|---|---|---|
| Gitea | https://gitea.ebruno.fr | Keycloak (OIDC natif) ; SSH keys via NodePort 30022 (depuis 2026-12-07) | forge git — source de tout le code |
| Woodpecker CI | https://woodpecker.ebruno.fr | Gitea OAuth (SSO indirect) | CI des dépôts Gitea |
| ArgoCD | https://argocd.ebruno.fr | Keycloak (OIDC) + RBAC par groups | déploiement — seule voie d'entrée du cluster |
| Keycloak | https://keycloak.ebruno.fr | console admin | SSO central, realm `platform` |
| Vault | https://vault.ebruno.fr | Keycloak (OIDC) / root (break-glass) | coffre à secrets de la plateforme |
| Harbor | https://harbor.ebruno.fr | Keycloak ; API `/v2/` native `401 Bearer` | registre d'images OCI |
| Nexus ⚠️ RETIRÉ DU GIT 2026-12-03 (routes + App + ESO CI supprimés ; docs/nexus-decommission.md) | plus aucune route (`nexus.ebruno.fr` = DNS orphelin, purge = étape 7) | — (fwd-auth retiré ; Basic local MORT mesuré 401×2) | proxy d'artefacts — démantèlement en cours |
| Reposilite | https://repo.ebruno.fr (humains) · `repo-api.ebruno.fr` (voie machine — route + DNS en place depuis 2026-12-02) | humains : SSO fwd-auth → Keycloak ; `repo-api` : 401-app sur `/api/*`, lecture artefacts anonyme (mesuré) ; CI interne : tokens Vault | dépôt Maven — remplacera Nexus (checklist: docs/nexus-decommission.md) |
| Garage | https://garage.ebruno.fr (+ buckets `*.web.ebruno.fr`) | API S3 signée AWS (clés Vault — `helm/releases/garage/values.yaml:21,57`) ; **aucune voie anonyme : un GET non signé répond `AccessDeniedForbidden`, c'est by design** (bucket `backups` privé, consommateurs = Barman CNPG + CronJob traefik-acme uniquement) | objet-store S3 — cible des backups CNPG |
| SonarQube | https://sonarqube.ebruno.fr · `sonarqube-api` | fwd-auth `Gap-Auth` ; token CI | analyse statique / quality gates |
| Backstage | https://backstage.ebruno.fr | Keycloak (OIDC) | portail développeur, catalogue de services — Home native en racine depuis 2026-12-10 (widgets SearchBar/Starred/RecentlyVisited/Toolkit, image gitea `545e935`) |
| Grafana | https://grafana.ebruno.fr | Keycloak (OIDC) — **SSO-only complète** depuis 2026-12-10 (formulaire local masqué **et** basic auth API désactivée ; tokens service-account inchangés ; break-glass = re-enable via git) — fenêtre brève 2026-12-11 10:27→14:23 UTC (`f178ac5`→`ba45a2b`) pour créer par API le SA **agent-lead** (id=3, Viewer ; token Vault `secret/agents/grafana` + gopass `grafana/tokens/lead`) | dashboards ; porte d'entrée logs & traces |
| Prometheus | https://prometheus.ebruno.fr | aucune — **LAN-only** (IpAllowList) | métriques (UI experte) |
| Alloy | https://alloy.ebruno.fr | aucune — **LAN-only** (IpAllowList) | collecteur OTel |
| Loki · Tempo · Alertmanager | pas de route publique | — | logs, traces, alerting — via Grafana |
| Plane | https://plane.ebruno.fr | Gitea OAuth (pas de fwd-auth) | gestion de projet |
| Element + Synapse ✅ RETIRÉS 2026-12-04 (exécuté : routes 404, ns supprimés, client realm mort — preuve §7 docs/matrix-decommission.md) | — | — | chat d'équipe — ne survit que comme miroir d'alertes famillebruno.net |
| Microcks | https://microcks.ebruno.fr | Keycloak | mocking & tests de contrat d'API |
| Pact Broker | https://pactbroker.ebruno.fr | fwd-auth (UI) ; in-cluster : lecture anonyme + écriture HTTP Basic (write-user Vault) — flip exécuté 2026-12-06 | contrats consumer-driven |
| opencode | https://opencode.ebruno.fr | fwd-auth (client `proxy`) | UI web OpenCode |
| link-shortener | https://link.ebruno.fr | Keycloak (OIDC) | raccourcisseur de liens interne |
| Open WebUI | https://openwebui.ebruno.fr | Keycloak OIDC **natif dans l'app** — **SSO-only** depuis 2026-12-10 (`ENABLE_LOGIN_FORM=false` : formulaire local masqué, `ENABLE_SIGNUP=false`, merge de compte par email → l'admin existant garde son rôle) | interface LLM v0.14.0 — worker arm64 `lima-k3s-agent` ; backend LiteLLM `llm-gateway` **réactivé 2026-12-10** (A100 ouranos auto-enregistrée — `kubernetes/llm-gateway/slurm/`) |
| Apicurio | https://apicurio.ebruno.fr | fwd-auth motif B (depuis 2026-12-04, SERVI prouvé 302+canari vert ; avant : route nue mesurée) — middlewares `apicurio-middleware.yaml` + annotation `router.middlewares` sur l'Ingress + bypass `/oauth2/` (IngressRoute priority 20, précédent reposilite) | registre de schémas d'API — humains via Keycloak (client `proxy`) |
| Coder | https://coder.ebruno.fr | Keycloak OIDC natif dans l'app — password auth DÉSACTIVÉ (`CODER_DISABLE_PASSWORD_AUTH=true`) | cloud de devcontainers — workspaces envbuilder (pas de Docker in-workspace) ; chart 2.39.7 vendorisé, DB CNPG coder-db, docs/coder.md |

## 2. Fiches services

### Gitea
Compte Keycloak suffit : le premier login OIDC crée le compte local (auto-registration). Clonage HTTPS, ou SSH après
déclaration de la clé dans le profil (SSH : NodePort 30022 sur le Service `gitea-ssh` (chart-native `service.ssh.*`) **EXPOSÉ et PROUVÉ 2026-12-07** — handshake clé ed25519 « Hi there, bruno! » mesuré à 08:30Z ; fence = DNS LAN-only, pas de proxy TCP — le SSH ne fournit aucun critère L7 à Traefik et l'entrypoint 443 partagé éclipserait les routes HTTP). URLs de clone : `ssh://git@gitea.ebruno.fr:30022/...` (`SSH_PORT=30022` rendu). HTTP du forge inchangé : ClusterIP `gitea-http` derrière Traefik+fwd-auth. Piège : Gitea 1.26 ne migre pas les clients OAuth hérités
(`redirect_uris` JSON, secret bcrypt) — une ligne legacy cassée emporte les logins Woodpecker et Plane.

### Woodpecker CI
Login « via Gitea » (pas d'OIDC natif). Pour un dépôt : activer le repo dans l'UI puis pousser `.woodpecker.yaml` ; secrets par
repo (robot Harbor, token `sonar-qa`…) via l'UI/CLI. Piège : le token Gitea du login expire (~1 an, config actuelle) et n'est
jamais refresh → toutes les pipelines meurent d'un coup ; fix = PAT longue durée (AGENTS.md). Admins (values déployées) : `bruno` + le bot `ci-runner`. Agents : gRPC `woodpecker.ebruno.fr:443` (route Traefik `Content-Type: application/grpc`).

### ArgoCD
Login Keycloak, rôles par groups. **Le cluster ne se modifie que par git** (Golden Rules — jamais de `kubectl apply`).
Pièges : binding `platform-engineers` inerte (`role:projects-admin` non built-in, non défini dans policy.csv) ; la claim
`groups` n'apparaît que dans un token fraîchement minted → logout complet + re-login après tout changement RBAC/mapper.

### Keycloak
Le realm `platform` porte toutes les identités (users, groups, clients). Comptes créés par les admins —
**self-registration désactivée** (`registrationAllowed: false`, realm — `kubernetes/keycloak-realm/platform-realm-configmap.yaml:36`) ; le reconciler (CronJob */15) re-PUT les clients,
redirectUris inclus. Pièges : import `IGNORE_EXISTING` (le live ne se resync pas du git seul) ; KC 26.x exige firstName/lastName.

### Vault
Coffre de tous les secrets d'app (`secret/data/...`, KV-v2, feuilles seulement), jamais en git. UI `vault.ebruno.fr` : login
OIDC, ou root token (Secret K8s `vault-init`, break-glass). Chemins connus : `secret/data/postgresql/<app>`, `secret/data/oidc/<client>`, `secret/data/plane`.

### Harbor
`docker push harbor.ebruno.fr/<projet>/<image>`. UI en SSO ; CI = **robot par projet**, login `robot$<projet>+<nom>` (ex.
`robot$library+backstage`), jamais le compte admin. API `/v2/` native (`401 Bearer`, pas de fwd-auth). Piège : le client secret
OIDC est épinglé en base core après l'install — rotation Vault/Keycloak sans UPDATE DB = secret périmé côté Harbor.

### Nexus (+ Reposilite)
> ⚠️ Nexus en cours de remplacement par Reposilite (décision 2026-12-02) — checklist: docs/nexus-decommission.md — inventaire 2026-12-03 : hosted VIDES prouvés au niveau admin ; rebase de la chaîne GitHub (shared-workflow→ci-utils-java) : LA POUSSÉE EST FAITE SANS LUI — prérequis devenu dépannage urgent (§5). État 2026-12-03 : poussée du jour J faite (`acb05e7..91307c4`) ; cascade du release en attente vagues A/B (leçon finalizer — docs/nexus-decommission.md §6) ; hosted VIDES prouvés admin-level ; comptes CI morts 401 (la RUT local-basic ne servait plus la CI depuis des mois).

Proxy Maven/npm. Humains : fwd-auth `Gap-Auth` → capability `rutauth`, groupes miroités /15 min (sso-sync). CI : Basic
local via `nexus-api.ebruno.fr` (route sans fwd-auth). `settings.xml` : mirror `…/repository/maven-public`. Pièges :
negative-cache 15 min ; le host public n'est pas la vérité terrain. Reposilite : **Maven uniquement**. Humains :
`repo.ebruno.fr` via SSO (fwd-auth → Keycloak, depuis 2026-12-02) ; voie machine : `repo-api.ebruno.fr` (401-app sur
`/api/*`, lecture artefacts anonyme — mesuré) ; CI en interne : `reposilite.reposilite.svc:8080` (tokens Vault,
rotation `kubernetes/ci-rotation/`).
 CI Maven de l'org (GitHub) : en attente du repoint du secret `MAVEN_PROXY_URL` → `https://repo-api.ebruno.fr/maven-central` (voie machine, lecture anonyme) — dépannage post-push, §6 de docs/nexus-decommission.md.

### SonarQube
UI : header `Gap-Auth` (natif CE 26+, provisioning JIT — compte créé au premier login). CI : token `sonar-qa` (secret
Woodpecker) contre `sonarqube-api.ebruno.fr`. Pièges : autorisations **manuelles** (pas de sync groupes) ; API 26.x
changée (`/api/users/who_am_i` supprimé) ; tout reset de la DB efface grants et tokens. Machine : **agent-lead** (compte JIT via SSO, groupe `sonar-users` → `codeviewer` via le template de permissions par défaut ; token dans Vault `secret/agents/sonarqube` + gopass `sonarqube/tokens/lead`, expiration 2027-12-11).

### Pact Broker
Contrats consumer-driven. UI derrière fwd-auth ; CI **in-cluster** : lecture anonyme (allowPublicRead — GET /pacts/… et POST for-verification mesurés 200 le 2026-12-06), écriture HTTP Basic obligatoire (PACT_BROKER_BASIC_AUTH_ENABLED=true au runtime ; write-user via Secret ESO pact-broker-write-user, zéro clair en git ; secrets GLOBAUX Woodpecker PACT_BROKER_USERNAME/PASSWORD consommés par le pas pact).
Piège : `PACT_BROKER_BASE_URL` = double URL volontaire (in-cluster en premier, publique ensuite) — liens HAL et UI chacun chez eux. État 2026-12-03 : write-user en place (Vault `secret/data/pact-broker-write-user` + ESO live) ; secrets GLOBAUX Woodpecker `PACT_BROKER_USERNAME`/`PASSWORD` créés par le seed-job (Complete 17:07:21Z). Flip C EXÉCUTÉ ET PROUVÉ 2026-12-06 (commit c8490a9 ; rollout mesuré ~15:30Z ; PUT anonyme 401 à 18:29Z ; écriture authentifiée 2xx prouvée en base par verifications max 2026-12-06T18:35:06Z ; run main complet vert 8/8 #123 ; canaris 34/34 — détail des 9 preuves dans docs/pact-broker-flip-runbook.md). Loi de rendu chart (mesurée 2026-12-06) : les clés de broker.config sortent en variables d'environnement PRÉFIXÉES PACT_BROKER_* (PACT_BROKER_ALLOW_PUBLIC_READ, PACT_BROKER_BASIC_AUTH_USERNAME…) — sonder les env runtime par le préfixe, jamais par le nom nu de la clé values.

### Plane
Gestion de projet, login **Gitea OAuth** (pas de fwd-auth ; absent de `--whitelist-domain` — à corriger avant toute bascule).
API : tokens `plane_api_*`, header `X-Api-Key` uniquement, surface `/api/v1/` seulement (la web API `/api/` 401e tout token).

### Element / Synapse
**[DÉMANTELEMENT EXÉCUTÉ 2026-12-04 — preuves §7 docs/matrix-decommission.md ; ce qui suit est historique]** Chat : client `element.ebruno.fr`, serveur `matrix.ebruno.fr`. **SSO-only** — password auth désactivée (2026-11-28), le compte =
un compte Keycloak. Ré-émission de tokens bot (exceptionnelle) : `kubernetes/matrix/synapse/README.md` ; changer `macaroon_secret_key` invalide toutes les sessions.

### Observabilité
**Grafana** `grafana.ebruno.fr` : point d'entrée normal (dashboards, Explore pour logs et traces), SSO natif, rôles par
groups. **Prometheus** et **Alloy** : UI expertes **restreintes au LAN** (IpAllowList 10.2/16, 10.42/16, 10.43/16 —
décision 2026-11-29 ; le DNS résout partout, c'est la route qui filtre). **Loki / Tempo / Alertmanager** : pas de route publique.

### Coder
Compte Keycloak suffit (provisioning OIDC natif au premier login ; `CODER_DISABLE_PASSWORD_AUTH=true` — pas de
formulaire local). Admin initial = runbook `docs/coder.md` §5(f). Accès depuis le VLAN utilisateurs via tunnel SSH
(:80/:443 filtrés côté campus — `docs/coder.md` §5(g)). Références git : `bootstrap/app-coder.yaml` (App wave 20,
chart vendoré `helm/vendor/coder/` 2.39.7), `helm/releases/coder/values.yaml`, `kubernetes/postgresql/coder-*.yaml` (DB
CNPG `coder-db` 5Gi + ESO `coder-db-credentials`), `kubernetes/postgresql/coder-oidc-external-secret.yaml` (Secret
`coder-oidc` ← Vault `secret/keycloak#clientSecretCoder`), `kubernetes/ingress/coder-ingress.yaml` (ACME Traefik
DNS-01 OVH), canari `sso-canary-coder` (`kubernetes/observability/sso-canary-probes.yaml`), client Keycloak `coder`
dans les deux sources (`bootstrap/keycloak-reconciler/configmap.yaml` + `kubernetes/keycloak-realm/platform-realm-configmap.yaml`),
runbook complet `docs/coder.md` §5.

### Backstage · Microcks · opencode · link-shortener
Backstage : portail + catalogue (`kubernetes/backstage-catalog/`), SSO. Microcks : mocking d'API, clients `microcks*`, gRPC sur
route Content-Type. **Guide agents complet (Apicurio/Microcks/Pact Broker) : auth `client_credentials`, API v2 Apicurio, upload
Microcks, limites versions, pattern CI → docs/contract-services-agent-guide.md (2026-12-10).** opencode : pure app fwd-auth — son callback doit figurer exactement dans les redirectUris du client `proxy`
(dérive restée silencieuse ≥12 j ; canari `SSOCanaryRedirectDrift`). link-shortener : Quarkus OIDC. Divers : `openwebui` = OIDC natif Keycloak dans l'app (signup fermé) ; `apicurio` = sous fwd-auth motif B (prouvé servi 2026-12-04) (avant : route nue mesurée — voir §1) ; `oauth2proxy.ebruno.fr` (callback central, infra).

<!-- Sources §1-2 : routes = kubernetes/ingress/*.yaml (Host()/hosts), kubernetes/opencode/ingress.yaml, bootstrap/app-reposilite.yaml,
helm/releases/microcks/values.yaml ; auth & pièges = AGENTS.md, docs/cluster.md §5/7/8/10 ; LAN = kubernetes/ingress/{prometheus,alloy}-lan-middleware.yaml. -->

## 3. « Comment je me connecte ici ? » — les 3 patterns de la maison

1. **SSO natif Keycloak** — l'app redirige vers `keycloak.ebruno.fr` (realm `platform`) : ArgoCD, Harbor, Gitea, Grafana,
   Vault, Backstage, Microcks, link-shortener ; Woodpecker et Plane *via Gitea*. Un compte unique, créé par un admin.
2. **fwd-auth oauth2-proxy** — middleware Traefik `fwd-auth` → oauth2-proxy → header `Gap-Auth` (email) injecté en
   upstream. Exactement 5 apps : **sonarqube, pactbroker, opencode, repo, apicurio** (mesuré `--whitelist-domain` ×5, kubernetes/oauth2-proxy/oauth2-proxy.yaml:51-55 ; nexus retiré 2026-12-03 avec sa route ; repo ajouté 2026-12-02 ; apicurio ajouté 2026-12-04 — motif B COMPLET avec bypass /oauth2/, précédent reposilite). Fragilité = les redirectUris du client Keycloak
   `proxy` : une dérive = `invalid_redirect_uri` silencieux, d'où les canaries blackbox SSO déployés 2026-11-30.
3. **Comptes locaux / machines** — robots CI (`robot$…`, PAT Gitea, `sonar-qa`), identité de service agentique (**agent-lead** : Keycloak user + groupe `/agents`, Gitea id=12 OAuth-only, Woodpecker JIT id=4 (admin=false), Plane token + workspace `ebpro` Member + projet `gouvernance`, SonarQube, Grafana SA Viewer — secrets sous Vault `secret/agents/*` avec miroir gopass `*/lead`, conventions : docs/vault-gopass-mirror.md) et break-glass (admin Keycloak, root Vault,
   loopback `Gap-Auth` sur SonarQube/Nexus). Uniquement des emplacements à montrer (Vault `secret/data/...`), jamais des valeurs.

## 4. Où vivent mes credentials

| Group Keycloak | Rôle ArgoCD | Rôle Grafana |
|---|---|---|
| `platform-admins` | `role:admin` | Admin |
| `platform-engineers` | `role:platform-engineers` — **inerte** (non built-in, non défini dans policy.csv) | Editor |
| `developers` | `role:developers` | Editor |
| `readonly` | `role:readonly` | Viewer |

Règle : **les secrets app = Vault, jamais git.** Chaîne : Vault `secret/data/<chemin>` → ExternalSecret → Secret K8s → app
(→ secret de repo Woodpecker pour la CI). Le gate gitleaks vérifie chaque push/PR ; les tokens personnels créés dans une UI
(PAT Gitea, clé Plane, SA Grafana) vont en Vault ou dans le coffre du service cible — jamais dans un manifeste.

<!-- Sources §3-4 : AGENTS.md (SSO matrix, Identity Groups, Built-in roles only, ForwardAuth pattern) ; infrastructure/README.md. -->
