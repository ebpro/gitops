# ARC (Actions Runner Controller) — 0.14.x

GitHub Actions ephemeral runners for org `ebpro`, scale-set architecture (SOTA 2026).

| Piece | Where |
|---|---|
| Controller deployment | helm app `arc-controller` (`bootstrap/appset-helm.yaml`), ns `actions-runner-controller` |
| Org scale set (`ebpro-org`) | helm app `arc-org-runners` (`bootstrap/app-arc-org-runners.yaml`), ns `arc-runners` |
| Arm scale set (`ebpro-org-arm`) | helm app `arc-arm-runners` (`bootstrap/app-arc-arm-runners.yaml`), ns `arc-runners` |
| Large scale set (`ebpro-org-large`) | helm app `arc-large-runners` (`bootstrap/app-arc-large-runners.yaml`), ns `arc-runners` |
| AI review scale set (`ebpro-ai-review`) | helm app `arc-ai-review-runners` (`bootstrap/app-arc-ai-review-runners.yaml`), ns `arc-runners` |
| GitHub App `arc-gitops-ebruno` (runner mgmt) | Vault `secret/data/github/arc-app` (`github_app_id`, `github_app_installation_id`, `github_app_private_key`) → ExternalSecret `arc-github-creds` (this dir) → K8s secret in `arc-runners` |
| Selftest workflow | `.github/workflows/arc-selftest.yaml` (workflow_dispatch; matrix legs `runs-on: [ebpro-org, linux, self-hosted, x64]` / `[..., arm64]`) |

## Jobs → runner scheduling (unified fleet labels, 2026-09-09)

Both scale sets carry the shared fleet label `ebpro-org` and differ only in the
arch label, so one selector family covers the whole fleet. The three selectors:

```yaml
runs-on: [ebpro-org, linux, self-hosted]            # portable — any arch (random)
runs-on: [ebpro-org, linux, self-hosted, x64]       # pin x86-64
runs-on: [ebpro-org, linux, self-hosted, arm64]     # pin arm64
```

Rendered labels per set. Git values, live `AutoscalingRunnerSet.spec` values and
the effective GitHub-side labels were cross-checked 2026-11-03 and agree:

| Scale set | Declared `runnerScaleSetLabels` (git == live ARS) | Extra label ARC registers | `max` | dind | Placement | Runner limits (req → lim) |
|---|---|---|---|---|---|---|
| `ebpro-org` | `self-hosted, linux, ebpro-org, x64` | `ebpro-org` (no-op, already present) | 2 | yes | `nodeSelector: amd64` | 2c/4Gi → 4c/8Gi, 10Gi ephemeral |
| `ebpro-org-arm` | `self-hosted, linux, ebpro-org, arm64` | `ebpro-org-arm` | 2 | yes | `nodeSelector: arm64` + arch toleration | 2c/4Gi → 4c/16Gi, 10Gi ephemeral |
| `ebpro-org-large` | `self-hosted, linux, x64, large` | `ebpro-org-large` | 1 | yes | nodeAffinity `hostname=compute-lsis-2` (required) | 2c/4Gi → 4c/16Gi, 10Gi ephemeral |
| `ebpro-ai-review` | `self-hosted, linux, best-practices` | `ebpro-ai-review` | 1 | **no** (runner container only) | `nodeSelector: arm64` | 2c/4Gi → 4c/8Gi, 10Gi ephemeral |

ARC registers each scale set's **NAME as an additional runner label**, so a bare
scale-set name is a valid single-label selector and a fine-grained escape hatch.

Verified empirically 2026-11-03 — workflow `ARC label probe` (run
`41587316050`, repo `ebpro/ghactions-test`, reusable file
`.github/workflows/arc-label-probe.yml`): `runs-on: ebpro-org-large` was picked
up by pod `ebpro-org-large-kc5qc-runner-f6s48` (`RUNNER_ARCH=X64`) and
`runs-on: ebpro-org-arm` by `ebpro-org-arm-5ggd7-runner-gdcpk`
(`RUNNER_ARCH=ARM64`). Neither string appears in those sets' declared labels
(see table), so the extra label is real and matched by GitHub. The mechanism is
scale-set-wide, so `ebpro-ai-review` / `ebpro-org` behave the same way — only
the two name-only legs above were directly probed.

