# Nexus → Reposilite — checklist jour J (decommission)

> Décision humaine 2026-12-02 : Nexus OSS sort, Reposilite prend Maven. npm/nuget/snapshots **non requis** (même décision).
> Ceci est la checklist d'exécution, pas un état fait. Les références `fichier:ligne` ont été re-vérifiées au grep sur le tip
> courant — les recalculer avant chaque geste, l'ajout reposilite a fait bouger les voisins. Règle maison : tout se fait par git,
> **zéro commande live** sur une ressource ArgoCD-managed (les seules exceptions possibles sont des actes d'hôte, signalés comme tels).

## 0. Déjà acquis (fait — ne pas refaire)

- [x] Porte egress CI → Reposilite **LIVE** : `kubernetes/cilium/ci-network-policies.yaml:176-184` — sélecteurs
      `app.kubernetes.io/instance: reposilite` + `k8s:io.kubernetes.pod.namespace: reposilite`, port 8080 ; sélecteur et port
      validés contre le live le 2026-12-02 (commit `f85f78b`). Aucun default-deny entrant sur le namespace `reposilite` — prouvé.
- [x] Parité des 4 ids Maven côté Reposilite : `helm/releases/reposilite/values.yaml:76-114` — `maven-releases` (hosted),
      `maven-central` + `maven-confluent` (proxies), `maven-public` (group drop-in du `maven-public` Nexus).
- [x] Tokens CI provisionnés + en rotation : `kubernetes/ci-rotation/` — `rotation-cronjob.yaml` +
      `fanout-registry-configmap.yaml:33-52` (`ci-reader`, `ci-deployer`, racine management hors cycle), Vault `secret/data/reposilite`.
- [x] **hosted VIDES PRÉALABLEMENT PROUVÉS (2026-12-03)** : anonyme items:[]+continuationToken:null sur les 3 hosted,
      SONDE DE CONTRÔLE POSITIVE sur maven-central (la recherche n'est pas aveugle), comptes CI ESO 401×2, puis ADMIN
      auth=200 counts 0/0/0 sans troncature ; **nexus-backup-s3 PRÉSENT** (3 clés, contenu non testé) ; /dev/sdb1 porte
      d'autres locataires — le nettoyage PV est un geste d'hôte distinct, jamais un effet de bord du prune.

## 1. Consommateurs audités

- **Seul consommateur prouvé** : `bruno/link-shortener`, `.woodpecker.yaml` L75/L168/L287 —
  `http://nexus-nexus3.nexus.svc.cluster.local:8081/repository/maven-public/` (audit Gitea authentifié 2026-12-02).
- `bruno/k8s-quarkus` : **réfuté** — 0 occurrence sur 12 mesures.
- Face GitHub `ebpro/*` : **non auditée** (hors Gitea). À faire via `githubToken` sur une recherche code si besoin avant le jour J.

## 2. Cases ouvertes avant le jour J

- [ ] **Inventaire des artefacts HOSTED `maven-releases`** — copie **unique** sur le PVC 50Gi, `writePolicy: ALLOW_ONCE` :
      rien ne les recrée. Via API/loopback Nexus uniquement (`nexus-nexus3.nexus.svc.cluster.local:8081`) — jamais de patch live.
- [ ] **Bascule link-shortener** : les 3 lignes → base Reposilite, commit dans le repo applicatif (**hors gitops**), puis
      run CI vert prouvé via la nouvelle base.
- [ ] **Secret `nexus-backup-s3`** : référencé `kubernetes/postgresql/nexus-db.yaml:19,22,25`, **jamais défini en git**
      (0 autre occurrence) → s'il existe, il est hors bande. Vérifier son existence/l'impact avant de retirer la chaîne DB (§3.5).

## 3. Jour J — ordre forcé

1. **Supprimer `bootstrap/app-nexus.yaml`** → l'App prune le release Helm entier : StatefulSet, services, config Job
   (`helm/releases/nexus/values.yaml:347`, `ttlSecondsAfterFinished: 0` — jamais réapéré, il part avec l'App),
   sso-sync CronJob, ServiceMonitor. Zéro geste live.
2. **Le quinet atomique — un seul commit.** Retirer l'un sans les autres = `SSOCanaryRedirectDrift` critical contre une
   route volontairement morte, ou cécité de canari sur une route vivante :
   - callback `nexus.ebruno.fr/oauth2/callback` hors des **deux** sources :
     `kubernetes/keycloak-realm/platform-realm-configmap.yaml:1425` + `bootstrap/keycloak-reconciler/configmap.yaml:457` ;
   - sonde `sso-canary-proxy-nexus` hors de `kubernetes/observability/sso-canary-probes.yaml` (:469) ;
   - sonde `edge-fwd-nexus` hors de `kubernetes/observability/fwd-dns-canary-probes.yaml` (:60) ;
   - module `fwd-nexus` hors de `kubernetes/observability/blackbox-exporter.yaml` (:55) ;
   - **bump de l'annotation `configRevision` du Deployment blackbox** (:210, valeur `"2"` → `"3"`) : blackbox ne recharge
     pas son CM à chaud — sans le bump, le module retiré reste en mémoire et la sonde fantôme continue de sonder.
3. **Retirer `--whitelist-domain=nexus.ebruno.fr`** (`kubernetes/oauth2-proxy/oauth2-proxy.yaml:52`) + les 4 fichiers
   `kubernetes/ingress/{nexus-ingress,nexus-api-ingress,nexus-middleware,middleware-strip-spoofable-identity-nexus}.yaml`.
4. **Retirer les ESO** `nexus-ci-credentials-external-secret.yaml` et `nexus-keycloak-admin-external-secret.yaml`
   (`kubernetes/postgresql/`) — après le piège SAML ci-dessous §4.1, qui se décide ici.
5. **Après** migration des artefacts (ou inventaire vide) **et** fin de soak Barman (`retentionPolicy: "14d"`,
   `nexus-db.yaml:13` — le filet de 14 jours doit être purgé exprès, pas par accident) : retirer la chaîne DB —
   `kubernetes/postgresql/nexus-db*.yaml`, le `DatabaseRole` (`database-roles.yaml:19`), le `ScheduledBackup`
   (`scheduled-backups.yaml:33`), l'ESO `nexus-postgresql-external-secret.yaml` (`postgresql/nexus`).
6. **CLOS-PAR-DÉSARMEMENT 2026-12-07** — cette étape visait `helm/releases/velero/values.yaml:36` ; Velero n'a **jamais été installé** (0 CRD / 0 deploy / 0 App mesurés 2026-12-05), le ns `nexus` n'a donc jamais été dans un backup velero effectif. Les artefacts (`helm/releases/velero/` + entrées `gen-helm-apps-full.sh`) sont retirés du git ce jour. Backup réel = Barman→garage + CronJob `traefik-acme`. Rien à faire ici.
7. **Docs** : AGENTS.md — matrice SSO, table CNPG, section « Nexus OSS SSO (RUT) » → note historique ;
   `docs/services.md` — ligne/fiche Nexus supprimées (cette page reste comme archive).

## 4. Pièges nommés

1. **`CLIENT_SECRET_NEXUS_SAML`** — vit dans le *template* du Secret : `kubernetes/postgresql/keycloak-external-secret.yaml:31`
   (clé `clientSecretNexusSaml` → Vault `oidc/nexus`, :82-85). Le retirer **modifie l'objet Secret `keycloak-secrets`** :
   vérifier d'abord si un env Keycloak live y souscrit — un consumer lu au boot = rollout Keycloak = SSO plateforme entière.
   Si oui : coordonner le retrait au rollout ; sinon geste anodin au §3.4.
   **RÉSOLU 2026-12-04** : inertie prouvée (audit git 4 hits + sonde live 0 consommateur), clé retirée par le commit
   parent (template+data ensemble) ; résidu hors-git nommé : la feuille Vault `secret/data/oidc/nexus` n'a plus AUCUN
   consommateur dans le repo → purge à joindre à la liste §4 (comme les feuilles matrix du runbook jumeau).
2. **`persistence.retainDeleted: true`** (`helm/releases/nexus/values.yaml:67`) — les PV de blobs **survivent** à la
   suppression de l'App : le nettoyage est un acte d'hôte (chemins local-path), hors ArgoCD, à planifier exprès.
3. **`kubernetes/docker-hub/nexus/`** — n'est dans aucun chemin ArgoCD : orphelin hors-gitops, à purger avec le reste.
4. **Purge DNS `nexus.ebruno.fr` / `nexus-api.ebruno.fr`** — geste de registre (OVH), hors git. La faire en bout de chaîne :
   un DNS orphelin sans route est un fantôme (cf. `harbor-api.ebruno.fr`, AGENTS.md).
5. **orphelinat post-prune (étape 7.5)** : `kubernetes/observability/instrumentation-nexus.yaml` +
   `nexus-metrics-username-secret.yaml` maintiendront le ns `nexus` VIDE en vie (`CreateNamespace=true` non supprimé
   par ArgoCD) — à retirer dans la foulée du push, pas avant.

## 5. Addendum GitHub — PRÉALABLE RATÉ : le push est passé avant (2026-12-03, acb05e7..91307c4) — les 4 maillons sont désormais du dépannage

**Statut : Nexus pruné, mirror mort. Symptôme attendu : builds Maven GitHub en échec (mirror `nexus-proxy` injoignable). Les READS du cache qui faisaient croire le miroir vivant étaient le faux-test documenté ci-dessous.**

**Chaîne mesurée (corrigée 2026-12-04, audit HTTPS)** : le workflow partagé `ebpro/gh-actions-shared-java` n'a AUCUN sous-module (racine = `.github` + `.gitignore`, mesuré) — `--settings ci-utils-java/ci-settings.xml` n'est que le DÉFAUT de l'input `maven-args` (surchargeable par consommateur) et c'est CHAQUE repo consommateur qui matérise le sous-module par `actions/checkout@v7 submodules: recursive` → **le pin vit repo par repo** ;
mirror `nexus-proxy → ${env.MAVEN_PROXY_URL}` ; secrets `NEXUS_*`. La valeur nexus de `MAVEN_PROXY_URL` est une
**inférence forte, pas mesurée**. Les 5 env du workflow sont toutes `secrets.*` (MAVEN_PROXY_URL/USERNAME/TOKEN + NEXUS_USERNAME/PASSWORD, mesuré) → le repoint du miroir reste UN geste de secret.

**Les 4 maillons de rebase** — aucun ne peut rester côté Nexus au moment du push qui prune :

1. `ci-settings.xml` : mirror + server → `https://repo-api.ebruno.fr` (voie machine Reposilite, lecture maven anonyme prouvée) ;
2. `shared-workflow` : env `NEXUS_*` retirés/renomés vers les `MAVEN_PROXY_*` déjà là et inutilisés ;
3. secrets GitHub : valeur(s) à rebaser ;
4. re-pins du sous-module par repo consommateur — **CLOSE 2026-12-05 (session gh authentifiée + sondes HTTPS)** : N = 4, tous dans l'org ebpro, 0 côté compte personnel : `maven-parentpom`, `maven-archetypes`, `sample-jakarta-rest-full`, `courseware` (privé — lu 2026-12-05 par la session humaine). 4/4 mesurés. Convention mesurée : `branch = develop` présent sur 2/4 (`maven-parentpom`, `courseware`), absent sur 2/4 (`maven-archetypes`, `sample-jakarta-rest-full`) → pour ces deux derniers le re-pin est UN COMMIT par repo, pas une commande centralisée. Gitlinks vs tête `develop` `617d2554` (2026-10-03) : AUCUN atteint. `maven-parentpom`=`5fedf0cc` (2026-09-28) ; `maven-archetypes`=`576a8ecb` (parent direct de la tête) ; `sample-jakarta-rest-full`=`b3cbc6d7` (**2024-08-16**) ; `courseware`=`b3cbc6d7` AUSSI, au path `cicd/ci-utils-java` (non-racine !) — même commit de 2024 : la clause `branch=develop` ne vaut que pour `--remote`, le gitlink ne bouge jamais tout seul. Portée honnête : search/code n'indexe que les branches par défaut → N=4 complet sur les troncs, pas sur l'arbre entier. Prescription (repos consommateurs, pas celui-ci) : ajouter `branch = develop` partout où absent, puis bump explicite du gitlink vers la tête voulue ; urls en SSH (`git@github.com:`) — observation, le mécanisme de checkout actuel fonctionne, ne pas y toucher sans preuve du contraire.

**Règle découverte** : un miroir dont les READS anonymes répondent et dont les PUSHES font 401 depuis des mois passe
pour vivant — « le chemin de lecture répond » est un faux test de vie.

## 6. Post-push J+0 — mesuré 2026-12-03 (sweep de la vague acb05e7..91307c4)

**Descendu propre (6/7)** : registre 60 apps, App nexus NotFound, gitops-platform Synced sur 91307c4 ; sondes 35 (24 sso-canary + 11 edge), séries nexus disparues de Prometheus au scrape suivant (36→35) ; oauth2-proxy pod neuf 17:10:06Z avec whitelist 4 hosts ; ingress/middleware nexus absents ; jobs one-shot ns vault propres (seed seul, les 2 retirés partis).

**Anomalie unique — le prune n'a pas pruné** : sans `resources-finalizer.argocd.argoproj.io`, le retrait de l'App a ORPHELINÉ le release : STS/pod 4/4/services vivants, `deletionTimestamp=None` à 43 min post-push, observedGeneration figé depuis 2026-08-17, et le CronJob `nexus-nexus3-sso-sync` échoue toutes les 15 min (`CreateContainerConfigError: secret "keycloak-admin-creds" not found`, coupé par 97997e0). Rien dans le git de l'époque ne pouvait nettoyer ça. Leçon systémique → loi dans AGENTS.md (Troubleshooting) + finalizers posés par 5b302af (plane/vault/templates AppSets).

**Remédiation en 2 vagues locales** : A = `d619dcc` (App ré-introduite AVEC finalizer → ArgoCD RÉ-ADOPTE les orphelins via leurs tracking-id intacts) ; B = `171fcaf` (suppression → cascade réelle, PVC `data-nexus-nexus3-0` inclus — hosted=0 prouvé admin-level e5a585c) + `5b302af`/`724557d`/`6e61efa`. GARDE : pousser B sans avoir PRUVÉ l'adoption de A re-orphanne (l'atomicité ici est l'ennemie) : `git push origin d619dcc:main` → vérif App Synced/objets repris → `git push origin main`.

**Checklist chiffrée** : étapes 1-4 POUSSÉES (fichiers retirés du git) — la cascade des ressources du release est en attente des vagues A/B ; étape 5 (chaîne DB `nexus-db*`) intacte par design, après soak Barman 14j ; étape 6 velero **CLOS-PAR-DÉSARMEMENT 2026-12-07** (velero jamais installé, artefacts retirés du git) ; étape 7 (DNS `nexus.ebruno.fr`) = geste hors-git ; étape 7.5 orphelinat observability (`instrumentation-nexus.yaml` + `nexus-metrics-username-secret.yaml` = les 2 objets qui maintiennent le ns `nexus` VIDE vivant) — à retirer APRÈS la cascade, pas avant.
- **2026-12-04 (vague B poussée, cascade PRUVÉE)** : release nexus supprimé par ArgoCD (STS `No resources found`), `nexus-db` intact (étape 5 à venir), ns maintenu par l'orphelinat 7.5 (à retirer après la vague B — C'EST FAIT : il survit volontairement). Restent ouverts : étape 5 (DB post-soak Barman 14 j), 7 (DNS `nexus.ebruno.fr`), et le dépannage §5/§6 côté GitHub (`MAVEN_PROXY_URL`). — Étape 6 : **CLOS-PAR-DÉSARMEMENT 2026-12-07** (velero jamais installé, artefacts retirés du git).
- **2026-12-09 (étape 5 EXÉCUTÉE — soak Barman ACQUIITTÉ)** : gate mesuré AVANT push = 15 backups `completed` consécutifs du 2026-11-25 au 2026-12-09 (≥ 14 j depuis le PREMIER backup, dernier 02:30Z completed). Retrait git de la chaîne DB : `nexus-db.yaml` (Cluster) + `nexus-db-services.yaml` (Service) + `nexus-postgresql-external-secret.yaml` (ESO `nexus-postgresql` → Secret `nexus-postgresql-auth`) + bloc `nexus-db-backup` de `scheduled-backups.yaml` + bloc `nexus-db-nexus` de `database-roles.yaml`. Validation humaine explicite (« ok pour l'étape 5 de nexus », 2026-12-09). Reste live après prune : PVC orphelin `data-nexus-nexus3-0` (50Gi, hosted=0 prouvé e5a585c → cache proxy jetable, suppression data-level sanctionnée) + secrets legacy du ns (étape 7.5 / delete ns = geste suivant). Vault `secret/data/postgresql/nexus` à purger après prune (hors-git).
- **2026-12-09 (étape 5 SUITE + 7.5 + ns : DÉCOMMISSIONNEMENT TERMINÉ)** : PVC orphelins supprimés data-level (`data-nexus-nexus3-0` + `nexus-db-1` avec le Cluster pruné — 0 PV nexus/Released restant, les 2 reclaimés par local-path, `/mnt/hdd` 39 %) ; Vault `secret/data/postgresql/nexus` PURGÉ (read-back : `No value found`). Côte git de l'étape 7.5 déjà soldée par `30aa418` (2026-12-04, cascade prouvée) — l'état live mesuré avant suppression ne contenait plus les 2 objets 7.5, que 5 secrets legacy (`nexus-tls`, `nexus-root-password`, `docker-hub-registry`, `garage-backup-creds`, `nexus-backup-s3`) + 1 Service orphelin (`nexus-postgresql`, sans ownerRef ni tracking-id). Pré-check : app `postgresql-manifests` = 0 resource dans le ns nexus. **Suppression du ns `nexus`** (data-level, validation humaine « 1. ok » 2026-12-09) → ns `NotFound`, orphelins emportés. Purge additionnelle : `helm/releases/nexus/` (chart vendoré complet — Chart.yaml/templates/scripts — ZÉRO référence dans `bootstrap/` ni `gen-helm-apps-full.sh`, mesuré ; il restait au périmètre du helm-lint CI, désormais exclu). Restent ouverts : étape 7 (DNS `nexus.ebruno.fr` = geste humain hors-git) + §5/§6 GitHub (`MAVEN_PROXY_URL`). Note hors périmètre : `kubernetes/docker-hub*/` est mort dans le git (aucun App ne le syncce) — dont `docker-hub/nexus/patch-service-account.yaml` qui cite le ns supprimé.

**CI GitHub — statut réel** : la poussée a devancé le rebase §5 ; le dépannage tient dans UN secret : `MAVEN_PROXY_URL` → `https://repo-api.ebruno.fr/maven-central` (le settings consomme l'ENV, pas l'URL littérale → les maillons 1/2/4 deviennent du rangement, pas l'urgence). Trap : si un build fait 401 après le repoint, vider les secrets `NEXUS_USERNAME`/`NEXUS_PASSWORD` — la lecture Reposilite est anonyme, le Basic mort ferait fuir un 401.

**Statut 2026-12-04 soir** : maillon miroir = repoint `MAVEN_PROXY_URL` (1 secret, otage du plan Free→Pro déclaré) ; maillons 2/3 = rangement (env secrets déjà là) ; maillon 4 = N à chiffrer par le `gh api search/code` humain AVANT toute campagne de re-pin.

**Statut 2026-12-05 matin** : maillon 4 clos par session gh authentifiée : N=4 nommés et 4/4 lus : 2/4 avec `branch=develop`, 2/4 sans ; gitlinks tous en retard sur `617d2554` (dont `courseware` privé : `b3cbc6d7` de 2024, au path `cicd/`) ; le miroir (maillon miroir) reste otage du Free→Pro + MAVEN_PROXY_URL.

**FAIT DÉCLARÉ par l'humain (2026-12-03, non mesuré par les agents)** : l'org GitHub `ebpro` est en plan Free au lieu de Pro ; résolution en cours. IMPACT SUPPOSÉ (étiqueté comme supposition, à confirmer) : les secrets GitHub Actions au niveau ORG (classe de `MAVEN_PROXY_URL` si elle y vit) peuvent être gated par le plan — repli documenté : définir le secret par repo consommateur.
