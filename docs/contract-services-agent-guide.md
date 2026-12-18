# Guide agents — services de contrats du cluster (Apicurio · Microcks · Pact Broker)

> Généré 2026-12-10 depuis les preuves mesurées en session (recette client_credentials prouvée
> live des deux côtés : Apicurio CREATE 200 + GET 200, Microcks upload 201 ; endpoints confirmés
> sur l'OpenAPI v2 téléchargée du registry ; DNS in-cluster lus sur le cluster).
> **Audience** : agents avec accès CI (GitHub Actions / Woodpecker) et gopass.
> **Chaîne validée 2026-12-10** : Apicurio Registry 3.3.6 (gouvernance) + Microcks 1.14.0 (mocks)
> + Pact Broker (vérifications). La synchro du catalogue Backstage est la Phase 2 (pas encore disponible).

## 1. À quoi sert chaque service

| Service | URL publique | URL in-cluster | Rôle |
|---|---|---|---|
| Apicurio Registry | https://apicurio.ebruno.fr | http://apicurio.apicurio.svc (port 80) | Registre des contrats (OpenAPI/AsyncAPI/Avro) — source de vérité |
| Microcks | https://microcks.ebruno.fr | http://microcks.microcks.svc:8080 | Mocks + tests de contrats générés depuis les artefacts |
| Pact Broker | https://pactbroker.ebruno.fr | http://pact-broker.pact-broker.svc:80 | Vérification de contrats consumer-driven |

Les runners CI sont self-hosted ARC (`ebpro-org`/`linux`/`x64`) → les URLs `*.ebruno.fr` sont
joignables depuis la CI. L'URL in-cluster contourne Traefik et le fwd-auth (cf. §3 pour la
route publique d'Apicurio).

## 2. Authentification (Keycloak, realm `platform`)

**Seul endpoint de jeton qui existe** :

    POST https://keycloak.ebruno.fr/realms/platform/protocol/openid-connect/token
    Content-Type: application/x-www-form-urlencoded
    grant_type=client_credentials&client_id=<CLIENT>&client_secret=<SECRET>

→ JSON avec `access_token` (JWT **court-lived** — ne jamais le stocker, le minter par run).

| Client Keycloak | Service | Rôles |
|---|---|---|
| `registry-api` | Apicurio | publication/lecture des contrats |
| `microcks-ci` | Microcks | `manager`, `admin`, `user` |

Les deux sont des **comptes de service confidentiels** (`standardFlowEnabled: false`,
`directAccessGrantsEnabled: false` — source : `bootstrap/keycloak-reconciler/configmap.yaml`
L416-436) → **seul `client_credentials` fonctionne**. Pas de password grant, pas de code flow.

### Où sont les secrets (jamais les imprimer)

Source canonique = **Vault**, chemin `secret/data/keycloak` :
- clé `clientSecretApicurio` → secret du client `registry-api`
- clé `clientSecretMicrocksCi` → secret du client `microcks-ci`

Fallbacks vérifiés :
- **Secrets K8s** (déjà matérialisés par la plateforme) :
  - `kubectl get secret apicurio-oidc -n apicurio -o jsonpath='{.data.clientSecret}' | base64 -d`
  - `kubectl get secret keycloak-secrets -n keycloak -o jsonpath='{.data.CLIENT_SECRET_MICROCKS_CI}' | base64 -d`
- **GitHub** (repo `ebpro/starter-quarkus-microservices`) : secrets `APICURIO_CLIENT_SECRET`
  et `MICROCKS_CLIENT_SECRET` (write-only, posés le 2026-12-10).
- **gopass** : [À COMPLÉTER par l'opérateur — le store gopass miroite le Vault ; l'entrée
  canonique est `secret/data/keycloak` ci-dessus. Si absente de votre store, demander le seed.]

**Règle d'or** : pipez la valeur directement dans la commande suivante
(`kubectl ... | gh secret set X`, `-d "client_secret=$SECRET"`). Ne jamais `echo` une valeur.
Les preuves = codes HTTP, longueurs, hash — jamais la valeur elle-même.

## 3. Apicurio Registry (API v2)

Base : `${APICURIO_URL}/apis/registry/v2`. Groupe du pilote : **`ebpro`** (variable repo
`APICURIO_GROUP`). Auth : Bearer du jeton `registry-api`.

**Note route publique** : la route humaine d'Apicurio est sous fwd-auth motif B (depuis
2026-12-04, cf. docs/services.md §1) — un navigateur y est redirigé vers Keycloak. Les appels
**machine avec Bearer vers `/apis/...` sont prouvés 200 en direct** (mesuré 2026-12-10) ; en
cas de doute ou pour contourner Traefik, utiliser l'URL in-cluster `http://apicurio.apicurio.svc`.