Copy-paste selectors:

```yaml
runs-on: [self-hosted, linux, ebpro-org, x64]   # general x64 set (dind, 8Gi, max 2)
runs-on: [self-hosted, linux, ebpro-org, arm64] # general arm64 set (dind, 16Gi, max 2)
runs-on: [self-hosted, linux, ebpro-org]        # either general set — RANDOM arch
runs-on: [self-hosted, linux, x64]              # either x64 set (org or large) — pool NOT pinned; may also be taken by a live HPC runner (see rules); and (since 2026-11-18) may START one in notebook-* repos after a 10-min grace (hybrid overflow — see rules)
runs-on: [self-hosted, linux, x64, large]       # big-RAM x64 build box (dind, 16Gi, max 1)
runs-on: [self-hosted, linux, best-practices]   # AI review pool (NO dind, arm64, max 1)
runs-on: ebpro-org-arm                          # name-only form: exactly that one pool
runs-on: ebpro-org-large                        # name-only form: exactly that one pool
runs-on: ebpro-ai-review                        # name-only form: exactly that one pool
```

Reading rules:

- `ebpro-org` is the shared fleet label of the **two general sets only**. It
  matches `ebpro-org` + `ebpro-org-arm`; it does **not** match `large` or
  `ai-review` (neither declares it), and it can never reach the Slurm HPC tier
  (see `kubernetes/slurm-runner-broker/README.md`).
- `runs-on: ebpro-org` alone therefore means "either arch, first free slot" —
  always add the explicit `x64`/`arm64` label for arch-pinned work.
- The bare scale-set-name selectors are the only way to force one specific pool.
- The fleet-less hybrid `[self-hosted, linux, x64]` is **valid and does scale
  runners up** — re-verified 2026-11-03 (probe run `41588966507`): the leg was
  served by the org-x64 set (`ebpro-org-hflxm-runner-8z2b8`). But it does not
  pin a pool: eligible runners are the org-x64 set **and** `large` (both label
  supersets), and a *transiently online* HPC runner may also take it — and,
  since 2026-11-18, it can also **start** one: the broker's hybrid overflow
  spills runs older than 10 min in repos matching `notebook-[a-z0-9-]+` onto
  an ephemeral HPC runner (sub-cap 2 of the shared MAX_PARALLEL=4 budget,
  kill-switch `HYBRID_OVERFLOW_ENABLED` — full semantics in
  `kubernetes/slurm-runner-broker/README.md`). It never matches arm or
  `ai-review`, and a fleet-labelled run can never overflow (its label set is
  not the exact hybrid set). Use it only for pool-agnostic x64 work;
  prefer the explicit fleet selectors above for deterministic placement.

Notes:

- `x64` is the GitHub Actions convention (Docker/OCI call it `amd64`) — keep
  `x64`/`arm64` in labels and selectors.
- Runner labels are opaque strings: GitHub only checks that the job's
  `runs-on` set is contained in the runner's label set. Label correctness is
  guaranteed by each scale set's `template.spec.nodeSelector`
  (`kubernetes.io/arch: amd64`/`arm64`), which pins the runner pod to nodes of
  that arch — the label cannot drift from the machine.
- Historical (pre-unification): with the old per-set label sets, hybrids like
  `[self-hosted, linux, x64]` were observed NOT to trigger a scale event (job
  queued forever, verified 2026-08-20; no error raised anywhere). That is
  superseded: under the current unified labels the hybrid DOES scale up
  (verified 2026-11-03, probe run `41588966507`) — the behaviour is purely a
  function of which label sets exist, so re-probe after any label change
  instead of trusting either observation.

