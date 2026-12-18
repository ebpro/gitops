# Mirror Vault → gopass — client secrets OIDC (runbook)

`infrastructure/secrets/mirror_vault_to_gopass.py` mire les feuilles client-secret de Vault (in-cluster, via `kubectl exec -i vault-0`) vers le store gopass de l'hôte admin k3s, pour que les agents et jobs de rotation ayant accès à gopass les consomment sans token Vault.

La copie de référence vit dans le repo ; l'emplacement d'origine `/tmp/opencode/mirror_vault_to_gopass.py` (éphémère) ne fait pas foi.

## Quand l'utiliser

- Après une rotation de client-secret OIDC (la feuille Vault est à jour, le miroir gopass doit l'être aussi).
- À l'arrivée d'un nouveau client secret dans le store.
- Avant un job de rotation qui lit sa source dans gopass.

## Prérequis

- Hôte admin k3s : `kubectl` joignant le ns `vault`, store `gopass` déverrouillé, `python3`.
- Le script n'écrit JAMAIS dans Vault : lecture des feuilles + écriture des entrées gopass uniquement.

## Gate HITL (obligatoire)

1. `python3 infrastructure/secrets/mirror_vault_to_gopass.py --dry-run` — conventions + état courant (sha12/longueurs seulement).
2. Relecture humaine : destinations (DEST_MAP), feuilles Vault cibles, état gopass (ABSENT/PRÉSENT).
3. `python3 infrastructure/secrets/mirror_vault_to_gopass.py --yes` — écriture puis re-vérification indépendante (égalité sha12 gopass == vault).

Jamais de `--yes` sans relecture du dry-run. Le script n'imprime AUCUNE valeur : chemins, `sha256[:12]`, longueurs, booléens uniquement ; le token root ne voyage jamais en argv (stdin pipe).

## Conventions et pièges (mesurés 2026-12-10)

- **`kubectl exec -i` est requis** : le token root (`vault-init`/`root_token`) passe par stdin ; sans `-i`, stdin n'est pas transmis, `read T` reçoit EOF, `VAULT_TOKEN=""` → requête anonyme → 403 cryptique. Garde-fou en place : token vide → `FATAL: empty token read from stdin` + exit 3.
- **Destinations par app (DEST_MAP)** : `apicurio → apicurio/oidc`, `microcks-ci → microcks/oidc-ci` (décision humaine 2026-12-10, option B). Le préfixe dérivé automatiquement (parent de la première entrée triée matchant argocd/gitea → `argocd/`) est un FALLBACK seul — ne pas s'en servir pour un nouveau client : ajouter une entrée DEST_MAP explicite alignée sur la convention du store (`<app>/<kind>`).
- **SOURCES fermé** : les clients à miroirer sont un dict hardcoded (auditabilité). `gopass insert -f <path>` se fait par stdin, jamais en argv.
- **Piège `gopass show -o` (mesuré 2026-12-18)** : `-o` = `--password` ; gopass parse l'entrée et ne rend que la PREMIÈRE ligne d'un secret multiligne (PEM : 31 octets au lieu de 1674 → verdict DRIFT faux). Les lectures de preuve doivent utiliser `gopass cat <path>` (valeur brute).

## Étendre à un nouveau client

1. Ajouter dans `SOURCES` : `"client": ("secret/<chemin>", "<cle>")` — chemin feuille KV-v2 complet tel qu'adressé par `vault kv get` (sans préfixe `data/`).
2. Ajouter dans `DEST_MAP` : `"client": "<app>/<kind>"` conforme au store existant.
3. Dry-run → relecture humaine → `--yes`.

## Run du 2026-12-10 (premier run, hôte admin)

Dry-run puis `--yes` verts. Créé : `apicurio/oidc` (sha12=a97423ce940c, len=86, source Vault `secret/keycloak#clientSecretApicurio`) et `microcks/oidc-ci` (sha12=0f1558e31ce2, len=58, source `secret/oidc/microcks-ci#clientSecret`). Re-vérification indépendante : `equal=True` ×2. Le sha12 de microcks-ci recoupe le registre de la campagne de rotation OIDC 2026-12-03 (« sha12 Vault==KC 0f1558e31ce2 »).
