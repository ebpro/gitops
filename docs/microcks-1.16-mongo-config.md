# Microcks 1.16.0 — URI MongoDB ignorée : rapport scout (OPS-35)

> Périmètre : **investigation en lecture seule**. Aucun rollback, aucune mutation cluster, aucune mutation
> chart/values dans le repo — le fix ci-dessous est un **brouillon vérifié au render dans `/tmp`**, pas un état appliqué.
> Référence tip : `ec735dc` (branche `agent/OPS-35`). Les refs `fichier:ligne` ont été re-vérifiées au grep sur ce tip.
> Règle maison respectée : zéro commande live mutatrice ; le live n'a servi qu'à la **preuve** (logs pod, blob registre),
> jamais à l'écriture. Secretes référencés par chemin uniquement (Vault `microcks`), jamais inline.

## 0. Verdict (résumé)

**Cause racine : Microcks 1.16.0 embarque Spring Boot 4.1.1, qui a déplacé les propriétés de connexion MongoDB
de l'espace de noms `spring.data.mongodb.*` vers `spring.mongodb.*`.** Le chart vendorisé 1.14.0 définit toujours
la variable d'environnement `SPRING_DATA_MONGODB_URI` (→ `spring.data.mongodb.uri`, via relaxed binding Spring).
Spring Boot 4.1.1 ne lie plus ce nom : la valeur est **silencieusement ignorée** ; l'autoconfiguration Spring Boot
retombe alors sur son défaut documenté `spring.mongodb.uri = mongodb://localhost/test` → `MongoTimeoutException …
address=localhost:27017 … Connection refused`.

L'hypothèse « AOT / DHI native-image » du ticket est un **contexte réel mais réfutée comme mécanisme** : le tag
`1.16.0` déployé est une **image JVM** (`java -cp … MicrocksApplication`, JRE 25, cache AOT présent), et le binding
env→propriété a lieu au runtime indépendamment du cache AOT.

**Fix minimal (brouillon, vérifié au render)** : renommer 4 vars d'env + les 3 placeholders `${…}` dans la valeur URI
par défaut de `helm/vendor/microcks/templates/deployment.yaml` (L51–53, L63, L73) + le commentaire obsolète
`values.yaml:212`. **Aucun changement de values** : le secret ESO `microcks-mongodb-connection` (clés `username`/`password`)
correspond déjà au `secretRef` par défaut du chart officiel 1.16.

Confiance : **élevée** — cause racine triple-corroborée (runtime + docs Spring Boot 4 + chart officiel 1.16), fix validé
par render avant/après, complétude prouvée au grep repo-wide, vecteur « config interne à l'image » clos par grep du
tarball source 1.16.0. Verdict de stress-test final : **SHIP-WITH-EDITS (confiance 85)** — les 7 edits demandés sont
appliqués dans ce document.

## 1. Question posée (DoD OPS-35)

1. **Q1** — Mécanisme de config Mongo de 1.16.0 (image native ou non, noms de propriétés attendus).
2. **Q2** — Localisation + forme du chart officiel 1.16.
3. **Q3** — Idiom de config recommandé.
4. **Q4** — Proposition de fix git-side minimal (brouillon de diff values/template) avec preuves.
Contrainte : **aucun rollback** dans le périmètre de ce ticket.

## 2. Cause racine — preuve

### 2.1 Le runtime montre un fallback localhost malgré une URI correctement construite

Pod neuf `microcks-77f44c7ddb-v5wd4` (image `quay.io/microcks/microcks:1.16.0`), en lecture seule :

- `Spring Boot (v4.1.1)` ;
- `Picked up JDK_JAVA_OPTIONS: -XX:AOTCache=/deployments/app.aot …` puis des lignes `[error][aot]` ;
- `com.mongodb.MongoTimeoutException: Timed out … servers=[{address=localhost:27017, … Connection refused}]`.

