# Coder — déploiement GitOps, évaluation CDE-1 (fold), pilote devcontainer, runbook

| Champ | Valeur |
|---|---|
| Ticket | Plane **CDE-3** (workspace `ebpro`) — jalon C3 : chaîne d'accès (client OIDC, ESO, IngressRoute, canari, docs) |
| Branche | `agent/CDE-3` — état **« commité, pré-merge »** |
| Date | **2026-12-23** |
| Provenance | Fold de l'évaluation **CDE-1** (`.cde3-inputs/coder-v2-evaluation.md`, recopiée fidèlement en §3) + pilot README (`.cde3-inputs/README.md`, folded en §4) ; jalons C1 (`532c885` + `6945eb3`, chart/values/App) et C2 (`c009b2e`, CNPG `coder-db`) déjà commités sur la branche |

**Convention de labels** (SORA §7) : **[FAIT CONFIRMÉ]** = lu dans une source citée ou dans un fichier du repo ; **[HYPOTHÈSE]** = inférence non vérifiée ; **[RECOMMANDATION]** = choix proposé.

---

## 1. Statut du jalon

- **C1** (`532c885` + `6945eb3`) : chart **2.39.7 vendorisé** (`helm/vendor/coder/`, sha256 `80ce2834…`, provenance `helm/vendor/coder/PROVENANCE.md`), App ArgoCD `coder` (wave 20, finalizer, `bootstrap/app-coder.yaml`), values `helm/releases/coder/values.yaml` (OIDC Keycloak, `CODER_PG_CONNECTION_URL` via secretRefs, Service `ClusterIP` port name `http`/80, `nodeSelector` `compute-lsis-2`, `CODER_DISABLE_PASSWORD_AUTH=true`).
- **C2** (`c009b2e`) : Namespace `coder` (wave -1), Cluster CNPG `coder-db` 5Gi (barman→garage `s3://backups/coder-db`), `DatabaseRole`, ESO `coder-db-external-secret` → Secret `coder-db-credentials`, ESO backup-s3, `ScheduledBackup` 06:15 UTC (`kubernetes/postgresql/coder-*.yaml`, App `postgresql-manifests` wave 15).
- **C3** (ce commit) : client Keycloak `coder` dans les **deux sources** (reconciler + realm), ESO mono-propriété `coder-oidc` → Secret `coder-oidc` (ns `coder`), IngressRoute `coder.ebruno.fr`, sonde canari `sso-canary-coder`, ligne + fiche `docs/services.md`.
- **Bump 2.39.9** (2026-12-30, `agent/CDE-3-coder-2399`) : chart re-vendorisé `coder_helm_2.39.9.tgz` (sha256 `8343af2e…` ; diff = `Chart.yaml` seul, templates/values identiques), image `v2.39.9` ; breaking changes 2.39.8 notés dans `helm/releases/coder/values.yaml` (workspace apps cross-origin 403, extensions IDE inchangées ; escape hatch `--dangerous-allow-cross-origin-app-requests`).
- **Non inclu dans ce commit** : push (HITL), DNS (HITL, hors git), seed Vault `secret/data/postgresql/coder` (runbook §5(a)), merge.

---

## 2. Architecture GitOps

