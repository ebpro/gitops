# OpenCode (in-cluster agent server)

Deploys the OpenCode AI coding agent (`opencode web`, port 4096) into the
`opencode` namespace, fronted by Traefik + oauth2-proxy (Keycloak SSO) at
`https://opencode.ebruno.fr`.

## One-off prerequisites (NOT in git)

The Deployment stays pending until **all** of these exist. They are data-level
operations and are intentionally not managed by ArgoCD:

1. **Vault path `secret/opencode`** must be created with the 8 keys below.
   Values come from `/etc/opencode/opencode.env` on the K3s host (root-only).
   Until it exists the `opencode-secrets` ExternalSecret stays unsynced.
   `serverPassword` is a **NEW random password** for the in-cluster server
   (do NOT reuse the host one) — it is also needed for `opencode attach -p`
   and the Woodpecker attach steps.

   ```sh
   vault kv put secret/opencode \
     serverPassword="<new random password>" \
     vllmApiKey="<from env file VLLM_API_KEY>" \
     lisLabApiKey="<LIS_LAB_API_KEY>" \
     sonarToken="<SONAR_TOKEN>" \
     githubToken="<GITHUB_TOKEN>" \
     giteaToken="<GITEA_TOKEN>" \
     woodpeckerToken="<WOODPECKER_TOKEN>" \
     gitopsGiteaToken="<token with write on ebpro/gitops>"
   ```

   > **9th key / gateway dependency:** `opencode-secrets` also sources one
   > **additional** key, `litellmMasterKey`, from Vault path
   > **`secret/llm-gateway`** via a cross-path `remoteRef` (see
   > `external-secret.yaml`). It is **NOT** part of `secret/opencode`, so
   > `opencode-secrets` ends up with **9 keys total** and the deployment
   > consumes it as `LITELLM_MASTER_KEY`. `secret/llm-gateway` is **shared
   > with the llm-gateway workload** and must also exist for a full sync —
   > until it does the ExternalSecret stays unsynced.

2. **Image** `harbor.ebruno.fr/bruno/opencode:b74ef1d` must exist in Harbor.
   It lives in the **PRIVATE `bruno`** Harbor project and is built by
   **Woodpecker** (gitea repo `bruno/opencode-image`); the tag is the **short
   commit SHA**.

3. **`harbor-registry-secret`** must exist in ns `opencode` (one-off copy from
   ns `ci`):

   ```sh
   kubectl get secret harbor-registry-secret -n ci -o json \
     | jq 'del(.metadata.namespace,.metadata.resourceVersion,.metadata.uid,.metadata.creationTimestamp,.metadata.managedFields)' \
     | kubectl apply -f -
   ```

4. **`harbor-bruno-pull`** (HARD PREREQUISITE) must exist in ns `opencode`.
   The image `harbor.ebruno.fr/bruno/opencode:b74ef1d` lives in the **PRIVATE
   Harbor project `bruno`**, so the pod needs a pull secret with `bruno`
   access. The generic `harbor-registry-secret` robot is scoped to
   `link-shortener` and **CANNOT pull `bruno`** — without this secret the pod
   stays `ImagePullBackOff`. Credentials come from Vault
   `secret/data/harbor/bruno` (robot `robot$opencode-k3s`):

   ```sh
   kubectl -n opencode create secret docker-registry harbor-bruno-pull \
     --docker-server=https://harbor.ebruno.fr \
     --docker-username 'robot$opencode-k3s' \
     --docker-password '<vault secret/data/harbor/bruno:password>'
   ```

5. **Model endpoint** reaches vLLM on host `10.2.248.31:8001` via the existing
   autossh tunnel.

## Files

| File | Purpose |
|---|---|
| `external-secret.yaml` | ExternalSecret → 10 keys from Vault `secret/opencode` + `litellmMasterKey` from `secret/llm-gateway` (11 keys total ; les 2 clés `githubSshKey`/`giteaSshKey` ajoutées par la migration V2, cf. runbook ci-dessous) |
| `pvc.yaml` | 20Gi `local-path` PVC for agent data (`XDG_DATA_HOME=/data`) |
| `serviceaccount-rbac.yaml` | SA + read-only ClusterRole for the kubernetes MCP server |
| `deployment.yaml` | The `opencode web` server (Recreate strategy, RWO PVC) |
| `service.yaml` | ClusterIP :4096 |
| `ingress.yaml` | Traefik IngressRoute + oauth2-proxy ForwardAuth (SSO) |

## Runbook migration V2 (2026-12)