L'env du pod **contient bien** `SPRING_DATA_MONGODB_URI` (octet-pour-octet identique au vieux pod 1.14.0,
sha12 `5c488c486477`, **len 124**, hôte `microcks-mongodb`). La longueur 124 est re-dérivée par l'arithmétique du
template : `mongodb://`(10) + `${SPRING_DATA_MONGODB_USER}`(27) + `:`(1) + `${SPRING_DATA_MONGODB_PASSWORD}`(31) +
`@microcks-mongodb:27017/`(24) + `${SPRING_DATA_MONGODB_DATABASE}`(31) = **124** — ce qui prouve que la valeur était la
chaîne littérale à placeholders, **correctement construite**. Donc ce n'est pas la valeur, c'est le **nom de la
propriété qui n'est jamais lu**. C'est la preuve décisive : un échec de placeholder ferait planter au démarrage
(`IllegalArgumentException`), pas se connecter à localhost.

### 2.2 Spring Boot 4 a renommé l'espace de noms

Docs Spring Boot 4.0 (Context7, référence + annexe propriétés) : les propriétés de connexion sont sous
`spring.mongodb.*` (`spring.mongodb.uri`, host/port/additional-hosts/database/username/password) ; `MongoProperties`
déplacé vers `org.springframework.boot.mongodb.autoconfigure`. L'annexe documente le défaut de `spring.mongodb.uri` =
**`mongodb://localhost/test`** — exactement le fallback `localhost:27017` observé au runtime. Le renommage est un
événement **4.0** ; l'ancien nom `spring.data.mongodb.uri` n'est plus lié en 4.x.

### 2.3 Le chart officiel 1.16 confirme indépendamment

Le `templates/deployment.yaml` du chart officiel 1.16.0 émet déjà le **nouvel** espace
`SPRING_MONGODB_{URI,USER,PASSWORD,DATABASE}` (§4). Indépendance de la source = corroboration forte.

### 2.4 Le render prouve la mécanique des placeholders

`helm template` (copie `/tmp`, repo intact) :

- **AVANT** : `SPRING_DATA_MONGODB_URI = mongodb://${SPRING_DATA_MONGODB_USER}:…@microcks-mongodb:27017/${SPRING_DATA_MONGODB_DATABASE}` ;
- **APRÈS** (sed `SPRING_DATA_MONGODB`→`SPRING_MONGODB`) : `SPRING_MONGODB_URI = mongodb://${SPRING_MONGODB_USER}:…@microcks-mongodb:27017/${SPRING_MONGODB_DATABASE}`,
  `secretRef` intact, `DATABASE=microcks`, **zéro résidu** `SPRING_DATA_MONGODB`.

Kubernetes ne développe que `$(VAR)` dans les valeurs env, **jamais** `${VAR}` — donc les `${…}` sont résolus par Spring
au binding, sur l'env brut. Il faut renommer **les deux côtés** (nom d'env + placeholder) ensemble : renommer un seul côté
ferait un échec rapide, pas un fallback silencieux.

## 3. Q1 — Mécanisme de config Mongo de 1.16.0

### 3.1 L'image est JVM, pas native/DHI

Blob registre `quay.io/microcks/microcks:1.16.0` (linux/amd64, API v2) :
`Entrypoint: ["java","-cp","/deployments/application/app.jar:/deployments/lib/*","io.github.microcks.MicrocksApplication"]`,
`JAVA_HOME=/opt/java/openjdk/25-jre`, `JDK_JAVA_OPTIONS=-XX:AOTCache=/deployments/app.aot …`, `User: 65532`.
=> lanceur JVM (`java -cp` nu), **pas** un binaire native/DHI. `run-java.sh` a disparu : les vars `JAVA_OPTIONS` /
`JAVA_MAJOR_VERSION` du chart (L45–48) sont **inertes** — et ne sont pas la cause Mongo.

### 3.2 Noms de propriétés attendus

Le consumer est l'**autoconfiguration Spring Data** (cohérent avec le `MongoTimeoutException` du log), qui lie
`spring.mongodb.*` en 4.x. Les tests Microcks 1.16.0 eux-mêmes définissent `spring.mongodb.uri`
(`MicrocksApplicationFuzz.java:84`, `AbstractBaseIT.java:79` via `DynamicPropertyRegistry`) — preuve que l'app lie le
**nouvel** espace.