**Créer / mettre à jour un artefact** (idempotent — prouvé HTTP 200) :

    curl -fsS -X POST "$APICURIO_URL/apis/registry/v2/groups/ebpro/artifacts?artifactId=mon-api&ifExists=RETURN_OR_UPDATE" \
      -H "Authorization: Bearer $TOKEN" \
      -H "X-Registry-ArtifactType: OPENAPI" \
      -H "Content-Type: application/yaml" \
      --data-binary @openapi.yaml

- `X-Registry-ArtifactType` : `OPENAPI` | `ASYNCAPI` | `AVRO` | `GRAPHQL` | `JSON`
- `Content-Type` : `application/yaml` ou `application/json`
- `ifExists` : `RETURN_OR_UPDATE` (recommandé), `FAIL`, `RETURN`, `UPDATE`, `SKIP`

**Lire / lister** :

    curl -fsS "$APICURIO_URL/apis/registry/v2/groups/ebpro/artifacts" -H "Authorization: Bearer $TOKEN"
    curl -fsS "$APICURIO_URL/apis/registry/v2/groups/ebpro/artifacts/mon-api/versions/1" -H "Authorization: Bearer $TOKEN"

**Désactiver un artefact** (retour arrière — prouvé HTTP 204) :

    curl -fsS -X PUT "$APICURIO_URL/apis/registry/v2/groups/ebpro/artifacts/mon-api/state" \
      -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
      -d '{"state":"DISABLED"}'

**⚠️ La suppression (`DELETE`) renvoie HTTP 405** — « Artifact deletion operation is not
enabled » (désactivé par défaut en 3.3.6 ; `GET /admin/config/properties` → 403 pour le rôle
`sr-developer`, la config admin n'est pas lisible avec ce client). Ne concevez aucun flux qui
dépend d'un DELETE ; utilisez l'état `DISABLED`. La suppression dure est une décision de
config admin (point ouvert).

## 4. Microcks (1.14.0)

Auth : Bearer du jeton `microcks-ci`.

**Uploader un artefact** (prouvé HTTP 201) :

    curl -fsS -X POST "$MICROCKS_URL/api/artifact/upload" \
      -H "Authorization: Bearer $TOKEN" \
      -F "file=@openapi.yaml" \
      -F "mainArtifact=true"
    # → 201, corps = "name:version"

**Limites mesurées de la 1.14.0 — ne pas les redécouvrir** :
- Aucun endpoint REST de liste/suppression d'artefacts exposé (`/api/artifacts`,
  `/api/resources`, `/api/artifact/search` → 404). Seuls `/api/services` et
  `/api/services/map` répondent 200. Nettoyage = via l'UI, ou après l'upgrade 1.16 (point ouvert).
- `features.async.enabled=false` et pas d'async-minion → les artefacts AsyncAPI sont
  **importés mais non testés au runtime** (gouvernance/mock seulement).
- Le ré-upload d'un même nom ne renvoie pas 409 → l'API tolère les ré-uploads.

## 5. Pact Broker (référence — déjà opérationnel)

- In-cluster : `http://pact-broker.pact-broker.svc:80` — GET et POST `for-verification`
  **anonymes** autorisés.
