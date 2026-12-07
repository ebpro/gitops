# Flip basicAuth pact-broker — runbook (design prouvé 2026-12-03)

> Objectif : fermer l'**écriture anonyme** du broker sans rien casser en lecture, ni côté `for-verification`, ni côté UI
> publique (fwd-auth). Tout a été **mesuré le 2026-12-03** : oracle = tgz du chart 6.1.0 (sha256 vérifié), rendu live,
> audit Gitea des consommateurs, psql de `pact_broker`. Les `fichier:ligne` se re-calculent au grep avant chaque geste.
> Règle maison : tout par git, **zéro commande live**. Le flip est un geste humain conditionné par §1 ; **ce commit ne touche aucune value**.

> **Statut 2026-12-03 (mesuré)** : items de précondition 1, 2 et 4 — CLOS. Le 4 est clos par le job one-shot `kubernetes/keycloak-realm/pact-credentials-to-woodpecker-job.yaml` (Complete, startTime 2026-12-03T17:07:21Z, log `created PACT_BROKER_USERNAME` + `created PACT_BROKER_PASSWORD`, relançable idempotent). **Décision lead ratifiée** : les secrets sont des **GLOBAUX org 0** (le mot « repo-secrets » de l'item 4 est historiquement daté — `from_secret` résout le global, évite le multi-branches). RESTE : le patch link-shortener (§2, humain, éditeur Gitea) + UN run vert → alors seulement le commit C (bloc basicAuth dans `helm/releases/pact-broker/values.yaml` + bump `?v=5→6` dans `bootstrap/appset-helm.yaml`) et les 6 preuves §4. Fenêtre : éviter 05:1x–05:5x UTC.

> **Statut 2026-12-06 : RÉSOLU — FLIP EXÉCUTÉ ET PROUVÉ (9/9 preuves §4).** commit c8490a9 poussé ~08:55Z ; App Synced/Healthy (chart 6.1.0, valueURL live à ?v=6, reconciledAt 18:27:35Z) ; pod rolluté (~15:30Z). Les preuves, toutes mesurées : GET anonyme 200 et POST for-verification anonyme 200 sur la PAIRE RÉELLE (link-shortener / link-shortener-ci — les 404 de la première sonde venaient d'une paire inventée) ; PUT anonyme 401 (18:29Z, objectif atteint) ; PUT/POST authentifié 2xx prouvé par CONSÉQUENCE EN BASE (verifications count 44, max 2026-12-06T18:35:06Z = fenêtre du run #123 post-flip — car un step pact-jvm vert ne prouve pas l'écriture : il peut skiper silencieusement) ; env runtime PACT_BROKER_BASIC_AUTH_ENABLED=true, BASIC_AUTH_USERNAME/PASSWORD présents (secretKeyRef résolu = pod Running) ; booléens ALLOW_PUBLIC_READ=true, PUBLIC_HEARTBEAT=true, ENABLE_PUBLIC_BADGE_ACCESS=false lus au runtime ; heartbeat public 200 ; run link-shortener main post-flip complet VERT 8/8 (#123, 18:28→18:36Z) ; canaris SSO+edge 34/34 à 1. Quatre lois scellées au passage : (1) le chart rend broker.config en env PRÉFIXÉES PACT_BROKER_* (le §2 pré-flip notait les noms sans préfixe — source des faux négatifs de sondes) ; (2) le schéma DB du broker loge les noms de participants dans la table pacticipants (pas de tables consumers/providers au sommet) ; (3) juge de paix d'une écriture pact = SELECT count(*), max(created_at) FROM verifications, jamais le seul exit-code CI ; (4) la route logs de l'API Woodpecker exige le NOM COMPLET du repo (repoId numérique → 404 sur logs, mais accepté sur pipelines).

> **Statut 2026-12-07 : DOSSIER 100 % CLOS — précondition 3 (merges de branches) tenue.** Les 4 branches de `bruno/link-shortener` sont alignées sur `main` (donc portent le patch `.woodpecker.yaml` du flip) : `fix/drift-gate-management-port-9000` (ff `c2666be→463ee62`), `fix/renovate-ci-config-file` (ff `219f212→463ee62`), `fix/sonar-new-violations-fb1352` (ff `2ca5137→463ee62`) et `docs/sota-2026-handoff` (`behind=5 ahead=4` → merge commit ort `3c9653e→3c773c4`, **0 conflit**, 2 fichiers propagés). Poussées via le canal SSH Gitea NodePort 30022 ouvert le matin même.

> **Loi du hook commit-msg (mesurée 2026-12-07)** : `link-shortener` rejette tout message non-Conventional-Commits ; `git merge --no-edit` nu échoue donc APRÈS un staging complet — faux « conflit » sans aucun fichier en `U`, log = « Not committing merge; use 'git commit' ». Les fast-forwards ne sont pas concernés (pas de commit). Pour merger `main` dans une branche en avance : `git merge --no-edit origin/main -m "chore(merge): …"`.

## 0. État acquis (fait — ne pas refaire)

- [x] **Oracle tgz chart 6.1.0** — digest `deaa2451…`, sha256 vérifié sur le paquet. `writeUser` = auth **en mémoire**,
      portée par l'env du Deployment : AUCUN user dans la base `pact_broker`, AUCUN Job côté chart, et le chart ne crée
      **aucun** Secret — d'où le Job d'amorçage + l'ExternalSecret posés en amont (dernier point de ce §).
- [x] **`allowPublicRead` couvre tout GET *et* la route d'écriture sémantiquement-litre** : le gem pose
      `rules.unshift([PUBLIC, [POST], PACTS_FOR_VERIFICATION_PATH])` — le `POST /pacts/provider/*/for-verification`
      **reste anonyme après le flip**. C'est ce qui garde le provider-verification pact-jvm vert sans credential.
- [x] **`enabled: true` + creds vides = rendu INVALIDE** (rejet bruyant au template, jamais un off silencieux) ; mais
      **`enabled: false` = TOUT OUVERT** — c'est l'état actuel du cluster (mesuré au point suivant).
- [x] **Rendu live mesuré** : env du pod = `ALLOW_PUBLIC_READ=True`, `PUBLIC_HEARTBEAT=True`, `BASIC_AUTH_*=False` —
      le motif attendu du tgz. Le pod-template porte `reloader.stakater.com/auto` : **vrai au rendu**, pas seulement aux values (`values.yaml:22-24`).
- [x] **Audit consommateurs : un seul acteur**, `bruno/link-shortener`, 3 gestes vers le broker — curl publish
      (`.woodpecker.yaml:335`), `mvn verify` provider-vs-broker (`:349-354`), `can-i-deploy` du gate (`:368`) ;
      **0 plomberie d'auth existante** (`from_secret` mesuré sur le step : NONE). **5 branches** portent le step anonyme.
- [x] **Webhooks broker = 0** (psql mesuré) — aucun acteur caché à re-créancencer après le flip.
- [x] **Inertes en place** (en git, non consommés) : Job du dict Vault `d643ba3`
      (`kubernetes/keycloak-realm/pact-write-user-setup-job.yaml` — username `ci-pact-writer`, password 58 chars généré
      **in-cluster**, re-run = no-op) ; ExternalSecret `53eb1ce` → Secret `pact-broker-write-user`, 2 clés, `refreshInterval: 5m`.

## 1. Préconditions humaines (avant le flip)

1. ~~**Pousser les 4 commits non poussés** (`22e3886`…`c0ada12`, inclus — `22e3886` retire les 9 Jobs `oidc-rotation` clos,
   effet live propre sans lien avec pact), puis vérifier le Job `pact-write-user-setup` **Complete** : logs
   `vault-write: OK` + `len=58` + un `sha12=` (`kubectl logs job/pact-write-user-setup -n vault`) ; et
   `kubectl get secret pact-broker-write-user -n pact-broker -o jsonpath='{.data}' | jq -r 'keys[]'` → les DEUX clés **par nom** (`username`, `password`), jamais décodées.~~
   **✅ 2026-12-03 — REMPLIE et mesurée** : job `pact-write-user-setup` `succeeded=1`, startTime `2026-12-03T10:25:53Z` ;
   logs `vault-write: OK keys=password,username` + `password: OK len=58 sha12=6e64ecc3df4d` ; Secret `pact-broker-write-user`
   présent, 2 clés, owner=ExternalSecret ; apps `keycloak-realm` / `ci` / `ci-rotation` Synced/Healthy sur `f9bd309` ;
   les 9 Jobs `oidc-rotation` prunés (la liste du ns `vault` ne contient plus que `setup`) ; `DatabaseRole` pact pruné ;
   cluster CNPG `pact-broker-db` sain, ZÉRO restart (pod `db-1` inchangé depuis 2026-08-17).
2. **Vérifier l'opérateur reloader VIVANT dans le cluster** (une lecture) : sans lui, le flip garde un **trigger
   manuel à la classe Harbor** pour chaque rotation future — le benefit « rotation → restart auto » en dépend.
   **✅ 2026-12-03 — REMPLIE sous 3 nuances** :
   - a. Le mécanisme reloader n'a **jamais déclenché de restart en prod** (aucun `last-restarted-on` au cluster) →
        à la première rotation post-flip, **vérifier l'annotation sur le Deployment** ou retomber sur la classe
        trigger manuel Harbor.
   - b. Fenêtre `forbidden` mesurée **~05:1x-05:5x UTC quotidienne** (redémarrage apiserver k3s, cache RBAC froid —
        4 occurrences en 3 semaines, pas un défaut de policy, `can-i yes` entre) : une rotation dans cette fenêtre
        peut manquer le restart → **ne pas programmer le flip ni les rotations à cet horaire**, et relire (a) après chacune.
   - c. reloader v1.4.21 (ns `reloader`, chart 2.2.16) **n'EST PAS managé par ArgoCD** (aucune App) — survit selfHeal,
        ne survit pas un restore : dépendance implicite du runbook, à onboarder un jour.
3. **Le patch app §2 appliqué et poussé SUR LES 5 BRANCHES**, ou mergé `main`→branches. Sinon toute branche
   réintroduit des écritures anonymes et le flip est un faux sentiment de sécurité.
4. **Les 2 repo-secrets Woodpecker `PACT_BROKER_USERNAME` / `PACT_BROKER_PASSWORD` créés** (UI Settings → Secrets ;
   valeurs = login + password du dict Vault, lus en mémoire par l'humain via kubectl — jamais dans un shell, jamais en
   clair en git ; OU un dernier `PATCH` de l'API avec le token admin, circulaire mais une seule fois).
5. *(Optionnel, recommandé)* valider sur une branche de test que `quarkus-pact 1.6.0` honore bien les sysprops
   `pactbroker.auth.*` sous `@PactBroker` — sinon bascule sur le plan B `@PactBrokerAuth`, identifié par l'audit.

## 2. DIFF app (`bruno/link-shortener` — hors gitops)

- `.woodpecker.yaml`, step `pact-broker` :
  - `environment:` (L273-278) — ajouter `PACT_BROKER_USERNAME: { from_secret: PACT_BROKER_USERNAME }` et idem `PASSWORD` ;
  - L335 (curl publish) — ajouter `-u "$PACT_BROKER_USERNAME:$PACT_BROKER_PASSWORD"` ;
  - L352-354 (`mvn verify`) — ajouter `-Dpactbroker.auth.username="$PACT_BROKER_USERNAME"` + `-Dpactbroker.auth.password="$PACT_BROKER_PASSWORD"` ;
  - step `deploy-gate`, L368 (curl can-i-deploy) — **même `-u`** : défense en profondeur à coût nul (le GET reste public).
- `pom.xml` — bloc surefire `systemPropertyVariables` (L169-180), ajouter les deux passes
  `<pactbroker.auth.username>${pactbroker.auth.username}</pactbroker.auth.username>` (+ password) : idempotent. Les
  `<properties>` par défaut (L22-26) restent **VIDES** — y renseigner une valeur créerait un **4ᵉ consommateur silencieux**
  via le step `sonar-qa`, qui lance les tests sans ces sysprops (mesuré L22 + test L24-25) et casserait au flip.

## 3. Le flip (commit C)

`helm/releases/pact-broker/values.yaml`, bloc à insérer dans `broker.config:` (actuellement L2-L18) :

```yaml
    basicAuth:
      enabled: true
      allowPublicRead: true              # GET publics + POST for-verification (règle du gem, §0.2)
      publicHeartbeat: true
      enablePublicBadgeAccess: false
      writeUser:
        existingSecret: pact-broker-write-user
        existingSecretUsernameKey: username
        existingSecretPasswordKey: password
        # username / password : LITTÉRALEMENT vides, ou absents. Dès qu'une valeur y apparaît, le chart prend la
        # branche `value:` et réintroduit le clair dans git.
```

Et `bootstrap/appset-helm.yaml:115` : `?v=5` → `?v=6` (cache-buster obligatoire, valueURL lue en raw GitHub).
Rollout attendu (le bloc change le pod-template) ; le reloader n'est ici qu'un **filet** pour les rotations futures.

## 4. Preuves post-flip (toutes depuis l'intérieur du cluster, une seule session)

- `GET` anonyme `/pacts/…` → **200**
- `POST` anonyme `for-verification` → **200** — LA route sémantiquement-litre, tenue par la règle du gem ; son 401
  signerait un flip mal câblé, pas un succès.
- `PUT` anonyme `/pacts…` → **401** ← l'objectif du flip.
- `PUT` avec credentials → **2xx**.
- env rendus : `BASIC_AUTH_USERNAME` / `BASIC_AUTH_PASSWORD` passés à `present=True` — **valeurs jamais rendues**.
- un run complet `link-shortener` `main` **vert**, `pact-broker` et `deploy-gate` compris.
- canaris SSO / edge **inchangés à 1** (le flip ne touche pas la route publique fwd-auth).

**Rollback** = `git revert` du seul fichier values (+ `?v=7` sur la valueURL) ; dict Vault, ESO et Job restent en place,
inertes — rien à nettoyer côté données. Les doc qui décrivent l'état anonyme d'aujourd'hui (`docs/services.md:80`,
AGENTS.md) se mettent à jour après les preuves, en geste distinct.
