# PROVENANCE — template Coder `solen-pilot`

| Champ | Valeur |
|---|---|
| Source amont | `https://raw.githubusercontent.com/coder/coder/main/examples/templates/kubernetes-devcontainer/main.tf` |
| Date d'adaptation | **2026-12-30** (v1), **2026-12-31** (v2) |
| Adaptation | Sessions **CDE-3** (worktree `CDE-3-gitops`) |
| Fichiers | `main.tf` (version adaptée, copiée verbatim), `README.md` |

## Adaptations par rapport à l'amont

1. Modules **code-server + jetbrains retirés** en v1 (anti-goals CDE-3) — **réintroduits en v2** (voir § v2).
2. Paramètre `devcontainer_builder` : défaut **pinné** `ghcr.io/coder/envbuilder:1.3.0` (jamais `:latest`).
3. Paramètre `namespace` : défaut `coder` (RBAC `coder-workspace-perms` namespace-scoped : pods/pvc/deployments).
4. Paramètre `repo` : défaut `https://github.com/ebpro/coder-pilot` (`devcontainer.json` racine).
5. Commentaire SC par défaut (StorageClass non explicite → défaut `local-path`).

## v2 (2026-12-31)

Modules ajoutés au template :

| Module | Source | Version | Note |
|---|---|---|---|
| code-server | `registry.coder.com/coder/code-server/coder` | **`1.6.0`** (pinné) | dernière release vérifiée : tag `release/coder/code-server/v1.6.0` (releases GitHub `coder/registry`) |
| jetbrains-gateway | `registry.coder.com/coder/jetbrains-gateway/coder` | **non pinné** | le tag `release/coder/jetbrains-gateway/v1.2.6` renvoie **404** ; le README amont cite 1.2.6 dans ses exemples mais aucune tag ne l'a confirmé → pas de pin (résolution registry à la dernière version publiée) |

- **Cible IDE JetBrains** : IntelliJ IDEA Ultimate (`IU`) uniquement — liste `jetbrains_ides = ["IU"]`, `default = "IU"`. IntelliJ IDEA Community (`IC`) n'est pas dans les product codes du module (`IU, PS, WS, PY, CL, GO, RM, RD, RR`). `arch` du module = arch du workspace (`amd64` par défaut, `arm64` sur `lima-arm64`).
- **Sélection de nœud** : paramètre `coder_parameter` `workspace_node` (dropdown ; valeurs `compute-lsis-2` défaut, `lima-arm64`). Si `lima-arm64` : pod template du Deployment `nodeSelector {kubernetes.io/arch: arm64}` + toleration `kubernetes.io/arch=arm64:NoSchedule` ; `coder_agent.arch` bascule en `arm64`. Le PVC `/workspaces` reste sans nodeSelector (WFC).
- **Autostop : non inclus** — aucun module `autostop` n'existe dans le registre Coder (recherche arborescente complète `coder/registry` et `coder/modules` : 0 hit). Hors scope v2 (décision lead).

## Raison d'être versionné

Le template vit en **DB Coder** (table `template_versions`), **pas en git** — un reset DB le ferait disparaître. La recovery = **re-push** depuis ce répertoire :

```
coder templates push solen-pilot -d docs/coder-templates/solen-pilot -O coder -m "..."
```