- Public : `https://pactbroker.ebruno.fr` — l'UI est sous fwd-auth ; les **écritures** API
  exigent le basic auth (`PACT_BROKER_BASIC_AUTH_ENABLED=true`, flip exécuté 2026-12-06 —
  cf. docs/pact-broker-flip-runbook.md).
- Secret d'écriture : Vault `secret/data/pact-broker-write-user` (clés `username`,
  `password`) ; côté Woodpecker = secrets globaux `PACT_BROKER_USERNAME`/`PACT_BROKER_PASSWORD`.
- Le broker construit toutes ses URLs depuis un `baseUrl` configurable = paire
  « in-cluster d'abord » séparée par un espace (`broker.config.baseUrl`,
  `helm/releases/pact-broker/values.yaml`). Ne pas modifier sans lire
  docs/pact-broker-flip-runbook.md.

## 6. Pattern CI de référence (copier-coller)

Implémentation canonique : job `deploy-contracts` de `.github/workflows/ci.yml` dans
`ebpro/starter-quarkus-microservices` (branche `fix/deploy-contracts-client-credentials`,
PR #137 — le job tourne au prochain push sur `main`).

Trois règles issues de l'incident du 2026-12-10 (401 sur token statique expiré, run
48414028895) :
1. **Jamais de token bearer statique** dans un secret/variable : les jetons KC expirent →
   401 structurel. Mint par run.
2. **Mint → mask → export** : curl vers le token endpoint → `jq -r '.access_token // empty'`
   → `::add-mask::` (GitHub) → `$GITHUB_ENV` / env des steps suivants.
3. **Valider les client secrets** (pas les tokens) dans l'étape de pré-check.

Squelette GitHub Actions :

    - name: Mint access tokens (client_credentials)
      run: |
        set -euo pipefail
        TOKEN=$(curl -fsS --connect-timeout 10 --max-time 30 -X POST "${KC_TOKEN_URL}" \
          --data-urlencode "grant_type=client_credentials" \
          --data-urlencode "client_id=${APICURIO_CLIENT_ID}" \
          --data-urlencode "client_secret=${APICURIO_CLIENT_SECRET}" \
          | jq -r '.access_token // empty')
        [ -n "$TOKEN" ] || { echo "::error::empty token" >&2; exit 1; }
        echo "::add-mask::${TOKEN}"
        echo "APICURIO_TOKEN=${TOKEN}" >> "$GITHUB_ENV"

Pour Woodpecker : même logique dans un step ; les client secrets viennent des secrets
repo/globaux Woodpecker, seedés par le pattern des jobs one-shot
(`kubernetes/keycloak-realm/*-credentials-to-woodpecker-job.yaml` — **sans
`ttlSecondsAfterFinished`** sur les jobs one-shot sous ArgoCD selfHeal, cf. AGENTS.md).

## 7. Table de décision rapide

| Je veux… | Faire |
|---|---|
| Publier / maj un contrat API | Apicurio `POST .../artifacts?ifExists=RETURN_OR_UPDATE` (client `registry-api`) |
| Mocker / tester un artefact | Microcks `POST /api/artifact/upload` (client `microcks-ci`) |
| Vérifier un contrat consumer | Pact Broker (anonyme in-cluster, basic auth écriture publique) |
| Retirer un contrat | Apicurio state `DISABLED` (le DELETE = 405) |
| Obtenir un jeton | `client_credentials` realm `platform` — jamais de token statique |

<!-- Sources : bootstrap/keycloak-reconciler/configmap.yaml (clients registry-api/microcks-ci,
vaultSecretKey) ; kubernetes/declarative/apicurio.yaml (QUARKUS_OIDC_CLIENT_ID, secret
apicurio-oidc) ; OpenAPI v2 registry (openapi.json téléchargé du registry 3.3.6) ; kubectl get
svc (DNS in-cluster) ; mesures live 2026-12-10 (mint 1330/1407, CREATE 200, upload 201,
DELETE 405, state 204) ; docs/services.md §1/3 (fwd-auth motif B apicurio) ;
docs/pact-broker-flip-runbook.md. -->