### 3.3 La config embarquée dans l'image ne contient aucune clé de connexion

Tarball source `1.16.0` (déballé + grep local) :

- `grep spring.data.mongodb` sur **tout** le source = **zéro occurrence** ;
- `grep SPRING_DATA_MONGODB` = uniquement `install/docker-compose/async-addon.yml` + `install/podman-compose/async-addon.yml`
  (addon async-minion, **désactivé** dans notre release via `features.async.enabled: false`) + le commentaire du chart ;
  **aucun code Java, aucun `@Value`** ;
- config embarquée `distro/uber/src/main/resources/config/application.properties` : seule clé mongo =
  `mongodb.storage.file=${MONGODB_STORAGE_PATH:#{null}}` (un **chemin de fichier**, pas une URI de connexion) ;
- `webapp/.../config/application.properties` : aucune clé de connexion mongo ;
- seul `@Value` mongo du code main = `distro/uber/.../EmbeddedMongoConfiguration.java:45` `@Value("${mongodb.storage.file:#{null}}")`
  (`@Profile("uber")`) — chemin fichier, pas connexion.

=> la connexion est liée **uniquement** par relaxed-binding de l'env + autoconfig. Renommer les 4 vars d'env en
`SPRING_MONGODB_*` sera pris en compte, **sans dépendance cachée aux anciens noms**.

**Suffisance du fix — formulation exacte** : le renommage est **nécessaire et validé par l'amont** (le chart officiel 1.16
émet exactement ces noms — E5), et la complétude côté repo est prouvée au grep repo-wide (§6.2 : exactement 6 occurrences,
toutes dans les 2 fichiers édités). La **confirmation runtime définitive** (que Spring Boot 4.1.1 lie bien
`SPRING_MONGODB_URI`) n'est possible qu'**après application du fix** — hors périmètre de ce ticket scout ; c'est le
critère d'acceptation du §9.

### 3.4 L'hypothèse AOT est réfutée comme mécanisme

Le lanceur est JVM avec un cache AOT au niveau JDK ; le processing AOT Spring au build-time ne peut pas « cuire » les noms
de propriétés. Et la panne de binding est **indépendamment suffisante** pour expliquer la séquence du log. Réserve honnête :
les lignes `[error][aot]` elles-mêmes **n'ont pas été diagnostiquées** (plausiblement du bruit de cache obsolète ; l'app a
démontrablement poursuivi jusqu'à la connexion Mongo). Formulation correcte : « **non causal, mécanisme indépendamment
suffisant** » — surtout pas « inoffensif/diagnostiqué ».

## 4. Q2 — Chart officiel 1.16 : localisation + forme

- **Dépôt source** : `microcks/microcks`, tag **`1.16.0`** (pas de préfixe `v`), chemin **`install/kubernetes/microcks/`** ;
  `Chart.yaml` : `version: 1.16.0`, `appVersion: 1.16.0`.
- **Packages publiés** (vérifié via `gh api repos/microcks/microcks.github.io/contents/helm`, branche `master`) :
  dép `microcks/microcks.github.io`, répertoire `helm/`. **Dernière stable publiée = `microcks-1.15.0.tgz`** ; pour 1.16
  il n'existe que **`microcks-1.16.0-rc1.tgz`**, **pas** de `microcks-1.16.0.tgz` stable encore.
- **Notre chart est vendorisé** (1.14.0, `helm/vendor/microcks/`) : on ne dépend donc **pas** du dépôt publié ; la synchro
  depuis l'amont serait un geste séparé.
- **Forme** : son `templates/deployment.yaml` émet `SPRING_MONGODB_URI/USER/PASSWORD/DATABASE` (nouvel espace) et a
  **supprimé** `JAVA_OPTIONS` + `JAVA_MAJOR_VERSION` (inertes sur `java -cp` nu) — confirmation indépendante de la cause
  racine + idiom cible.

## 5. Q3 — Idiom de config recommandé