### Usage rules

1. **Fleet selector only for arch-independent work.**
   `[ebpro-org, linux, self-hosted]` lands on a random arch — fine for
   arch-agnostic steps (lint, docs, platform-independent tests). When you build
   container images, the build node's arch IS the image arch (no QEMU/binfmt on
   the arm node), so image builds must pin their leg
   (`[ebpro-org, linux, self-hosted, x64]` / `[..., arm64]`).
2. **Fail fast on arch.** Echo `uname -m` as the first step of any job whose
   output is arch-sensitive, so a scheduling surprise fails loudly with
   evidence instead of producing a wrong-arch artifact.
3. **All sets scale to zero.** Every scale set runs `minRunners: 0` — there is
   no warm runner and no capacity floor; the first job after an idle period
   pays a cold start (pod schedule + image pull + registration). Scaling is
   job-driven, capped by `maxRunners` (live ARS + git, 2026-11-03): **org 2,
   arm 2, large 1, ai-review 1**. The 2026-10-12 laptop-era values (org 4,
   large 2) were reduced in the 2026-10-23 wave-2c memory right-sizing; the
   full capacity rationale is in the header comments of
   `helm/releases/arc/org-scale-set-values.yaml` /
   `large-scale-set-values.yaml`. Note the large pool is `maxRunners: 1` with a
   **required** nodeAffinity on `compute-lsis-2`: a second large job queues
   rather than spilling to another node.
   NOTE: ARC 0.14.2 has no scale-down-delay knob. Verified 2026-11-03 two ways:
   the vendored CRD (`kubernetes/arc/crds/actions.github.com_autoscalingrunnersets.yaml`)
   contains zero `scaleDown*` properties, and no live ARS `spec` carries one.
   Idle scale-down timing is therefore the controller default — but a runner
   with an active job is never removed, so mid-build is safe.

## Multiarch (no QEMU)

- Both scale sets are arch-pinned via `template.spec.nodeSelector`
  (`kubernetes.io/arch: amd64` / `arm64`) — required so x64 jobs can never land
  on the arm node (its dind has no binfmt, so amd64 job containers would fail
  to start).
- Native multiarch build pattern: workflow matrix over `[amd64, arm64]`, each
  leg `runs-on` its arch-pinned selector
  (`[ebpro-org, linux, self-hosted, x64]` / `[..., arm64]`) and builds its
  platform natively, pushing per-arch tags; a final job assembles the manifest
  list registry-side with `docker buildx imagetools create` (no local pull, no
  QEMU/binfmt anywhere).
- The arm node is `lima-k3s-agent` (Lima dev VM): if the VM reboots, arm
  runners vanish and queued arm jobs wait until it returns (GitHub has no
  timeout for self-hosted labels). With `minRunners: 0` there is no warm arm
  runner to lose — and no pre-warming either: the first arm job after the node
  returns cold-starts like any other.
- The runner image `quarkus-ci-runner` is multiarch (amd64+arm64 in Harbor);
  `docker:28-dind` and the listener image are multiarch too — same image refs
  on both sets.

## Node taint & toleration (arm64)

The arm node `lima-k3s-agent` is tainted `kubernetes.io/arch=arm64:NoSchedule` so
x64 work can never land on it (its dind has no binfmt). Two pieces keep this
consistent under GitOps:

- **Kyverno enforces the taint** — ClusterPolicy `node-arm64-arch-taint`
  (`node-arm64-arch-taint.yaml`) runs admission+background and re-applies the
  taint on any arm64 Node, so it survives kubelet re-provisioning (kubelet is in
  `excludeGroups: system:nodes`, which the background rescan covers). Background
  Node mutation is allowed by the `kyverno:update-nodes` ClusterRole
  (`kyverno-node-mutation-rbac.yaml`), aggregated into the Kyverno background
  controller via the `rbac.kyverno.io/aggregate-to-background-controller` label
  (no separate binding). Kyverno's `resourceFilters` must not exclude
  `[Node,*,*]` for the admission path to see Nodes — handled in
  `helm/releases/kyverno/values.yaml` (`config.resourceFiltersExclude`) plus a
  documented one-off patch to the live `keep`-annotated ConfigMap.
