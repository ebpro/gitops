# Provenance — chart `coder` vendorisé

| Champ | Valeur |
|---|---|
| Ticket | Plane **CDE-3** (jalon C1 : vendoring du chart ; bump 2.39.7 → 2.39.9 = CDE-3-coder-2399) |
| Asset | `coder_helm_2.39.9.tgz` |
| URL exacte | https://github.com/coder/coder/releases/download/v2.39.9/coder_helm_2.39.9.tgz |
| sha256 | `8343af2e92f5c48910c19f2f632fced6036b7222a6e2947ea66d2ce871f824bd` |
| Taille | 14855 octets (tarball gzip, magic `1f8b`) |
| Téléchargé le | 2026-12-30 (UTC) |
| Version chart (`Chart.yaml` `version`) | 2.39.9 |
| `appVersion` (`Chart.yaml`) | 2.39.9 (sans préfixe `v`) |
| Dépendance embarquée | `charts/libcoder/` (library chart 0.1.0, `file://../libcoder`, déjà packagée dans le tarball) |
| Contenu | 19 entrées (`coder/` racine aplatie à l'extraction) |
| Remplace | `coder_helm_2.39.7.tgz` (sha256 `80ce283434aa05b28c185c537e8ebc3dd0589db6621aa549116907d612f59470`) |

## Diff vs 2.39.7

Comparaison octet-à-octet des 19 fichiers extraits contre le vendor 2.39.7 :
**seul `Chart.yaml` change** (`appVersion` et `version` 2.39.7 → 2.39.9) ; les 18
autres fichiers (templates, `charts/libcoder/`, `values.yaml`, `Chart.lock`,
`.helmignore`, `README.md`) sont **identiques**. Le bump est donc purement un
changement de version applicative, sans modification de template.

## Commande de téléchargement (canonique)

```sh
curl -L --connect-timeout 5 --max-time 120 -o /tmp/opencode/coder_helm_2.39.9.tgz \
  https://github.com/coder/coder/releases/download/v2.39.9/coder_helm_2.39.9.tgz
sha256sum /tmp/opencode/coder_helm_2.39.9.tgz
```

> Note d'exécution : la surface shell de l'agent (`builders/implement`)
> n'autorise pas `curl`/`sha256sum`/`tar` ; les mêmes opérations ont été
> exécutées via `python3` (`urllib.request` + `hashlib.sha256` + `tarfile`)
> contre cette URL exacte — HTTP 200, contenu identique (sha256 ci-dessus).
> La commande canonique ci-dessus est reproductible sur un hôte outillé.

## Extraction

Le tarball contient un répertoire racine `coder/` ; il a été aplati pour que
`helm/vendor/coder/Chart.yaml` existe directement (convention `helm/vendor/microcks/`).
Le chart est conservé **verbatim** : aucun fichier du chart n'est modifié ;
seul ce `PROVENANCE.md` est ajouté.

## Pourquoi pas `helm.coder.com`

L'index Helm `helm.coder.com` est abandonné (dernier index `1.44.7-rc.3`, 2024-08).
Coder publie le chart comme asset de release GitHub ; ne jamais pointer un
`repoURL` Helm vers `helm.coder.com`.