Espace de noms Spring Boot 4.x : `SPRING_MONGODB_URI` / `SPRING_MONGODB_USER` / `SPRING_MONGODB_PASSWORD` /
`SPRING_MONGODB_DATABASE` (relaxed binding vers `spring.mongodb.*`). Le `secretRef` (clés `username`/`password`) du chart
officiel 1.16 correspond à notre secret ESO `microcks-mongodb-connection` (Vault `microcks`) — donc le branchement secret
est déjà conforme, seul le **nom** des vars change.

## 6. Q4 — Proposition de fix git-side minimal (brouillon, NON appliqué)

Surface = **5 lignes** dans `helm/vendor/microcks/templates/deployment.yaml` + **1 commentaire** dans `values.yaml`.
**Aucun changement de values** (le secret ESO + le `secretRef` sont déjà conformes ; `helm/releases/microcks/values.yaml`
ne surcharge pas `mongodb.uri`, donc le chemin par défaut à placeholders est le chemin vivant).

### 6.1 Diff brouillon (vérifié au render, `/tmp` uniquement — repo intact)

```diff
--- a/helm/vendor/microcks/templates/deployment.yaml
+++ b/helm/vendor/microcks/templates/deployment.yaml
@@
-          - name: SPRING_DATA_MONGODB_URI
-            value: {{ .Values.mongodb.uri | default (print "mongodb://${SPRING_DATA_MONGODB_USER}:${SPRING_DATA_MONGODB_PASSWORD}@" .Values.appName "-mongodb:27017") }}/${SPRING_DATA_MONGODB_DATABASE}{{ .Values.mongodb.uriParameters }}
-          - name: SPRING_DATA_MONGODB_USER
+          - name: SPRING_MONGODB_URI
+            value: {{ .Values.mongodb.uri | default (print "mongodb://${SPRING_MONGODB_USER}:${SPRING_MONGODB_PASSWORD}@" .Values.appName "-mongodb:27017") }}/${SPRING_MONGODB_DATABASE}{{ .Values.mongodb.uriParameters }}
+          - name: SPRING_MONGODB_USER
@@
-          - name: SPRING_DATA_MONGODB_PASSWORD
+          - name: SPRING_MONGODB_PASSWORD
@@
-          - name: SPRING_DATA_MONGODB_DATABASE
+          - name: SPRING_MONGODB_DATABASE
--- a/helm/vendor/microcks/values.yaml
+++ b/helm/vendor/microcks/values.yaml
@@
-  #uri: mongodb+srv://${SPRING_DATA_MONGODB_USER}:${SPRING_DATA_MONGODB_PASSWORD}@cluster0.myalias.mongodb.net
+  #uri: mongodb+srv://${SPRING_MONGODB_USER}:${SPRING_MONGODB_PASSWORD}@cluster0.myalias.mongodb.net
```

### 6.2 Complétude prouvée au grep repo-wide

`grep -rn 'SPRING_DATA_MONGODB|spring.data.mongodb|SPRING_MONGODB|spring.mongodb' helm/ kubernetes/ bootstrap/` sur le tip
= **exactement 6 occurrences, toutes dans les 2 fichiers édités** (5 dans `deployment.yaml` L51/52/53/63/73, 1 commentaire
dans `values.yaml` L212). Aucun autre template (configmap, secret, claim, service, `_helpers`) n'émet ni ne consomme les
anciens noms → **aucun site de renommage manqué**.

### 6.3 Ce qui NE doit PAS être renommé (prévention de sur-correction)

- `deployment.yaml` L45–48 : `JAVA_OPTIONS` + `JAVA_MAJOR_VERSION: 11` — **inertes** sur l'image JVM 1.16.0 (E3 : plus de
  `run-java.sh`). Le chart officiel 1.16 les a supprimés ; les retirer serait de l'hygiène cosmetic alignée sur l'amont,
  **mais ce n'est pas nécessaire au fix Mongo** → laissés tels quels par le fix minimal (changement séparé éventuel).
- `configmap.yaml:185` : `<logger name="org.springframework.data.mongodb" level="INFO"/>` — un **logger logback**
  (niveau de log), **pas** une propriété de connexion Spring Boot. À ne pas renommer.