Migration du déploiement in-cluster vers OpenCode **V2.5.1** (`@opencode/cli`,
binaire `opencode`), **master seul — phase 1**. La config partagée vit dans le
repo GitHub privé `ebpro/opencode-config` (clone de référence hôte :
`~/.config/opencode`) et est clonée au démarrage du pod par l'initContainer
`config-sync` (deps npm/MCP installées dans l'emptyDir `config`).

> **État initial volontaire : `replicas: 0`.** La bascule à 1 n'intervient qu'
> après la migration des données (S5/S6). Les étapes S1–S5 sont des opérations
> data-level / HITL, hors ArgoCD (seed Vault et clés **jamais** dans le repo).

- **S1 — Clés SSH.** Compte machine GitHub `agent-lead` + clé SSH ed25519 du
  compte Gitea `agent-lead`. Les clés **privées** vont dans Vault via
  gopass/stdin — **jamais** dans le chat ni dans le repo ; les clés
  **publiques** sont enregistrées sur les forges (deploy key GitHub en lecture
  seule sur `ebpro/opencode-config` ; clé SSH côté Gitea).
- **S2 — Seed Vault.** Ajouter à `secret/opencode` les 2 propriétés
  `githubSshKey`, `giteaSshKey`. Sans elles, l'ExternalSecret
  `opencode-secrets` (11 clés) reste unsynced et le pod ne démarre pas.
  **Option A actée 2026-12-12 :** le provider ouranos1 de la config
  partagée route via le gateway litellm in-cluster
  (`http://litellm.llm-gateway.svc.cluster.local:4000/v1`, auth
  `LITELLM_MASTER_KEY` déjà câblé, CiliumNetworkPolicy llm-gateway
  autorise déjà le ns opencode) — qwenKey retiré des manifests.
  Exposition LAN du gateway : `litellm.ebruno.fr`
  (`kubernetes/ingress/litellm-*.yaml`), record DNS OVH créé HITL.
- **S3 — Build de l'image.** Woodpecker `bruno/opencode-image` : builder
  `@opencode/cli` **2.5.1** en multi-arch (`buildx` amd64+arm64), tag = short
  SHA. Prérequis Dockerfile : binaire V2 (entrypoint `serve`, port 4096),
  `git`, `openssh-client`, `node >= 22`. Remplacer ensuite le placeholder
  `V2-PENDING-BUILD` par le short SHA dans `deployment.yaml` (**2
  occurrences** : initContainer `config-sync` + conteneur principal).
- **S4 — Commit + push (HITL) → ArgoCD sync.** Push de `main` ; ArgoCD applique
  le nouveau manifeste avec `replicas: 0` — aucun rollout, la bascule est
  volontairement différée.
- **S5 — Migration des données.**
  1. Backup tar des data-dirs hôtes : `~/.local/share/opencode` sur
     `compute-lsis-2` = **base maîtresse (~8.9G)** ;
     `compute-lsis-1.lis-lab.fr` = sessions à exporter. Backup tar **aussi** du
     contenu du PVC actuel (`opencode-data`).
  2. Adoption : data-dir `compute-lsis-2` → PVC `/data`
     (`XDG_DATA_HOME=/data`, chemins relatifs identiques).
  3. Export des sessions de `compute-lsis-1` via l'API V2
     (`GET /api/experimental/session/{id}/export?sanitize=false`, corps
     `{info, messages}`) sur une **copie one-shot**, puis import dans le
     master (`POST /api/experimental/session/import`).
  4. Copier `auth.json` + `mcp-auth.json` vers le PVC — **jamais imprimés**.
- **S6 — Scale `replicas: 1` → vérifs.** Comptage des sessions, SSO
  `opencode.ebruno.fr`, serveurs MCP (deps installées par `config-sync`),
  provider `ouranos1` via litellm (`LITELLM_MASTER_KEY`, déjà câblé).
- **S7 — Phase 2 (hors commit).** Worker arm64 `lima-k3s-agent` +
  NetworkPolicies egress.
- **S8 — Soak 30 j** puis décommissionnement des services hôtes.

> **Note config V1/V2 :** la config V1 de `opencode-config` est lue telle
> quelle par V2 (normalisation mémoire) ; une conversion native optionnelle
> est possible ultérieurement.

### Notes d'exploitation — clés SSH

- Le conteneur principal partage l'emptyDir `config` avec `config-sync` : il
  **peut** utiliser la clé `0600` `/xdg/.ssh/github_agent_lead` via
  `GIT_SSH_COMMAND` pour d'éventuels clones GitHub runtime — ou préférer
  HTTPS + `GITHUB_TOKEN` (déjà câblé) avec :
  `git config --global url."https://x-token:${GITHUB_TOKEN}@github.com/".insteadOf "https://github.com/"`.
- Idem Gitea avec `/xdg/.ssh/gitea_agent_lead`.
- Les clés montées dans `/ssh-keys` (mode `0440`, groupe `fsGroup 1000`) ne
  sont **jamais** utilisées en direct par OpenSSH (il refuse les clés avec
  bits groupe/others — « Bad owner or permissions ») : `config-sync` les copie
  en `0600` dans `/xdg/.ssh` à chaque démarrage.

### Propagation des mises à jour de config (OPS-11, 2026-12-14)

Modèle : **pull-at-boot pur**. `config-sync` (initContainer `node:22`) reclone
`ebpro/opencode-config` dans l'emptyDir `/xdg` a chaque demarrage du pod ;
aucun surveillant ne tourne entre les demarrages. **Couplage temporel reel :
une modification de config poussee sur GitHub devient effective au prochain
redemarrage du pod** — mise l'echelle, rollout git, reboot de noeud, ou lever
explicite ci-dessous.

**Niveau 1 — le levier d'operateur (documente, git-propre, seul mecanisme
en place) :**