- **ARM runners tolerate it** — `helm/releases/arc/arm-scale-set-values.yaml`
  adds `template.spec.tolerations` for `kubernetes.io/arch=arm64:NoSchedule` so
  the `ebpro-org-arm` runner pod can be scheduled onto the tainted node. Listeners
  intentionally stay on the x64 node (`listenerTemplate` has no toleration).

**VM-reboot behaviour:** `lima-k3s-agent` is a Lima dev VM. If it reboots, the arm
runner pods vanish (and re-appear job-driven — `minRunners: 0`, so only when a new
arm job is dispatched once the node is back), but the taint itself persists and is
re-asserted by Kyverno — no manual re-taint needed.

## Ops notes

- The 0.14.2 controller does **not** watch the `githubConfigSecret` change: after
  rotating the GitHub App credentials in Vault/ExternalSecret, restart the
  controller pod (it recreates the listener) for the new config to propagate.
- Scale set CRUD is **not** in the public REST API (`.../scaling-set-definitions`
  is 404). Internal endpoint: `_apis/runtime/runnerscalesets` on the actions
  service URL, using the admin connection from
  `POST /actions/runner-registration` (`RemoteAuth <registration token>`).
  Read-only probes: `GET .../runnerscalesets` (labels/stats) and
  `GET .../runnerscalesets/{id}/acquirablejobs` (204 = no job acquired).
 - The rebuilt Vault's `secret/` KV API is **fully writable with the root token**
   (PUT/read/DELETE verified 2026-08-20). Provisioning can go directly through the
   API (`http://vault-active.vault.svc.cluster.local:8200`), not just the pod's
   sidecar path. The dead key `secret/data/github/arc-runner` (revoked PAT) was
   purged via API on 2026-08-20.

## GitHub App credential rotation runbook

Chain (everything below is git-managed except the GitHub App itself and the Vault
entry): GitHub org settings → Vault `secret/data/github/arc-app` (keys
`github_app_id`, `github_app_installation_id`, `github_app_private_key`) →
ExternalSecret `arc-github-creds` (`arc-github-creds-external-secret.yaml`,
`refreshInterval: 24h`) → Secret `arc-github-creds` in ns `arc-runners` → consumed
by all four scale sets via `githubConfigSecret` in
`helm/releases/arc/*-scale-set-values.yaml`. The target Secret is ESO-owned
(`creationPolicy: Owner`, `mergePolicy: Replace`) — never edit it by hand; it is
rebuilt from Vault. The Vault entry is created out-of-band; recreate it with
(root token in the `vault-init` secret; this Vault CLI has no `kv merge`, so all
keys must go in one full put; KV-v2 user path — no `secret/data/` prefix):

    vault kv put secret/github/arc-app github_app_id=<APP_ID> \
      github_app_installation_id=<INSTALLATION_ID> github_app_private_key=@new-key.pem

1. **New key at GitHub** — org settings → GitHub Apps → `arc-gitops-ebruno` →
   Private keys → generate; download the PEM. Old keys stay valid until deleted —
   delete the previous one only after step 5 passes.
2. **Back up first** — `vault kv get secret/github/arc-app`; store the previous
   values off-cluster (password manager). Never paste them into tickets, chat, git.
3. **Write the new values** — full re-`put` (command above, real values instead of
   placeholders; `@file` avoids PEM-newline quoting issues).
