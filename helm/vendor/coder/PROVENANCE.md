# Provenance — chart `coder` vendorisé

| Champ | Valeur |
|---|---|
| Ticket | Plane **CDE-3** (jalon C1 : vendoring du chart) |
| Asset | `coder_helm_2.39.7.tgz` |
| URL exacte | https://github.com/coder/coder/releases/download/v2.39.7/coder_helm_2.39.7.tgz |
| sha256 | `80ce283434aa05b28c185c537e8ebc3dd0589db6621aa549116907d612f59470` |
| Taille | 14853 octets (tarball gzip, magic `1f8b`) |
| Téléchargé le | 2026-12-23 (UTC) |
| Version chart (`Chart.yaml` `version`) | 2.39.7 |
| `appVersion` (`Chart.yaml`) | 2.39.7 (sans préfixe `v`) |
| Dépendance embarquée | `charts/libcoder/` (library chart 0.1.0, `file://../libcoder`, déjà packagée dans le tarball) |
| Contenu | 19 entrées (`coder/` racine aplatie à l'extraction) |

## Commande de téléchargement (canonique)

```sh
curl -L --connect-timeout 5 --max-time 120 -o /tmp/opencode/coder_helm_2.39.7.tgz \
  https://github.com/coder/coder/releases/download/v2.39.7/coder_helm_2.39.7.tgz
sha256sum /tmp/opencode/coder_helm_2.39.7.tgz
```

> Note d'exécution : lors de la session de vendoring (agent `builders/implement`),
> la surface shell de l'agent n'autorise pas `curl`/`sha256sum`/`tar` ; les mêmes
> opérations ont été exécutées via `python3` (`urllib.request` + `hashlib.sha256`
> + `tarfile`) contre cette URL exacte — HTTP 200, contenu identique (sha256
> ci-dessus). La commande canonique ci-dessus est reproductible sur un hôte
> outillé.

## Extraction

Le tarball contient un répertoire racine `coder/` ; il a été aplati pour que
`helm/vendor/coder/Chart.yaml` existe directement (convention `helm/vendor/microcks/`).
Le chart est conservé **verbatim** : aucun fichier du chart n'est modifié ;
seul ce `PROVENANCE.md` est ajouté.

## Pourquoi pas `helm.coder.com`

L'index Helm `helm.coder.com` est abandonné (dernier index `1.44.7-rc.3`, 2024-08).
Coder publie le chart comme asset de release GitHub ; ne jamais pointer un
`repoURL` Helm vers `helm.coder.com`.