| Maillon | Fichier(s) git | Notes |
|---|---|---|
| Chart vendoré | `helm/vendor/coder/` (PROVENANCE.md : asset GitHub `coder_helm_2.39.9.tgz`, sha256 `8343af2e…`) | précédent in-repo : microcks (`helm/vendor/microcks`) — zéro fetch au sync |
| App ArgoCD | `bootstrap/app-coder.yaml` — App `coder`, **wave 20**, `resources-finalizer.argocd.argoproj.io`, `automated {prune, selfHeal}` | values via URL raw `helm/releases/coder/values.yaml?v=N` (bumper à chaque édition — cache ArgoCD) |
| Values | `helm/releases/coder/values.yaml` | `CODER_OIDC_ISSUER_URL=https://keycloak.ebruno.fr/realms/platform`, `CODER_OIDC_CLIENT_ID=coder`, `CODER_OIDC_CLIENT_SECRET` ← `secretKeyRef {name: coder-oidc, key: clientSecret}`, `CODER_OIDC_SCOPES=openid,profile,email,offline_access`, `CODER_OIDC_AUTH_URL_PARAMS={"access_type":"offline"}`, `CODER_DISABLE_PASSWORD_AUTH=true`, `CODER_ACCESS_URL=https://coder.ebruno.fr`, `CODER_PG_CONNECTION_URL` ← `{coder-db-credentials, url}` ; Service `coder` ClusterIP, port `http` :80 |
| DB CNPG | `kubernetes/postgresql/coder-db.yaml`, `coder-dbrole.yaml`, `coder-db-external-secret.yaml`, `coder-db-backup-s3.yaml`, `coder-namespace.yaml` (App `postgresql-manifests`, **wave 15**) | Cluster `coder-db` 5 Gi, barman → garage `s3://backups/coder-db`, `ScheduledBackup` `06:15` UTC |
| Secret DB | ESO `coder-db-external-secret` → Secret `coder-db-credentials` | source Vault feuille `secret/postgresql/coder` (`url`/`username`/`password`) — **prérequis HITL** : seed avant sync (§5(a)) |
| Secret OIDC | **`kubernetes/postgresql/coder-oidc-external-secret.yaml`** (ce commit) → Secret `coder-oidc` | source Vault feuille partagée `secret/keycloak`, propriété **`clientSecretCoder`** (seedée par le Job one-shot `coder-oidc-secret-seed` — le reconciler crée le client mais ne pousse JAMAIS le secret : son CronJob ne porte pas `VAULT_ADMIN_TOKEN` ; cf. §5(c)), `refreshInterval: 5m` (norme consumers OIDC), clé cible **`clientSecret`** (nom exact du secretKeyRef C1) |
| OIDC dual-source | `bootstrap/keycloak-reconciler/configmap.yaml` (spec.json — opérateur effectif) + `kubernetes/keycloak-realm/platform-realm-configmap.yaml` (import, `IGNORE_EXISTING`) | client `coder` : `redirectUris: ["https://coder.ebruno.fr/api/v2/users/oidc/callback"]`, `webOrigins: ["https://coder.ebruno.fr"]`, `defaultClientScopes` inclut **`offline_access`** (requis par `CODER_OIDC_SCOPES` + `access_type=offline`), `vaultSecretKey: clientSecretCoder` (reconciler seulement) |
| Ingress | **`kubernetes/ingress/coder-ingress.yaml`** (ce commit) — IngressRoute Traefik `coder.ebruno.fr` (App `ingress`, **wave 11**) | `websecure`, `certResolver: letsencrypt-ovh` (**ACME DNS-01 OVH — JAMAIS cert-manager**, loi repo), backend `coder:http`, **aucun middleware** (minimal — l'SSO Keycloak est le gate) |
| Canari SSO | **`kubernetes/observability/sso-canary-probes.yaml`** — Probe `sso-canary-coder` (ce commit) | sonde l'URI littérale du callback réel `…/api/v2/users/oidc/callback` (pas de wildcard) ; règles d'alerte génériques par série (inchangées) |

Ordering des vagues au merge : **11** (`ingress`) → **15** (`postgresql-manifests`, DB + ESO coder-db) → **20** (`coder`). Le reconciler (CronJob `*/15`) crée le client `coder` à la première exécution post-deploy ; le seed Vault `clientSecretCoder` est assuré par le Job one-shot `coder-oidc-secret-seed` (`kubernetes/keycloak-realm/`, ns `vault`) — le reconciler n'a pas de token Vault (§5(c)).

---

## 3. Évaluation CDE-1 (fold)

> Recopié de `.cde3-inputs/coder-v2-evaluation.md` (référence `docs/coder-v2-evaluation.md` d'origine — les renvois `pilot/*` sont folded en §4). En-tête adapté au jalon C3 ; les faits, mesures et labels sont conservés tels quels.

### 3.1 Verdict du gate de capacité — **GO**

**[FAIT CONFIRMÉ]** Mesures read-only du 2026-12-21 sur `compute-lsis-2` (`docs/ops58-recovery.md`, § Summary l. 11 / l. 49) :

| Mesure | Valeur |
|---|---|
| Nœud `compute-lsis-2` | 32 CPU / 62,7 GiB — allocatable 29 CPU / 55,7 GiB |
| CPU réel | 11271m (38 %) |
| Mémoire réelle | 34332Mi (60 %) — ≈ 33,5 GiB (÷ 1024) |
| RAM hôte disponible | **27 GiB** |
| Requests CPU | 12735m (43 %) |
| Requests mémoire | 31344Mi (54 % de l'allocatable) — ≈ 30,6 GiB (÷ 1024) |
| Nœud `lima-k3s-agent` | CPU 1 %, mémoire 3 % — quasi vide **mais tainted arm64** |
| Marge requests-based | **≈ 25 GiB / 16 CPU** |
| Charge Coder estimée (serveur + 1 workspace + DB CNPG) | **≈ 4–8 GiB / 2–4 CPU** |

**Dérivation de la marge** (arithmétique sur les mesures ci-dessus, conversions MiB → GiB en ÷ 1024) : allocatable 55,7 GiB − requests 30,6 GiB ≈ 25,1 GiB ; 29 CPU − 12,735 CPU ≈ 16,3 CPU → ≈ 25 GiB / 16 CPU. Après pose de l'estimation Coder (4–8 GiB / 2–4 CPU), la marge résiduelle reste ≈ 17–21 GiB / 12–14 CPU.

**Verdict : GO** — la marge résiduelle (≈ 17–21 GiB / 12–14 CPU après estimation) reste positive face à la charge estimée (4–8 GiB / 2–4 CPU) ; aucun blocage capacité. Aucune re-mesure n'a été faite (anti-goal, mesures du 2026-12-21 toujours valides au 2026-12-22).

- `lima-k3s-agent` est quasi vide mais **tainted arm64** : non compté dans la marge (`docs/ops58-recovery.md` l. 11 / l. 49). **[FAIT CONFIRMÉ]**
- **[HYPOTHÈSE]** L'estimation de charge « 4–8 GiB / 2–4 CPU » est un dimensionnement de planification, pas une mesure ; à confirmer par le suivi post-déploiement (`kubectl top`).

### 3.2 Verdict Coder v2 pour le CDE — **adapté sous conditions**

**[RECOMMANDATION — verdict]** **Coder v2.39.7 est adapté au CDE, sous quatre conditions**. « Non adapté tel quel » : sans les conditions ci-dessous, le déploiement bute sur des pièges connus (template compose/dind, index Helm abandonné, famille OIDC erronée).

| # | Condition | Référence |
|---|---|---|
| C1 | **Template devcontainer** : restructuré pour envbuilder (option (a), §3.4) **ou** acceptation explicite d'un démon Docker privilégié via Dev Containers Integration (option (b)) | §3.4, §4 |
| C2 | **OIDC** : unique famille non numérotée `CODER_OIDC_*` (v2.39.7) ; **`CODER_OIDC_1_*` n'est pas documentée → ne jamais l'utiliser** | §3.5 |
| C3 | **Chart** : vendor depuis l'asset de release GitHub `coder_helm_2.39.7.tgz` (et **pas** `helm.coder.com`, abandonné) | §3.3 |
| C4 | **Exposition** : `service.type` par défaut `LoadBalancer` → passer en `ClusterIP` + IngressRoute Traefik (convention plateforme) | §3.3, §3.6 |

### 3.3 Résolution chart / GitOps

**[FAIT CONFIRMÉ]** (`docs/ops58-recovery.md` § Summary l. 12–16 / l. 50 ; § Summary FR l. 53) :

- **`helm.coder.com` est abandonné** : dernier index `1.44.7-rc.3`, 2024-08.
- Coder publie le chart comme **asset de release GitHub** : `coder_helm_2.39.7.tgz` (v2.39.7, 2026-12-15), 14,8 KB, 19 fichiers, **`charts/libcoder/` déjà embarqué** (dépendance `file://` packaging-ready) → **vendoring vers `helm/vendor/coder/` faisable**.
- **Précédent in-repo** : microcks (`bootstrap/app-microcks.yaml`, `path: helm/vendor/microcks`, `repoURL` GitHub) — même mécanisme git-only, zéro fetch au sync.
- Values du chart : `coder.env` (liste), `coder.image.repo/tag` (**appVersion 2.39.7 = tag valide**), `coder.service.type` défaut `LoadBalancer` → à passer `ClusterIP`, `coder.ingress.enable` défaut `false`, `resources` commentées (défauts), `tls.secretNames`, `replicaCount: 1`.

**[RECOMMANDATION]** Décision technique retenue : **vendor du chart dans `helm/vendor/coder/`** (git-only), avec provenance et digest de l'asset documentés dans le chart vendoré. *(fait en C1)*

### 3.4 Pilote devcontainer — synthèse du risque

**Risque identifié dès OPS-58** (`docs/ops58-recovery.md` § Summary l. 17 / l. 51, § Risks l. 73) : le `devcontainer.json` solen (`github.com/ebpro/jupyter-base`, `devcontainer/template/`) repose sur `dockerComposeFile` + un sidecar `docker:27-dind` `privileged: true`.

**[FAIT CONFIRMÉ] — template solen vérifié live le 2026-12-22** :
- `devcontainer.json` : `dockerComposeFile: ["docker-compose.dind.yml"]`, `service: "devcontainer"`, `workspaceFolder: /home/jovyan/work/local`, `remoteUser: jovyan`, `forwardPorts: []`, `features: {}`, `remoteEnv: {}`, `customizations.vscode` (extensions + settings), `postCreateCommand` ajoutant `DOCKER_HOST=tcp://docker:2375` à `~/.zshrc`.
- `docker-compose.dind.yml` : service `docker` = `docker:27-dind`, `privileged: true`, `DOCKER_TLS_CERTDIR: ""`, healthcheck `docker info` ; service `devcontainer` = `${IMAGE_REPO}/${IMAGE_NAME}:${IMAGE_TAG}`, `DOCKER_HOST: tcp://docker:2375` dans `environment:`, volume `${PWD}:/home/jovyan/work/local:cached`, `depends_on` sain.
- Variantes `dind-postgres`, `postgres`, `mysql` : mêmes sidecars PostgreSQL 16 / MySQL 8.

**[FAIT CONFIRMÉ] — envbuilder refuse compose/dind** : issue `coder/envbuilder#236` « devcontainer: support docker-compose » **CLOSED not_planned le 2026-11-16** (refus permanent) ; `privileged` / `capAdd` / `securityOpt`, `mounts`, `workspaceFolder`, `forwardPorts` hors support (`docs/devcontainer-spec-support.md`) ; `dockerComposeFile`/`service` non supportés. envbuilder est en **mode maintenance** (« no new features are planned », README). Clés supportées utilisées par le pilote : `image`, `remoteUser` (+ `containerEnv`/`remoteEnv`, `features`, `postCreateCommand` non requis ici).

**Trois options** (détail et tableau des clés : §4) :

1. **(a) Restructurer sur les primitives envbuilder** — **retenue pour le pilote**. `devcontainer.json` = `image` (placeholder `ghcr.io/ebpro/solen:<profile>-<tag>`), `remoteUser: jovyan` (§4). Compromis : **pas de démon Docker dans le workspace** ; conserve l'avantage envbuilder (pas de pod privilégié).
2. **(b) Coder Dev Containers Integration** — approche documentée (`@devcontainers/cli` + vrai démon Docker, recommandée par Coder ; templates d'exemple `coder/coder` `devcontainer-docker` / `devcontainer-kubernetes`). Compromis : conteneur privilégié sur K8s — coût sécurité/infra que le chemin envbuilder existe pour éviter.
3. **(c) Vérifier auprès des consommateurs solen si `DOCKER_HOST=tcp://docker:2375` est une exigence dure** — **[FAIT CONFIRMÉ]** live : la variable est injectée à la fois par `environment:` du compose **et** par le `postCreateCommand` (`~/.zshrc`) → ce n'est pas un détail cosmétique ; les notebooks qui invoquent `docker` casseront en option (a).

**Blocage documenté** : le pilote ne peut être exécuté qu'après le déploiement. Plan de validation post-déploiement (création du template Coder envbuilder, workspace, vérifications) : §4.6.

### 3.5 OIDC — variables Coder v2.39.7 consolidées

**Source primaire** : `coder.com/docs/@v2.39.7/admin/users/oidc-auth/` + `.../oidc-auth/refresh-tokens` (doc épinglée sur la version), recoupée sur les fichiers raw taggés v2.39.7. **[FAIT CONFIRMÉ — confiance 95]**

**⚠️ Avertissement famille de variables** : à v2.39.7 seule la **famille non numérotée `CODER_OIDC_*`** est documentée (fournisseur unique). **`CODER_OIDC_1_*` n'est pas documenté** — c'était une supposition périmée du résumé OPS-58 (`docs/ops58-recovery.md` l. 58 et l. 100). **Ne jamais l'utiliser.**

| # | Variable | Rôle / type | Défaut | Note |
|---|---|---|---|---|
| 1 | `CODER_OIDC_ISSUER_URL` | requis | — | `https://keycloak.ebruno.fr/realms/platform` (realm `platform`) |
| 2 | `CODER_OIDC_CLIENT_ID` | requis | — | client Keycloak `coder` |
| 3 | `CODER_OIDC_CLIENT_SECRET` | **secret** | — | **env only, jamais dans un YAML** ; référence Vault : `secret/data/coder` (aucune valeur ici). *(implémenté C1/C3 : ESO `coder-oidc` ← feuille `secret/keycloak#clientSecretCoder`)* |
| 4 | `CODER_OIDC_EMAIL_DOMAIN` | liste de chaînes | — | restreint les domaines email acceptés |
| 5 | `CODER_OIDC_SCOPES` | liste | `openid,profile,email` | ajouter `offline_access` pour activer les refresh tokens *(fait en C1)* |
| 6 | `CODER_OIDC_EMAIL_FIELD` | chaîne | `email` | revendication email de l'IdP |
| 7 | `CODER_OIDC_USERNAME_FIELD` | chaîne | `preferred_username` | revendication username |
| 8 | `CODER_OIDC_IGNORE_EMAIL_VERIFIED` | bool | — | **échappatoire** : fait implicitement confiance à tous les emails upstream ; préférer corriger la claim `email_verified` du realm |
| 9 | `CODER_OIDC_IGNORE_USERINFO` | bool | — | contourne l'appel userinfo |
| 10 | `CODER_OIDC_AUTH_URL_PARAMS` | mapping YAML | — | paramètres d'auth URL (variant Google : `{"access_type":"offline","prompt":"consent"}`) — non requis pour Keycloak standard |
| 11 | `CODER_OIDC_SIGN_IN_TEXT` | chaîne | — | cosmétique (libellé du bouton) |
| 12 | `CODER_OIDC_ICON_URL` | chaîne | — | cosmétique (icône du bouton) |

**Variables adjacentes** : `CODER_DISABLE_PASSWORD_AUTH=true` (désactive l'auth mot de passe lorsqu'OIDC est la seule voie) ; `CODER_TLS_CLIENT_CERT_FILE` / `CODER_TLS_CLIENT_CERT_KEY_FILE` (mTLS) ; `CODER_SCIM_AUTH_HEADER` (**Premium**).

**Paramétrage Keycloak attendu** **[FAIT CONFIRMÉ]** :
- Issuer : `https://keycloak.ebruno.fr/realms/platform` (realm `platform`).
- Redirect URI à enregistrer sur le client `coder` : **`https://coder.ebruno.fr/api/v2/users/oidc/callback`**.
- Le client doit être déclaré dans **les deux sources** du keycloak-reconciler (`kubernetes/keycloak-realm/platform-realm-configmap.yaml` + `bootstrap/keycloak-reconciler/configmap.yaml`) — *(fait en C3)*.

**Caveat à connaître** **[HYPOTHÈSE]** : les métadonnées type/défaut du config-reference sont indexées à `main` / v2.39.5 ; les **noms** sont confirmés v2.39.7, les **défauts** sont probablement identiques (à revérifier depuis le tarball ou la doc épinglée avant implémentation).

**Caveat refresh tokens** **[FAIT CONFIRMÉ]** : après activation des refresh tokens (`offline_access`), **tous les utilisateurs existants doivent se déconnecter puis se reconnecter** (source : doc refresh-tokens v2.39.7).

### 3.6 Endpoint d'accès

**[FAIT CONFIRMÉ]** — filtre réseau côté VLAN utilisateur : ports **80/443 filtrés** ; 22/6443/4000 ouverts (`docs/network/user-vlan-web-port-filter-20261219.md`, cité dans `docs/ops58-recovery.md` l. 18 / l. 52).

**[FAIT CONFIRMÉ]** — vérification nœud **2026-12-21** sur `compute-lsis-2` : `curl https://127.0.0.1:443 -H "Host: keycloak.ebruno.fr"` → **302** (host inconnu → 404). Le DNAT `svclb` → Traefik fonctionne sur le trafic loopback/local (`docs/ops58-recovery.md` l. 18, 52, 83–95, 117).

**[FAIT CONFIRMÉ]** — DNS `coder.ebruno.fr` **prêt** : zone OVH, résout `10.2.248.31` (dig mesuré par l'humain, note Plane **2026-12-22 10:18**). **Le DNS ne lève pas le filtre VLAN.**

**Voie viable** (le tunnel contourne le filtre : port 22 prouvé ouvert) :
```
ssh -L 8443:127.0.0.1:443 <node>        # ex. compute-lsis-2
# /etc/hosts : 127.0.0.1 coder.ebruno.fr
# navigateur  : https://coder.ebruno.fr:8443
```
- SNI/Host = `coder.ebruno.fr` → le matcher `Host(...)` de Traefik ignore le port ; **[HYPOTHÈSE]** le SAN du certificat correspondra (contingent à l'émission du certificat ACME Traefik pour `coder.ebruno.fr` post-déploiement) → pas d'alerte TLS ; websockets supportés par Traefik (`docs/ops58-recovery.md` l. 89–97). L'alternative `--resolve coder.ebruno.fr:8443:127.0.0.1` évite `/etc/hosts`.
- `CODER_ACCESS_URL=https://coder.ebruno.fr` est la valeur canonique pour que les redirections OIDC et les URLs d'apps soient correctes (`docs/ops58-recovery.md` l. 93).

**Checklist de vérification post-déploiement** **[RECOMMANDATION]** :
1. `ssh -L 8443:127.0.0.1:443 <node>` tenu en avant-plan (ou background borné).
2. `curl -skI https://coder.ebruno.fr:8443/` (avec `--resolve` ou hosts) → réponse Traefik/Coder (et non 404 du router).
3. `curl -skI https://coder.ebruno.fr:8443/api/v2/users/oidc/callback` → route présente.
4. Login navigateur → redirection `keycloak.ebruno.fr/realms/platform` → retour callback → session ouverte.
5. Création d'un workspace depuis le template envbuilder §4 (cf. §4.6).

**Blocage documenté pour CDE-1** : la vérification bout-en-bout côté laptop est un item **post-déploiement** ; les artefacts de déploiement étant hors périmètre CDE-1, elle n'est pas exécutable ici.

### 3.7 Annexe ARC (addendum opérateur — externe à Coder)

> Addendum demandé par l'opérateur. **ARC n'a aucun lien avec l'écosystème Coder** : « ARC runner » = **Actions Runner Controller** (`github.com/actions/actions-runner-controller`). La recherche d'issues Coder pour « ARC » renvoie `total_count=0`. *(confiance scout 88)*

**Verdict [FAIT CONFIRMÉ]** : le sidecar-avec-runner est un mécanisme **documenté et supporté** dans ARC — **pas un anti-pattern**. Les `containerMode` intégrés sont l'implémentation supportée par défaut (best practice dans le design ARC) ; les sidecars arbitraires sont documentés mais avancés.

**Mécanique** **[FAIT CONFIRMÉ]** :
- `containerMode: dind` (template par défaut) = init container `init-dind-externals` + conteneur runner + **sidecar dind** (`docker:dind`, `privileged: true`, `restartPolicy: Always`, startupProbe `docker info`, volume `dind-sock` emptyDir partagé sur `/var/run`, `DOCKER_HOST=unix:///var/run/docker.sock`, `RUNNER_WAIT_FOR_DOCKER_IN_SECONDS=120`). Sur K8s ≥ 1.29, dind tourne en **sidecar natif** (`initContainers` + `restartPolicy: Always`).
- Conteneurs supplémentaires arbitraires via le passthrough PodSpec `template` (fixtures du chart `values_extra_containers.yaml`, `values_dind_merge_spec.yaml` — réseautage `runner ↔ sidecar` same-pod via localhost, ex. `tcp://localhost:9999`).
- Sidecars sur le pod listener explicitement documentés (renommer le conteneur listener en fait un sidecar ; ADR `2023-07-18-customize-listener-pod.md`, sémantique de merge).

**Caveats** **[FAIT CONFIRMÉ]** :
- dind exige `privileged: true` ; `docker:dind-rootless` porte les limitations connues de Docker.
- **Fragilité au drift d'image** : issue `actions/actions-runner-controller#3159` (ouverte depuis 2023-12-15) — changement d'entrypoint de `docker-library/docker` ayant cassé le démarrage du sidecar dind en boucle de redémarrage de 120 s → **épingler les versions** controller / chart / image runner.
- Les pods éphémères par job donnent nettoyage/isolation automatiques (le pod est la frontière).
- Posture sécurité officielle : pods opérateur et runner dans des **namespaces distincts**, références de secrets jamais en clair, isolation vis-à-vis des charges de production, collecte de logs sur controller/listeners/runners éphémères.
- Les modes legacy (`RunnerDeployment` / `ActionsRunnerSet` / `HorizontalRunnerAutoscaler`) sont communauté-maintenus (discussion #2775) ; le mode supporté actuel = charts `gha-runner-scale-set`.
- Le passthrough PodSpec arbitraire est documenté mais **« may be outside the scope of what GitHub Support can assist with »** (WARNING sur chaque section de personnalisation PodSpec).

**Pertinence CDE-1** : point de comparaison CI **externe** uniquement (pods éphémères par job vs workspaces Coder persistants) ; **aucun chemin d'intégration Coder**.

### 3.8 Points de décision humaine (CDE-1 — historiques)

1. **Semis Vault `secret/data/coder`** — *(implémenté en C3 : feuille partagée `secret/keycloak#clientSecretCoder` seedée par le Job one-shot `coder-oidc-secret-seed` — le reconciler crée le client mais ne seed PAS Vault, plus de feuille `secret/data/coder` dédiée ; reste le seed HITL `secret/data/postgresql/coder` pour la DB, §5(a))*. Aucune valeur de secret n'apparaît dans ce dépôt.
2. **Acquiescement du hostname `coder.ebruno.fr`** — certificat TLS via Traefik (ACME). DNS **déjà prêt** côté humain (zone OVH, `10.2.248.31`, dig du 2026-12-22) ; rappel : le DNS ne lève pas le filtre VLAN 80/443, l'accès passe par le tunnel.
3. **Acquiescement du verdict GO du gate de capacité** — mesures du 2026-12-21 (§3.1), non re-mesurées.
4. **Choix de l'option pilote devcontainer** — (a) envbuilder sans Docker interne **[recommandée]**, (b) Dev Containers Integration avec démon privilégié, (c) audit préalable des consommateurs solen sur le besoin de `DOCKER_HOST` (§3.4).

### 3.9 Risques (CDE-1 — repris)

- **envbuilder en mode maintenance** — « no new features are planned » (README) ; refus compose/dind permanent (#236). Le pilote (a) reste viable mais sans évolution upstream.
- **Drift d'images** — placeholder `ghcr.io/ebpro/solen:<profile>-<tag>` : un tag mouvant casse la reproductibilité ; figer profil+tag à la création du template. Leçon ARC #3159 transposable : épingler les versions. **[HYPOTHÈSE]** sur l'effet côté solen.
- **Provenance du vendor** — asset de release GitHub figé par version ; provenance + digest documentés (`helm/vendor/coder/PROVENANCE.md`).
- **Métadonnées OIDC indexées v2.39.5** — défauts probablement identiques, à revérifier (§3.5).
- **Endpoint** — DNS prêt ≠ accessible depuis le VLAN user (filtre 80/443) ; dépend du tunnel, vérification laptop post-déploiement (§3.6).
- **Option (b)** — pod privilégié K8s : coût sécurité/infra, à arbitrer humainement.
- **`CODER_OIDC_IGNORE_EMAIL_VERIFIED=true`** — fait implicitement confiance à tous les emails upstream ; préférer corriger la claim `email_verified` du realm.
- **Annexe ARC** — dind `privileged: true`, drift d'image (#3159), personnalisation PodSpec hors du périmètre du support GitHub.

---

## 4. Pilote devcontainer (fold de `.cde3-inputs/README.md`)

Adaptation du `devcontainer.json` du template **solen** (`github.com/ebpro/jupyter-base`, branche `develop`, fichier `devcontainer/template/devcontainer.json`) vers une version **compatible envbuilder** (le moteur utilisé par Coder pour transformer un `devcontainer.json` en image de workspace, sans démon Docker dans le pod).

### 4.1 Fichier adapté

```json
{
  "name": "Solen - envbuilder pilot (CDE-1)",
  "image": "ghcr.io/ebpro/solen:<profile>-<tag>",
  "remoteUser": "jovyan"
}
```

**Placeholders** : `<profile>` (nom de profil solen) et `<tag>` — à substituer au moment de la création du template Coder (ou via les variables du template). Ne pas inventer de valeur : la liste des profils/tags publiés est à lire dans `github.com/ebpro/jupyter-base` (registre ghcr.io).

Note : **[HYPOTHÈSE]** le support `dockerComposeFile` côté Coder/envbuilder est UNKNOWN côté pilote au sens du protocole Coder (« support unknown ») — mais envbuilder le refuse (#236) → **éviter** `dockerComposeFile` (et `service`).

### 4.2 Ce que fait le template solen d'origine

**[FAIT CONFIRMÉ]** (source live `devcontainer/template/devcontainer.json`) :

- `dockerComposeFile: ["docker-compose.dind.yml"]`, `service: "devcontainer"`.
- `workspaceFolder: "/home/jovyan/work/local"`, `remoteUser: "jovyan"`.
- `forwardPorts: []`, `features: {}`, `remoteEnv: {}` (vides).
- `customizations.vscode` : extensions Python/Jupyter/Docker/PR/EditorConfig + settings (profil terminal zsh, `python.defaultInterpreterPath: /opt/conda/bin/python`, watcher excludes, formatOnSave).
- `postCreateCommand` : ajoute `unset DOCKER_HOST` puis `export DOCKER_HOST=tcp://docker:2375` dans `~/.zshrc`.

**[FAIT CONFIRMÉ]** (source live `devcontainer/template/docker-compose.dind.yml`) :

- Service `docker` : image `docker:27-dind`, `privileged: true`, `DOCKER_TLS_CERTDIR: ""`, volume `docker-data`, healthcheck `docker info`.
- Service `devcontainer` : image `${IMAGE_REPO}/${IMAGE_NAME}:${IMAGE_TAG}`, `user: jovyan`, `working_dir: /home/jovyan/work/local`, **`DOCKER_HOST: tcp://docker:2375` dans `environment:`**, volume `${PWD}:/home/jovyan/work/local:cached`, `depends_on: docker (service_healthy)`, `command: sleep infinity`.
- Les variantes `dind-postgres`, `postgres`, `mysql` ajoutent des sidecars PostgreSQL 16 / MySQL 8 via le même mécanisme compose.

**[FAIT CONFIRMÉ]** (evidence pack, lecture du README `jupyter-base`) : solen = images composées par profil (générées en `generated/Dockerfile` + `docker-bake.hcl`), publiées comme `ghcr.io/ebpro/solen:<profile>-<tag>`.

### 4.3 Tableau des clés : supprimées vs conservées (support envbuilder)

Support envbuilder d'après `github.com/coder/envbuilder` : `README.md` (mode maintenance, « no new features are planned »), `docs/devcontainer-spec-support.md`, `docs/usage-with-coder.md`, et l'issue `coder/envbuilder#236` « devcontainer: support docker-compose » (**CLOSED not_planned, 2026-11-16** — refus permanent).

| Clé solen | Décision | Preuve / justification |
|---|---|---|
| `dockerComposeFile` | **Supprimée** | Non supportée par envbuilder — refus permanent (#236 `not_planned`, 2026-11-16 ; spec-support). |
| `service` | **Supprimée** | Liée à `dockerComposeFile` (même refus, #236). |
| Orchestration dind (`docker:27-dind`, `privileged: true`, `DOCKER_TLS_CERTDIR`, healthcheck, volume `docker-data`) | **Supprimée** | `privileged` / `capAdd` / `securityOpt` ne font pas partie du support envbuilder (spec-support). |
| `workspaceFolder: /home/jovyan/work/local` | **Supprimée** | Non supportée par envbuilder (spec-support). |
| `forwardPorts: []` | **Supprimée** | Non supportée par envbuilder (spec-support) ; vide dans la source. |
| `postCreateCommand` (lignes `DOCKER_HOST` → `~/.zshrc`) | **Supprimée** | Aucun démon Docker dans le workspace sur la voie envbuilder → la variable ne pointe vers rien. Aucun autre usage de `postCreateCommand` n'est attesté dans la source. |
| `customizations.vscode` (extensions + settings) | **Supprimée** | Support envbuilder partiel seulement (#43, workaround). Les réglages éditeur ne conditionnent pas le pilote ; à réintroduire plus tard si un besoin VS Code Remote est établi. **[RECOMMANDATION]** |
| `features: {}`, `remoteEnv: {}` | **Non recopiées** | Vides dans la source (aucun effet). |
| `remoteUser: "jovyan"` | **Conservée** | Supportée (divergence documentée de la spec pour `remoteUser`/`containerUser`). |
| Image solen (dans le compose : `${IMAGE_REPO}/${IMAGE_NAME}:${IMAGE_TAG}`) | **Déplacée dans `image`** avec placeholder | Clé `image` supportée par envbuilder. Placeholder `ghcr.io/ebpro/solen:<profile>-<tag>` — format documenté dans le README `jupyter-base` ; **aucun tag concret inventé**. |
| `name` | **Adaptée** | Métadonnée sans effet fonctionnel : `"Solen - envbuilder pilot (CDE-1)"`. |

### 4.4 Verdict de risque : compose + dind est impossible sur envbuilder

**[FAIT CONFIRMÉ]** — le couple `dockerComposeFile` + sidecar dind `privileged: true` ne peut pas être servi par envbuilder : refus permanent (#236 `not_planned`), et `privileged` est hors spec-support. Sur la voie envbuilder « pure », l'accès à un démon Docker *dans* le workspace n'existe pas.

| Option | Description | Compromis |
|---|---|---|
| **(a) Restructurer sur les primitives supportées par envbuilder** | `image` + `remoteUser` seulement (ce fichier). | **Perte du Docker-in-workspace** (`docker build`, `docker compose`, conteneurs locaux). Conserve l'avantage envbuilder : pas de conteneur privilégié sur K8s. **Retenue pour le pilote.** |
| **(b) Coder Dev Containers Integration** (approche documentée : `@devcontainers/cli` + vrai démon Docker, recommandée par Coder ; templates d'exemple `devcontainer-docker` / `devcontainer-kubernetes` dans `coder/coder`) | Le devcontainer s'exécute avec un vrai démon Docker. | Exige un conteneur privilégié dans le pod sur Kubernetes — coût sécurité/infra que le chemin envbuilder existe précisément pour éviter. Supporte en revanche compose+dind à l'identique du template solen. |
| **(c) Vérifier auprès des consommateurs solen si `DOCKER_HOST=tcp://docker:2375` est une exigence dure** | Audit d'usage : qui, dans la flotte Quarto, dépend d'un démon Docker interne. | **[FAIT CONFIRMÉ]** dans la source live : `DOCKER_HOST=tcp://docker:2375` est (1) injecté dans `environment:` du service `devcontainer` par `docker-compose.dind.yml`, et (2) ajouté à `~/.zshrc` par le `postCreateCommand`. Ce n'est donc pas un détail cosmétique : au minimum les notebooks/profils qui invoquent `docker` échoueront en (a). **[HYPOTHÈSE]** le besoin réel de dind (vs utilisation d'images via une autre voie) reste à confirmer par les consommateurs. |

**[RECOMMANDATION]** — pour le pilote CDE-1 : option (a), périmètre « aucune dépendance Docker interne » ; si l'audit (c) révèle une exigence dure, basculer sur (b) et en assumer le coût (pod privilégié). Décision humaine attendue (§3.8 point 4).

### 4.5 Notes de flux envbuilder + Coder

**[FAIT CONFIRMÉ]** (evidence pack, `coder/envbuilder` `docs/usage-with-coder.md` + README) :

- `ENVBUILDER_INIT_SCRIPT` doit exécuter le script d'init de l'agent Coder dans l'image.
- L'image doit fournir `curl`/`wget` et `busybox`.
- Variables d'agent : `CODER_AGENT_TOKEN` (obligatoire), `CODER_AGENT_URL` (optionnelle) — valeurs jamais écrites ici (référence Vault : `secret/data/coder` ; note C3 : credentials OIDC vivent dans `secret/keycloak#clientSecretCoder`, aucun secret écrit).
- Sélection de branche via `#refs/heads/<branch>`.
- Le résultat de l'exécution de ce `devcontainer.json` est une image transformée par envbuilder, pas un `docker compose up`.

**[HYPOTHÈSE]** — l'image solen (profil choisi) doit exposer `curl`/`wget` + `busybox` et l'utilisateur `jovyan` ; à vérifier à la première construction du template (post-déploiement).

### 4.6 Plan de validation post-déploiement

Une fois le serveur Coder déployé et accessible (chemin tunnel §5(g)) :

1. Créer un template Coder basé sur envbuilder (UI ou CLI) pointant ce dépôt (ou une copie du fichier dans `jupyter-base`) et le `devcontainer.json` §4.1 ; renseigner le placeholder `<profile>-<tag>` avec un tag **réellement publié** de `ghcr.io/ebpro/solen`.
2. **[HYPOTHÈSE]** vérifier que l'image solen satisfait les prérequis envbuilder §4.5 (curl/wget/busybox, init de l'agent Coder).
3. Créer un workspace depuis le template ; vérifier : démarrage du pod (pas de conteneur privilégié), agent Coder connecté, utilisateur `jovyan`, absence d'attente de `docker` ou de `DOCKER_HOST`.
4. Test fonctionnel : ouvrir un terminal, lancer un notebook Python (et un notebook de la flotte Quarto typique) ; **constater l'échec attendu de toute commande `docker`** (conséquence de l'option (a)).
5. Vérification bout-en-bout depuis le laptop (tunnel + OIDC + workspace) : item post-déploiement ; le côté nœud (DNAT svclb loopback → Traefik, 302 sur `keycloak.ebruno.fr`) est déjà vérifié (2026-12-21).

---

## 5. Runbook post-merge (ordonné)

### (a) Seed Vault — feuille `secret/data/postgresql/coder` (HITL, hors git)

Prérequis du Cluster CNPG `coder-db` + ESO `coder-db-external-secret` (C2). Clés : `url`, `username`, `password`.

- `password` = `openssl rand -hex 24` (jamais imprimé).
- `url` : si le mot de passe contient des caractères spéciaux (`/ @ # = : + ?`), **URL-encoder** avant de l'embarquer (`AGENTS.md` — connection strings).
- Root token : lu depuis le Secret K8s `vault-init` (`kubectl -n vault get secret vault-init`), **passé par stdin** (jamais par un prompt ni en argument visible).
- Chemins `vault kv put` : **user-paths** (`secret/postgresql/coder`), **JAMAIS** de préfixe `secret/data/` (double-écriture KV-v2 ; loi AGENTS.md) ; ce CLI n'a pas de `kv merge` → **re-`put` complet** du dict (préserver les 3 clés).
- Valeur : jamais écrite dans le git ni dans un commentaire Plane — référence de chemin seulement.

### (b) DNS — vérifier/créer `coder.ebruno.fr` (HITL, hors git)

Enregistrement A `coder.ebruno.fr` → IP LAN `10.2.248.31` (mesuré prêt côté humain 2026-12-22, dig ; à revérifier avant merge). Sans DNS : le Host matcher Traefik ne reçoit aucun trafic et l'ACME DNS-01 échoue. Rappel : le DNS ne lève PAS le filtre VLAN 80/443 (§5(g)).

### (c) Merge → propagation ArgoCD

Ordre attendu des vagues : **11** (`ingress` — `coder-ingress.yaml`) → **15** (`postgresql-manifests` — ns `coder`, Cluster `coder-db`, DatabaseRole, ESO `coder-db-external-secret` + `coder-oidc-external-secret`, backup) → **20** (app `coder` — chart + values). Le reconciler (cron `*/15`) crée le client `coder` dans Keycloak à sa première exécution post-deploy — **mais ne pousse PAS le secret dans Vault** : son CronJob n'injecte aucun `VAULT_ADMIN_TOKEN`, `push_to_vault()` fail-closed (« skipping clientSecretCoder (no token) » — mesuré job `keycloak-reconciler-29971710`, 2026-12-26T16:30Z). Le secret généré à la création est donc **jeté** ; le seed est fait par le Job one-shot **`coder-oidc-secret-seed`** (`kubernetes/keycloak-realm/coder-oidc-secret-seed-job.yaml`, ns `vault`, idempotent skip-if-exists) : il réémet le secret via l'API admin Keycloak (mot de passe admin lu depuis la même feuille Vault `secret/keycloak#adminPassword` — équivalence sha12 prouvée avec le Secret `keycloak-secrets`) et fait un RMW complet de la feuille. Ne JAMAIS ajouter `VAULT_ADMIN_TOKEN` au CronJob reconciler (root token permanent dans un cron `*/15` — décision lead 2026-12-26).

### (d) États transitoires ATTENDUS (ne pas paniquer, ne pas patcher à la main)

- **ESO `coder-db-external-secret`** : `SecretSynced error` tant que `secret/data/postgresql/coder` n'est pas seedé (§5(a)) → ré-essai automatique, auto-résolu après seed.
- **ESO `coder-oidc`** : `SecretSynced error` tant que la propriété `clientSecretCoder` n'existe pas dans `secret/keycloak` (création du client par le reconciler ≤15 min, **puis** passage du Job `coder-oidc-secret-seed`, puis ESO ≤5 min) → auto-résolu. Si le job n'est pas encore passé (merge non propagé), l'ESO reste rouge normalement — vérifier `kubectl -n vault get job coder-oidc-secret-seed`.
- **Pod `coder-*`** : `CreateContainerConfigError` tant que le Secret `coder-oidc` n'existe pas (chaîne ci-dessus) → auto-résolu.
- **Traefik `backend not found`** : l'IngressRoute (wave 11) lande avant le Service (wave 20) → transitoire cosmétique.

### (e) Vérifications post-deploy

1. ArgoCD : apps `coder-db` (via `postgresql-manifests`) et `coder` **Synced + Healthy**.
2. Pod `coder` : `1/1 Running` (zéro CrashLoopBackOff).
3. Canari : Probe `sso-canary-coder` (ns `kube-prometheus`) → série `probe_success` = **1** (sain = 200 sur l'authorize Keycloak ; 400 = dérive de redirect_uri du client).
4. Login OIDC : navigateur → `https://coder.ebruno.fr:8443` (tunnel §5(g)) → redirection Keycloak → retour callback → session ouverte.

### (f) `CODER_DISABLE_PASSWORD_AUTH=true` — déjà posé (fixup `828f3f0` sur main ; `6945eb3` = SHA pré-rebase, obsolète)

Preuve : docs v2.39.7 `configuration-reference.md` § Disable password authentication. **Prérequis ops** : vérifier IMMÉDIATEMENT post-deploy qu'un compte owner peut signer via Keycloak. Si blocage admin : **recovery = git revert du fixup `828f3f0` (re-disable)** → redeploy → créer le premier admin par la voie locale → re-disabler. Se référer à la section docs v2.39.7 `configuration-reference.md` (ne pas inventer de commande).

### (g) Accès depuis le VLAN utilisateurs

Les ports `:80`/`:443` sont filtrés côté campus depuis `10.2.251.0/24` (`docs/network/user-vlan-web-port-filter-20261219.md`). Voie : tunnel SSH + resolve/hosts :

```
ssh -L 8443:127.0.0.1:443 <nœud>           # ex. compute-lsis-2
# option A : /etc/hosts → 127.0.0.1 coder.ebruno.fr
# option B : curl --resolve coder.ebruno.fr:8443:127.0.0.1 https://coder.ebruno.fr:8443/
# navigateur : https://coder.ebruno.fr:8443
```

`ss -tln` est **mensonger** (DNAT `svclb` noyau, pas de socket userland sur :443) — toujours tester par une **connexion TCP réelle**.

---

## 5 bis. Runbook — création du template Coder `solen-pilot` (pilot CDE-3)

Template `solen-pilot` (org Coder `coder`) : pilote **DP4-a** — envbuilder **sans démon Docker** dans le workspace, adapté de l'exemple officiel `coder/coder` `examples/templates/kubernetes-devcontainer` (modules **code-server + jetbrains retirés** — anti-goals CDE-3). Workspaces dans le namespace `coder`, RBAC `coder-workspace-perms` **namespace-scoped** (pods / pvc / deployments).

**Source versionnée (recovery)** : `docs/coder-templates/solen-pilot/` (`main.tf`, `README.md`, `PROVENANCE.md`).

**FAIT STRUCTUREL** : le template vit en **DB Coder** (table `template_versions`), **PAS en git**. Un reset de la DB le ferait disparaître → la recovery est un **re-push** depuis la source versionnée `docs/coder-templates/solen-pilot/` (raison de son commit).

### (a) Pins et sources

- Envbuilder : `ghcr.io/coder/envbuilder:1.3.0` (**jamais `:latest`**) — défaut du paramètre `devcontainer_builder`.
- Image devcontainer pilote : `ghcr.io/ebpro/solen:quarto-full-develop` (multi-arch ; user `jovyan` uid 1001 — vérifié au premier build).
- Repo pilote public : `https://github.com/ebpro/coder-pilot` (`devcontainer.json` à la racine) — défaut du paramètre `repo`.

### (b) Login CLI — SSO-only

Le déploiement pose `CODER_DISABLE_PASSWORD_AUTH=true` : `coder login https://coder.ebruno.fr` affiche `https://coder.ebruno.fr/cli-auth` — page **one-shot** : l'utilisateur doit être **déjà loggé SSO** dans le navigateur, puis coller le token au prompt « Paste your token here: ».

Le token se **pipe par stdin**. Sous un terminal **sans TTY**, il faut un **pty** :

```
printf '%s\n' "$TOKEN" | script -qec "./coder login https://coder.ebruno.fr" /dev/null
```

(Aucun secret écrit ici — le token ne quitte jamais l'env de la session.)

### (c) Push du template

```
coder templates push solen-pilot -d docs/coder-templates/solen-pilot -O coder -m "..."
```

Prompt de confirmation → répondre `yes` par stdin. Warning `.terraform.lock.hcl` absent = **attendu / bénin**.

### (d) Promotion owner — op data-level réversible

Le compte owner initial `admin` est **inutilisable** (password-auth désactivé + jamais connecté) ; `bruno` (OIDC **JIT**) naît **sans rôle** → `Forbidden` au push.

Correction (psql **stdin** sur `coder-db-1`, ns `coder` ; table `users`, colonne `rbac_roles` ; rôles org dans `organization_members.roles`) :

```sql
UPDATE users SET rbac_roles='{owner}' WHERE username='bruno';
```

Rollback : `rbac_roles='{}'`. **Pas de restart nécessaire**.

### (e) Preuve bout-en-bout 2026-12-30

Workspace `pilot-test` : build `succeeded` — PVC `10Gi` `local-path` `Bound`, « Built image! 2m12s », clone `426ms`, agent connecté, usage réel VSCode validé par l'humain.

**Bruit attendu à ignorer** : erreurs agent `docker ps` / `refresh containers failed` (pas de daemon → conception DP4-a).

### (f) Autostop 8h — activation 2026-12-31 (template v2.1)

**Mécanique** : l'autostop est **natif/core** (aucun module registre). Il se configure au niveau **template** via `default_ttl_ms` (+ `activity_bump_ms`), hérité par les workspaces **créés depuis** le template ; un workspace peut porter son propre TTL (override) tant que `allow_user_autostop=true` (défaut core). Restreindre l'override utilisateur (`--allow-user-autostop=false`) est une fonction **Premium** — non utilisée.

**Activation** (config serveur, pas de changement `main.tf`, pas de re-push) :

```
coder templates edit solen-pilot --default-ttl 8h -O coder   # duration Go acceptée : 8h
```

- Avant : `default_ttl_ms = 0`, `activity_bump_ms = 3600000` (1h, défaut — **inchangé**).
- Après : `default_ttl_ms = 28800000` (8h), `activity_bump_ms = 3600000` (`GET /api/v2/templates`).

**Workspaces existants** (l'héritage ne joue qu'à la création) : appliqué via l'API `PUT /api/v2/workspaces/{id}/ttl` corps `{"ttl_ms": 28800000}` → **204** pour `pilot-test` et `pilot-arm64` (ids récupérés via `GET /api/v2/workspaces?owner=me`). Vérification lecture : `GET /api/v2/workspaces/{id}` (et la liste) → `ttl_ms: 28800000` pour les deux ; l'endpoint `GET .../ttl` n'existe pas en lecture (**405**, write-only).

---

## 5 ter. Hardening — quota, métriques, egress, branding (CDE-3)

Branche `agent/CDE-3-coder-hardening` (basée `origin/main`). Chaque artefact = manifeste git uniquement (aucun apply kubectl — le merge + sync ArgoCD fera foi).

### (A) ResourceQuota — `kubernetes/postgresql/coder-resourcequota.yaml`

- **Mesure** : la consommation réelle n'a pas pu être lue par `kubectl` (policy shell `kubectl*` refusée pour l'agent `builders/implement`) ; les chiffres sont **dérivés des sources git** qui déterminent chaque pod du ns :
  - serveur coder (1 pod, `helm/vendor/coder/charts/libcoder/templates/_coder.yaml` : `coder.resources` vide → défauts **requests+limits 2000m / 4096Mi**) ;
  - `coder-db` CNPG (`kubernetes/postgresql/coder-db.yaml` `resources:` : **requests 250m / 512Mi, limits 500m / 1Gi**) ;
  - pod workspace solen-pilot (`docs/coder-templates/solen-pilot/main.tf` : **requests 250m / 512Mi**, **limits cpu = paramètre `cpu` (défaut 2), memory = paramètre `memory` (défaut 4 → 4Gi)**) — 2 workspaces actifs (état mesuré lead 2026-12-31 ; `pilot-test` documenté §5 bis(e)).
  - **Somme avec 2 workspaces** : `requests.cpu = 2750m`, `requests.memory = 5632Mi`, `limits.cpu = 6500m`, `limits.memory = 13312Mi`.
- **Valeurs posées** : `requests.cpu "6"`, `requests.memory 12Gi`, `limits.cpu "10"`, `limits.memory 24Gi`, `pods "20"`.
  - couvre la somme mesurée (marge ×2 pour workspaces supplémentaires) ;
  - laisse démarrer un workspace standard **2 CPU / 8 Gi** : 4+1+8 = 13Gi ≤ 24Gi, 2+0.5+2 = 4.5 CPU ≤ 10 ; **2** workspaces 8Gi tiennent (21Gi ≤ 24Gi), un 3e dépasserait (29Gi) → borne effective ≈ 2 workspaces 8Gi ou ~3 workspaces 4Gi ;
  - borne also cohérente avec le headroom nœud `compute-lsis-2` mesuré 2026-12-21 (§3.1 : ≈ 25 GiB / 16 CPU en marge requests-based) : `requests.memory 12Gi` ≤ 25 GiB, `requests.cpu 6` ≤ 16 CPU.
- **Emplacement / ordre de sync** : posé dans `kubernetes/postgresql/` (app `postgresql-manifests`, wave 15) qui porte DÉJÀ `coder-namespace.yaml` (sync-wave **-1**) et tous les manifests coder-db. `kubernetes/coder/` comme chemin AppSet est **exclu** : `bootstrap/appset-manifests.yaml` nomme l'Application `{{path.basename}}` → `coder` collisionnerait avec l'Application standalone `coder` (`bootstrap/app-coder.yaml`). La quota est en sync-wave **0** dans la même app → le ns (wave -1) existe toujours avant elle (pas de race).
- **Risque résiduel** : une ResourceQuota avec `requests/limits cpu+memory` impose que TOUT pod du ns déclare ces requests ET limits, sinon l'API server refuse sa création. Les 3 formes de pods actuelles les déclarent ; un pod ad-hoc sans resources (ex. `kubectl run`) sera rejeté — attendu.

### (B) Métriques Prometheus — `kubernetes/observability/coder-metrics.yaml` + values `CODER_PROMETHEUS_ENABLE`

- **Support chart** : le chart vendu 2.39.9 n'a **AUCUN ServiceMonitor natif** (grep `servicemonitor` sur `helm/vendor/coder/` : 0 occurrence). Le Service rendu (`coder`, port `http` 80) n'expose pas le port metrics.
- **Endpoint** : `CODER_PROMETHEUS_ADDRESS` défaut **0.0.0.0:2112** (chart `templates/_coder.tpl`), mais l'endpoint ne vit QUE si `CODER_PROMETHEUS_ENABLE="true"` — le chart ne déclare le containerPort `prometheus-http` **2112** que dans ce cas (`_coder.tpl` l.113-123). D'où l'ajout de l'env dans `helm/releases/coder/values.yaml` + bump `?v=2` → **`?v=3`** dans `bootstrap/app-coder.yaml` (cache-buster ArgoCD).
- **Manifeste** : Service `coder-metrics` (ns coder, ClusterIP, port `metrics` 2112 → targetPort 2112, selector = labels du pod chart `app.kubernetes.io/name: coder` + `instance: coder`) + ServiceMonitor `coder` (ns coder, label `release: kube-prometheus` — convention repo ; Prometheus a `serviceMonitorSelectorNilUsesHelmValues: false` → accepté) scrapant `/metrics` toutes les 30s (scrapeTimeout 10s).
- **Non-exposition** : le port 2112 n'est PAS ajouté au Service public `coder` (IngressRoute ne route que le port 80).
- **Chemin `/metrics`** : **[HYPOTHÈSE]** endpoint promhttp standard de Coder ; à confirmer au premier scrape (Prometheus Targets : job `coder-metrics` → 200).
- **Effet au merge** : l'env modifie le pod template → rollout du Deployment `coder` (attendu).

### (C) Egress des pods workspace — `kubernetes/cilium/coder-workspace-egress.yaml`

- **Portée** : `CiliumNetworkPolicy` egress-only dont le `endpointSelector` cible UNIQUEMENT `app.kubernetes.io/name: coder-workspace` — label du pod-template du template solen-pilot (`docs/coder-templates/solen-pilot/main.tf` l.194). Le serveur coder (labels chart `app.kubernetes.io/name: coder`…) et `coder-db` (CNPG) ne sont **pas** affectés.
- **Règles** (default-deny egress pour les seuls pods workspace) :
  1. DNS vers `kube-dns` (ns `kube-system`, UDP/TCP 53, `rules.dns matchPattern: "*"` — requis pour peupler le cache `toFQDNs`) ;
  2. serveur coder in-cluster (pod `app.kubernetes.io/name: coder` ns coder, port **8080**) ;
  3. sortie publique `https://coder.ebruno.fr` = `CODER_AGENT_URL` : `toCIDR 10.2.248.31/32` port 443 (nœud `compute-lsis-2`, DNAT svclb→Traefik) + `toEndpoints traefik` ns `kube-system` ports 8443/443 — pattern repris de `kubernetes/cilium/ci-network-policies.yaml` (`woodpecker-pipeline-egress`) ;
  4. FQDN internet : `github.com`, `*.github.com`, `*.githubusercontent.com`, `ghcr.io`, `*.ghcr.io`, `code-server.dev`, `*.code-server.dev`, et `docker.io` (`*.docker.io`, `index.docker.io`, `registry-1.docker.io`, `auth.docker.io`, `production.cloudflare.docker.com`) — ports 80/443 — clone envbuilder, pulls ghcr.io depuis le process envbuilder, install code-server à chaque démarrage (IPs GitHub rotatives → `toFQDNs` obligatoire) ; docker.io est ouvert pour le fallback envbuilder (`ENVBUILDER_FALLBACK_IMAGE` du template = `codercom/enterprise-base:ubuntu`, docker.io — sans ces FQDN le default-deny tuerait ce filet de sécurité).
- **Écriture git-only** : pas d'apply ; une policy dont le selector ne matcherait aucun pod est inerte (échec sûr).
- **Risque résiduel** : les labels cibles sont établis depuis le git (template + chart) ; la vérification live `kubectl get pods -n coder --show-labels` n'a pas pu être faite par l'agent (kubectl refusé) — à confirmer par l'humain avant merge. Un label de pod workspace non conforme rendrait la policy sans effet (pas de blocage réseau).

### (D) Branding — 2 leviers core posés (`CODER_OIDC_SIGN_IN_TEXT` + `CODER_OIDC_ICON_URL`)

- **Posé** dans `helm/releases/coder/values.yaml` (`coder.env`, même forme que les entrées existantes ; aucun bump `?v=` supplémentaire — `?v=3` déjà posé par (B) dans `bootstrap/app-coder.yaml`, un seul merge = un seul cache miss) : `CODER_OIDC_SIGN_IN_TEXT = "Se connecter avec SSO (ebruno)"`. Source de la sémantique : config reference v2.39.7/v2.39.9 — « The text to show on the OpenID Connect sign in button », défaut `OpenID Connect` ; l'UI (site/src/pages/LoginPage/OAuthSignInForm.tsx, v2.39.7) rend `authMethods.oidc.signInText || "OpenID Connect"` → libellé **complet** du bouton (pas un suffixe « Sign in with … »).
- **Icône posée** : `CODER_OIDC_ICON_URL = "/icon/keycloak.svg"` — asset **interne propre** : icône Keycloak embarquée dans le binaire Coder (`site/static/icon/keycloak.svg` au tag v2.39.9, 1903 o ; servie same-origin sur le préfixe `/icon/` par `site/site.go`) ; zéro asset ajouté au repo, zéro hosting nouveau, zéro URL externe. Chemin **relatif** volontaire (l'accès humain passe par le tunnel `:8443`, `:443` filtré depuis le VLAN utilisateur §5(g) → une URL absolue échouerait) ; si l'asset disparaissait à une montée de version, l'image tombe en alt vide et le libellé reste (dégradation cosmétique, pas fonctionnelle).
- **Rappel Enterprise/Premium (inchangé)** : `coder.replicaCount` HA, `coder.workspaceProxy`, `provisionerDaemon` (daemons externes), `CODER_SCIM_AUTH_HEADER`, `--allow-user-autostop=false` (restreindre l'override TTL utilisateur). Aucun logo/thème/apparence globale côté serveur n'est documenté en core.

---

## 6. Capacity & placement

- `nodeSelector: kubernetes.io/hostname: compute-lsis-2` (amd64) — posé en C1 (`helm/releases/coder/values.yaml`).
- `lima-k3s-agent` est arm64 **tainted** (`kubernetes.io/arch=arm64:NoSchedule`) → non éligible ; non compté dans la marge.
- Headroom mesuré le **2026-12-21** sur `compute-lsis-2` : ≈ **25 GiB / 16 CPU** en marge requests-based ; charge Coder estimée 4–8 GiB / 2–4 CPU → marge résiduelle ≈ 17–21 GiB / 12–14 CPU (détail §3.1). Mesures non re-mesurées (anti-goal CDE-1).

---

## 7. Sources

- **Mesures gate / endpoint / chart (session OPS-58 récupérée)** : `docs/ops58-recovery.md` (§ Summary l. 11–18, § Summary FR l. 49–53, l. 83–117).
- **envbuilder** : `raw.githubusercontent.com/coder/envbuilder/main/README.md` ; `.../docs/devcontainer-spec-support.md` ; `.../docs/usage-with-coder.md` ; `api.github.com/repos/coder/envbuilder/issues/236` (CLOSED not_planned 2026-11-16) ; issue #220 (mounts) ; #43 (customizations).
- **Template solen (live 2026-12-22)** : `raw.githubusercontent.com/ebpro/jupyter-base/develop/devcontainer/template/devcontainer.json`, `.../docker-compose.dind.yml`, `.../docker-compose.dind-postgres.yml`, `.../docker-compose.postgres.yml`, `.../docker-compose.mysql.yml` ; README `jupyter-base` (publication `ghcr.io/ebpro/solen:<profile>-<tag>`).
- **Coder Dev Containers** : `coder.com/docs/@v2.36.1/admin/integrations/devcontainers` ; templates d'exemple `coder/coder` `examples/templates/devcontainer-docker`, `devcontainer-kubernetes`.
- **Coder OIDC v2.39.7** : `coder.com/docs/@v2.39.7/admin/users/oidc-auth/` ; `.../oidc-auth/refresh-tokens` ; cross-check raw tag v2.39.7 ; config-reference (métadonnées v2.39.5).
- **ARC (annexe)** : docs.github.com « deploying-runner-scale-sets-with-actions-runner-controller » ; raw chart `actions-runner-controller` (`charts/gha-runner-scale-set/...`, fixtures `values_extra_containers.yaml`, `values_dind_merge_spec.yaml`, `values_listener_template.yaml`, ADR `2023-07-18-customize-listener-pod.md`) ; `api.github.com/repos/actions/actions-runner-controller/issues/3159` ; kubernetes.io blog « native sidecar containers » (2023-08-25).
- **Artefacts git C1-C3** : `bootstrap/app-coder.yaml`, `helm/vendor/coder/` (+ PROVENANCE.md), `helm/releases/coder/values.yaml`, `kubernetes/postgresql/coder-*.yaml`, `kubernetes/postgresql/coder-oidc-external-secret.yaml`, `kubernetes/ingress/coder-ingress.yaml`, `kubernetes/observability/sso-canary-probes.yaml` (`sso-canary-coder`), `bootstrap/keycloak-reconciler/configmap.yaml`, `kubernetes/keycloak-realm/platform-realm-configmap.yaml`.
- **Artefacts hardening (branche `agent/CDE-3-coder-hardening`)** : `kubernetes/postgresql/coder-resourcequota.yaml`, `kubernetes/observability/coder-metrics.yaml`, `kubernetes/cilium/coder-workspace-egress.yaml`, `helm/releases/coder/values.yaml` (`CODER_PROMETHEUS_ENABLE`), `bootstrap/app-coder.yaml` (`?v=3`).