4. **Propagate** — ESO only re-reads Vault every 24h; force it now:
   `kubectl annotate externalsecret arc-github-creds -n arc-runners force-sync=$(date +%s) --overwrite`
   (trigger-only — selfHeal removing the annotation afterwards is harmless; ESO acts
   on first sight). Then restart the controller pod (delete it; the Deployment
   recreates it): 0.14.2 does not watch `githubConfigSecret` (see Ops notes), and
   controller restart is what recreates the listeners that mount the Secret.
5. **Verify** — `kubectl logs -n actions-runner-controller deploy/arc-controller --tail=100`
   shows no auth failures (401 / invalid-client / message-session errors), then
   dispatch `.github/workflows/arc-selftest.yaml` (workflow_dispatch): runner
   spin-up and a green job prove the App signature end-to-end.
6. **Rollback** — re-run steps 3–4 from the step-2 backup. Recovery is Vault-side
   only while the old key is still valid at GitHub.

## Harbor image-pull credential rotation (node-pull robot)

Runner image pulls use the pull-only Harbor robot `robot$quarkus-microservices+node-pull`
(project `quarkus-microservices`, action `repository:pull`, never expires), NOT the
out-of-band admin secret. Chain: Harbor robot → Vault `secret/harbor/node-pull`
(key `config` = compact `.dockerconfigjson` string, host key `https://harbor.ebruno.fr`)
→ ExternalSecret `harbor-node-pull` (`harbor-node-pull-external-secret.yaml`,
`refreshInterval: 24h`, ESO-owned template emits `kubernetes.io/dockerconfigjson`)
→ Secret `harbor-node-pull` in ns `arc-runners` → referenced by all four
`helm/releases/arc/*-scale-set-values.yaml` `imagePullSecrets`.

Rotation (Harbor API is admin-only; run from inside a `harbor-core` pod against
`http://localhost:8080`; the robot token is only ever returned on create/refresh):

1. Refresh the secret: `POST /api/v2.0/robots/{id}/refreshsecret` (or delete+recreate),
   capture the new `secret` (never print it).
2. Rebuild the dockerconfig with the same host-key format and write it as ONE full
   put (this Vault CLI has no `kv merge`):
   `vault kv put secret/harbor/node-pull config=@new-dockerconfig.json` (user path —
   no `secret/data/` prefix).
3. Force ESO: `kubectl annotate externalsecret harbor-node-pull -n arc-runners force-sync=$(date +%s) --overwrite`.
   Running runner pods keep working (pull secrets are read at pod start by kubelet;
   new runners pick up the rotated Secret immediately).
4. Verify: `curl -u "<robot-name>:<new-secret>" http://localhost:8080/v2/quarkus-microservices/quarkus-ci-runner/tags/list` → 200.

The legacy Secret `harbor-registry-secret` (ns `arc-runners`, admin creds) is deliberately
kept as the rollback path: revert the four values-file `imagePullSecrets` names to it.
Do not delete it until the robot path has soaked.

## Runner image re-pin & signature runbook (OPS-1, 2026-12-29)

The runner image is pinned **by immutable digest** in four git files
(`helm/releases/arc/{org,arm,large,ai-review}-scale-set-values.yaml`) and the
pin is **signature-verified at admission** by Kyverno
(`kyverno-runner-image-verify.yaml`, ImageValidatingPolicy, keyless cosign —
issuer `https://token.actions.githubusercontent.com`, subject
`https://github.com/ebpro/quarkus-ci-runner/.github/workflows/runner-image.yml@refs/heads/main`,
Rekor). Re-pinning is therefore a THREE-part operation — image, signature,
verification — in that order:

1. **Re-sign the target digest FIRST** (the signature must exist before any pod
   is admitted against it). In `ebpro/quarkus-ci-runner`, dispatch
   `runner-image.yml` (`workflow_dispatch`, input `resign_digest=<sha256:...>`)
   from **main** (the sign step is branch-gated). The `resign-legacy` job runs
   on `[linux, x64]` **WITHOUT** the `ebpro-org` label on purpose: it must work
   while the ARC fleet is down (that is exactly when re-signing is needed —
   e.g. the 2026-12-29 freeze). It uses a temporary classic self-hosted runner
   on the admin host; deregister it afterwards. cosign v3 legacy-tag signing
   needs all three flags:
   `--new-bundle-format=false --use-signing-config=false --registry-referrers-mode legacy`.
   Success line: `OK: legacy tag sha256-<digest>.sig written and verified
   against the Kyverno pin`.