- Conteneur **mongo-server** (le MongoDB embarqué, pas l'app microcks) : `MONGODB_USER` / `MONGODB_PASSWORD` /
  `MONGO_INITDB_ROOT_USERNAME` / `MONGO_INITDB_ROOT_PASSWORD` / `MONGO_INITDB_DATABASE` (~L355–376) — variables de
  **l'image MongoDB officielle**, espace de noms distinct, jamais matchées par le grep `SPRING_DATA_MONGODB`. À ne pas renommer.
- Déploiement **async-minion** (~L700–774) : base Quarkus (`QUARKUS_PROFILE`, `KAFKA_*`, `AWS_*`), ne définit **aucune**
  var `SPRING_*` mongo. Désactivé dans notre release ; voir §7.

### 6.4 Pourquoi le commentaire `values.yaml:212` est dans le fix

Sans la mise à jour, un opérateur qui suit la doc du chart pour un Mongo externe embarquerait `${SPRING_DATA_MONGODB_USER}`
dans `mongodb.uri` ; comme `.Values.mongodb.uri` court-circuite le défaut du template, Spring ne resolverait plus le
placeholder au démarrage (échec rapide) — exactement la classe de confusion que OPS-35 élimine, ré-manufacturée par une doc
obsolète. C'est de la documentation du contrat renommé, pas du hors-scope.

## 7. Risques & résidus à signaler

- **Addon async-minion** : les `install/*/async-addon.yml` amont utilisent encore `SPRING_DATA_MONGODB_URI`, mais le
  déploiement async-minion **du chart** (~L700–774) est Quarkus et ne pose aucune var `SPRING_*` mongo. Désactivé dans
  notre release (`features.async.enabled: false`) → hors périmètre. Si l'async était un jour activé, il faudrait vérifier
  séparément comment le minion Quarkus reçoit sa config Mongo.
- **Lignes `[error][aot]` non diagnostiquées** — voir §3.4 : non causales, mécanisme indépendamment suffisant.
- **Pas de chart 1.16.0 stable publié** encore (seulement `1.16.0-rc1`, §4) — notre chart est **vendorisé**, donc on n'en
  dépend pas ; à noter pour toute future synchro depuis l'amont.
- **Le fix est un brouillon** : non appliqué au repo, non poussé, aucun effet cluster. La validation finale définitive est
  le runtime après application (§9), hors périmètre de ce ticket.

## 8. Ce qui n'a PAS été fait (contrainte DoD)

Aucun rollback. Aucune mutation cluster. Aucune mutation chart/values dans le repo (le diff §6 est un brouillon vérifié en
`/tmp`). Aucun commit sur une autre branche que `agent/OPS-35`. Aucun secret créé/affiché (références par chemin seulement).

## 9. Prochaines étapes (HITL)

1. [ ] Appliquer le diff §6 sur `agent/OPS-35` (lead, avec accord humain) **et/ou** committer ce doc
       `docs/microcks-1.16-mongo-config.md` — décision humaine (see §9-bis).
2. [ ] **Humain** pousse la branche + ouvre/merge la PR (merge toujours HITL).
3. [ ] Après merge : ArgoCD resynchronise l'App microcks → **critère d'acceptation** : le log du pod 1.16.0 montre un
       dial vers `microcks-mongodb:27017` (plus de `localhost:27017`). C'est la confirmation runtime définitive de la
       suffisance du fix — geste cluster, hors de ce ticket scout.
4. [ ] Mirror board OPS-35 (lead peut passer In Review avec preuve ; Done/merge reste humain).

### 9-bis. Décision humaine requise avant tout commit

Le DoD demande une **proposition** (brouillon de diff) avec preuves — donc le livrable est **ce rapport**. Deux options :
- **A (recommandée)** : committer uniquement le doc `docs/microcks-1.16-mongo-config.md` (diff §6 embarqué), chart laissé
  intact ; l'application du fix se fera dans un geste séparé après revue humaine. Conforme au périmètre « scout ».
- **B** : committer le doc **et** appliquer le diff §6 au chart sur la même branche.
Aucune de ces options n'est exécutée sans accord explicite.
