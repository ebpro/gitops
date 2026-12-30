# PROVENANCE — template Coder `solen-pilot`

| Champ | Valeur |
|---|---|
| Source amont | `https://raw.githubusercontent.com/coder/coder/main/examples/templates/kubernetes-devcontainer/main.tf` |
| Date d'adaptation | **2026-12-30** |
| Adaptation | Session **CDE-3** (worktree `CDE-3-gitops`) |
| Fichiers | `main.tf` (version adaptée, copiée verbatim), `README.md` |

## Adaptations par rapport à l'amont

1. Modules **code-server + jetbrains retirés** (anti-goals CDE-3).
2. Paramètre `devcontainer_builder` : défaut **pinné** `ghcr.io/coder/envbuilder:1.3.0` (jamais `:latest`).
3. Paramètre `namespace` : défaut `coder` (RBAC `coder-workspace-perms` namespace-scoped : pods/pvc/deployments).
4. Paramètre `repo` : défaut `https://github.com/ebpro/coder-pilot` (`devcontainer.json` racine).
5. Commentaire SC par défaut (StorageClass non explicite → défaut `local-path`).

## Raison d'être versionné

Le template vit en **DB Coder** (table `template_versions`), **pas en git** — un reset DB le ferait disparaître. La recovery = **re-push** depuis ce répertoire :

```
coder templates push solen-pilot -d docs/coder-templates/solen-pilot -O coder -m "..."
```