2. **Re-pin the digest** in the four values files (update the provenance
   comment too — build date, tag, runner version, what the old pin was), then
   bump the `?v=N` cache-buster on each `bootstrap/app-arc-*-runners.yaml`
   valueURL (ArgoCD caches raw-GitHub valueFiles aggressively). Commit, push,
   human merges; the four ASRs roll to the new generation.
3. **Verify end-to-end** — a fresh runner pod is `Running` on the new digest,
   and its PolicyReport shows `verify-arc-runner-image-signature = pass`.
   Independent check: `cosign verify` (v3.x AND v2.x with a fresh TUF home)
   against the issuer+SAN pin, and Harbor
   `HEAD /v2/quarkus-microservices/quarkus-ci-runner/manifests/sha256-<digest>.sig`
   → 200.

**Why the Kyverno pin is a tag-format `.sig` and not a referrer bundle**: the
admission verifier resolves the signature as `sha256-<digest>.sig` (legacy tag
format) in the same repository. Do not "modernise" it to referrer format
without re-testing the Kyverno path — the ivpol cosign verifier (Kyverno
≥ 1.16) reads tag signatures; the bundle-format migration is a separate,
untested change.

**Enforcement gate — REVERTED to Audit-only (OPS-75 emergency revert,
2026-12-30)**: the OPS-75 enforcement flip was attempted twice and both
attempts failed. PR #99 shipped `[Audit, Enforce]` — the ImageValidatingPolicy
API (Kyverno 1.18.2) has no `Enforce` value (enum is `Deny`/`Audit`/`Warn`;
`Enforce` is legacy ClusterPolicy vocabulary) and the API server rejected the
apply. PR #104 shipped `[Audit, Deny]` — schema-valid, sync green, but at
runtime the Deny path denied **every** new runner pod with `policy not
evaluated` (264 denials in 15 min across all EphemeralRunnerSets), freezing
the entire CI runner fleet. The policy is now back to `[Audit]` — the only
empirically proven state (PolicyReports accrue; 0 FAIL). **Lesson:** the
`[Audit, Deny]` combination is runtime-broken on Kyverno 1.18.2, and even a
bare `[Deny]` is unverified here — any re-attempt of enforcement MUST be
preceded by a proven-green admission test on a fresh runner pod (the OPS-1
evidence predates the Deny flip and does not cover it). `failurePolicy` stays
`Ignore` (fail-open) by deliberate contract; tightening it to `Fail` is a
separate, human-decided change.

**Enforcement gate — FLIPPED to bare `[Deny]` (OPS-90, 2026-12-31)**: the
canary-first path was human-approved and executed. PR #120 shipped
`ivpol-canary-deny` (`kubernetes/kyverno-policies/ivpol-canary-deny-test.yaml`,
mirror of this policy in bare `[Deny]`, scoped to namespace
`kyverno-ivpol-canary`). Admission test **GREEN** on Kyverno 1.19.2: the
signed pinned digest (`sha256:2b22bf22…`) was ADMITTED (verification
completes and passes under Deny), and a fake digest was DENIED with a
genuine terminal error — the kyverno#19513 `policy not evaluated` class did
**not** reproduce under 1.19.2. `verify-arc-runner-images` now ships bare
`[Deny]` — the canary-proven combination; `[Audit, Deny]` (the 1.18.2
runtime-broken combo) is deliberately not re-introduced. **Caveat (measured
on the canary):** under `[Deny]`, an evaluation error (registry 404,
Rekor/TUF unreachable) becomes a DENIAL — `failurePolicy: Ignore` covers
webhook-level failures only; an infra outage during runner-pod creation is
a temporary, self-recovering CI stall (ARC retries), unlike the permanent
1.18.2 freeze. **Post-flip verification:** first fresh runner pod admitted
+ OPS-81 metric series (`kyverno_image_validating_policy_execution_duration_seconds_count`,
`result` label) still emitted under Deny mode. **Canary cleanup:** PR
removing the canary manifest + namespace after the flip is verified.
**Emergency revert:** this file `[Deny]`→`[Audit]` (1 line, PR < 2 min).