```bash
kubectl delete pod -n opencode -l app.kubernetes.io/name=opencode
# selfHeal recree le pod depuis le Deployment INCHANGE ; config-sync
# reclonche le HEAD courant d'origin.
```

- Aucune derive git : le manifeste ne bouge pas, l'app ArgoCD reste
  `Synced/Healthy` (seule la sante transite par `Progressing` pendant la
  reprise, ~40 s mesure).
- **NE JAMAIS utiliser `kubectl rollout restart`** sur cette app : l'annotation
  `restartedAt` survivante dans le pod-template live cree un OutOfSync fantome
  permanent apres sync vert (classe documentee au ledger global, OPS-8).
- Fraicheur verifiable sans secret : `git -C /xdg/opencode rev-parse HEAD`
  (dans le conteneur `opencode`, emptyDir partage) compare a
  `git ls-remote https://github.com/ebpro/opencode-config.git HEAD`.

**Epreuve mesuree le 2026-12-14 (reproductible) :** clone du pod a
`907ee98` / origin a `c78b4e7` → lever niveau 1 → nouveau pod
`opencode-56d54698cd-rll56` Ready en ~36 s, clone = `c78b4e7` (== origin),
app `Synced/Healthy` tout du long, diff git vide. Le delta etait naturel
(aucune ecriture dans le repo de config, conforme a l'anti-goal).

**Niveau 2 — declencheur automatique (NON arbitre, NON implemente) :** un
poller de HEAD ou un write-back d'annotation de revision (facon ArgoCD
image-updater) ne se justifie que si un besoin reel de fraicheur sans
redemarrage apparait. Decision humaine requise ; si go, ecrire d'abord un
ticket-suivi au format contrat, puis un manifeste additionnel dans
`kubernetes/opencode/` uniquement.

## Route « un serveur par machine » (2026-12-14, `ingress-hosts.yaml`)

`opencode-lsis-1` / `opencode-lsis-2` / `opencode-pcgpu` en `*.ebruno.fr`
marchent comme `opencode.ebruno.fr` (SSO + pair one-time) mais visent le
`opencode serve` de la machine (Endpoints statiques, pas de selecteur).

Par hote (ex. pcgpu ; systemd-user pour survivre aux sessions) :

```bash
# une fois : autorite locale du port (le GPU a ufw qui ne laissait passer que 22)
sudo ufw allow from 10.2.0.0/16 to any port 4096 proto tcp
# service utilisateur — LE FLAG --SERVICE EST ESSENTIEL :
# sans lui, `opencode pair` (qui ne connait que le background service) leve un
# daemon sur un port ephemere distinct du serve route : split front/daemon,
# /auth/connect 401 garanti (mesure pod + mesure GPU 2026-12-14).
mkdir -p ~/.config/systemd/user
cat > ~/.config/systemd/user/opencode-serve.service <<'UNIT'
[Unit]
Description=opencode v2 server (route ebruno.fr par machine)
[Service]
ExecStart=%h/.opencode/bin/opencode serve --service --hostname 0.0.0.0 --port 4096 --print-logs
Environment=OPENCODE_DISABLE_AUTOUPDATE=true
Restart=on-failure
[Install]
WantedBy=default.target
UNIT
systemctl --user daemon-reload && systemctl --user enable --now opencode-serve
# cote client : login navigateur puis lien frais a chaque appareil
opencode pair --url https://opencode-pcgpu.ebruno.fr
```

Verifs lead (apres push + rollout) : `curl -o /dev/null -w '%{http_code}'
https://opencode-<hote>.ebruno.fr/` = 302 SSO ; `kubectl get endpoints -n
opencode` peuple ; reconciler keycloak applique les redirectUris en <=15 min.
Hote eteint = 502 sur SA route uniquement. Canary SSO : les 3 nouvelles paires
(client proxy, callback) ne sont pas encore sous sonde — extension prevue.