**Stuck `queued` runs**: graceful cancel does not unblock runs queued against a
dead label family; use `POST .../actions/runs/<id>/force-cancel`.

## CRDs (vendored)

`crds/` holds the 4 CRDs from `gha-runner-scale-set-controller` **0.14.2**
(`autoscalinglisteners`, `autoscalingrunnersets`, `ephemeralrunners`, `ephemeralrunnersets`).

ArgoCD does not install a Helm chart's `crds/` directory by default, so these are
synced here as raw manifests (same reason the app uses an explicit
`controllerServiceAccount` in its values).

**When you bump the controller chart version**: re-extract
`gha-runner-scale-set-controller-*/crds/*.yaml` from the new chart tarball,
replace these files, commit + push. (Chart: `oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller`.)

## Node → Harbor pull path (WireGuard ingress contract)

Runner image pulls (`harbor.ebruno.fr/...`) are **kubelet/host-level network
operations** — pod-side `hostAliases` and in-cluster DNS are irrelevant to them.
The 2026-10-13 incident (runners on `pc-bruno-gpu` stuck in
`Init:ImagePullBackOff` pulling `quarkus-ci-runner`) was a **VPN-path** issue,
not the cluster (the earlier "compute-lsis-2 host firewall" attribution was
false — see endpoint facts below, verified 2026-10-16):

- The ingress VIP `10.2.248.31` is both the Traefik LoadBalancer IP and
  compute-lsis-2's own LAN IP. `harbor.ebruno.fr` has **no public A record by
  design** — TLS is ACME DNS-01 via OVH (`letsencrypt-ovh` resolver) — so the
  whole `*.ebruno.fr` platform is LAN/VPN-only.
- **The WireGuard endpoint is `wg-lum-users.lis-lab.fr:20023`** — a
  lab-managed gateway host (admin-managed, NOT part of this gitops repo and
  NOT a cluster node). Verified 2026-10-16: compute-lsis-2 has no VPN or
  firewall tooling at all (no `wg0` interface, no `wg`/`ufw` binaries),
  so no WG/firewall role belongs to it. WG net is `10.10.15.0/24`; the
  laptop client gets `10.10.15.77`.
- WG traffic therefore **arrives via wg-lum-users**: ufw/NAT/forwarding rules
  live on that gateway host, and VPN traffic reaches the VIP as forwarded
  LAN traffic, where Cilium eBPF DNATs it at TC-ingress on eth0 (documented
  quirk — the same path LAN clients take).
- **Firewall rule location:** WG-peer access to VIP ports 80/443 is governed
  by ufw/forwarding on **wg-lum-users** (host administration, outside git).
  The exact rule set there is (unconfirmed) from this repo.
- **Verification from a WireGuard peer:**
  - `nc -vz -w3 10.2.248.31 443` → succeeds
  - `curl -sk --connect-timeout 5 https://10.2.248.31/v2/ -H 'Host: harbor.ebruno.fr' -o /dev/null -w '%{http_code}\n'` → `401` (registry auth challenge — pull path healthy)
- **Regression symptom signature:** runner pods `Init:ImagePullBackOff` with
  `dial tcp 10.2.248.31:443: i/o timeout` **and** org scale-set slots exhausted
  (`maxRunners: 4`) — check the VPN path via wg-lum-users (peer reachability
  of `10.2.248.31:443`) before suspecting the cluster.
