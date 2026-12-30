# slurm-runner-broker — Operator Runbook (Phase 1)

Brings up the ephemeral-runner tier: an in-cluster broker (`Deployment`
`slurm-runner-broker`, currently `replicas: 1` — **enabled**) that polls
GitHub org `ebpro` for queued runs labelled `[self-hosted, linux, x64, hpc]`
(and, since 2026-11-18, spills older fleet-less x64 runs in `notebook-*`
repos onto the same tier — hybrid overflow, see below) and `sbatch`-es one
ephemeral runner per queued job onto SMS partition `cpu` over
`ssh emmanuel.bruno@sms-ext.lis-lab.fr` (forced command
`$HOME/.local/bin/ebrunner-gate` — see step A3 +
[`../../slurm-runner-broker/ebrunner-gate.sh`](../../slurm-runner-broker/ebrunner-gate.sh)).

Broker code/image scaffold: [`../../slurm-runner-broker/`](../../slurm-runner-broker/README.md).

## Selecting this tier from a workflow (`runs-on`)

This tier is **not** ARC-managed: the broker polls the org API itself and
`sbatch`-es one ephemeral runner per queued job. The runner registers with
exactly four labels (`job-template.sh`: `config.sh --labels`):

```yaml
runs-on: [self-hosted, linux, x64, hpc]
```

**All four are mandatory — `runs-on: hpc` alone never starts a runner.** The
broker only submits a Slurm job when `{hpc, self-hosted, linux, x64}` is a
**subset** of the job's requested labels (`broker.py: queued_hpc_jobs()` →
`REQUIRED_LABELS.issubset(labels)`, compared lower-cased). A job asking only
`hpc` is never dispatched: it sits in "Waiting for a runner" until cancelled and
nothing fails anywhere — no error is logged cluster-side or on the SMS. Add `hpc`
explicitly for anything that must land here. Conversely, a fleet-less x64 job
(`[self-hosted, linux, x64]`) **can be picked up by an HPC runner that happens
to be online** (that selector is a subset of the HPC labels) — and, since
2026-11-18, it can also **start** one via the hybrid overflow below (run
older than `HYBRID_GRACE_SECONDS` in a repo matching `HYBRID_OVERFLOW_REPOS`).
If a job must never touch this tier, include an ARC fleet label
(`ebpro-org`, or `large`/`best-practices`, which the HPC runner does not
carry).

### Job shape (git == live ConfigMap `broker-config`, checked 2026-11-19)

| Knob | Value | Source |
|---|---|---|
| Partition | `cpu` (node11 only — the admin-provisioned GPU-less partition; the GPU-bearing partitions reject GPU-less jobs, 2026-11-19) | `SLURM_PARTITION` |
| Per-runner allocation | `--cpus-per-task=8`, `--mem=16G` | `SLURM_CPUS` / `SLURM_MEM` |
| Wall time | `--time=02:00:00` — the runner is killed at 2h (2026-11-17: up from 90 min, so a hybrid-placed 120-min render job is never stolen mid-run) | `SLURM_TIME` |
| Concurrency | `MAX_PARALLEL=4` live Slurm jobs; `PD` counts too (`JOB_LIVE_STATES`) | `broker.py` |
| Hybrid overflow | enabled (2026-11-18): grace `HYBRID_GRACE_SECONDS=600` s, sub-cap `HYBRID_MAX_PARALLEL=2` of the shared budget, repos `HYBRID_OVERFLOW_REPOS=notebook-[a-z0-9-]+` | `HYBRID_*` (see §Hybrid overflow) |
| Dispatch latency | org poll every `POLL_SECONDS=15` + `sbatch` + enroot start | `broker.py` |
| Placement | `--exclusive=user` (one runner per node for this user); `--exclude=node01` (TEMP: its `/scratch` is full) | `job-template.sh` |
| Runner identity | name `ebrunner-<SLURM_JOB_ID>`, `--ephemeral`, URL `https://github.com/ebpro` | `job-template.sh` |
| Runner image | `quarkus-ci-runner@sha256:c535a22d…` — enroot `.sqsh`, digest-keyed cache in NFS `$HOME/.cache/ebpro-runner` | `RUNNER_IMAGE` |

`--mem=16G` is a **hard cgroup ceiling**, not a scheduling reservation: the SMS
runs `SelectTypeParameters=CR_CORE` (memory is not a consumable TRES — job
`AllocTRES` carries no `mem`) with `ConstrainRAMSpace=yes`, so exceeding 16 Gi of
RSS OOM-kills the runner mid-job while the allocation itself never blocks other
groups.

### Hybrid overflow — ARC spill for fleet-less x64 runs (2026-11-18)

The fleet-less selector `[self-hosted, linux, x64]` is the shape of the
notebook render wave, but ARC's x64 capacity for it is 3 concurrent (org max
2 + large max 1), scale-to-zero, 2–4 min cold start — while a render burst
queues ~20. The broker is the spill tier for exactly those runs:

- **Two-pass dispatch, pure HPC first.** Pass 1 is byte-identical to the
  pre-2026-11-18 behaviour: label-superset match on
  `{hpc, self-hosted, linux, x64}`. Pass 2 (only when
  `HYBRID_OVERFLOW_ENABLED=true`) matches the EXACT set
  `{self-hosted, linux, x64}` — a run labelled `hpc` is never seen by pass 2,
  and a fleet-labelled run (`ebpro-org`/`large`/`best-practices`) can never
  overflow (its label set is not the exact set).
- **Grace.** The run's GitHub `created_at` must be at least
  `HYBRID_GRACE_SECONDS` (600) old before pass 2 dispatches — restart-proof
  (no memory state), and long enough for ARC scale-up (2–4 min cold start)
  to win first. Each arming is logged once: `hybrid_overflow_armed`.
- **Bounds.** Hybrid dispatch shares the `MAX_PARALLEL=4` Slurm budget
  (never additive) and is additionally capped at `HYBRID_MAX_PARALLEL=2`
  concurrent hybrid-origin runners (initial dispatch AND resubmit). Over the
  shared budget: `cap_reached` with `tier=hybrid`; over the sub-cap:
  `hybrid_cap_reached`. Both skip the run for this tick only — it retries
  next poll.
- **Scope.** `HYBRID_OVERFLOW_REPOS` (regex search on the repo full name,
  live value `notebook-[a-z0-9-]+`) restricts the overflow to the notebook
  render repos.
- **Kill-switch.** `HYBRID_OVERFLOW_ENABLED: "false"` in `broker-config` +
  recompute the `slurm-runner-broker/config` checksum annotation (the
  standard config-change lever) disarms the tier at the next pod start;
  `spec.replicas: 0` stops the broker entirely (step D).
- **Zero SMS-side change.** The `sbatch` argv and the `ebrunner-gate`
  contract are identical for hybrid and pure-HPC dispatch; only the broker's
  selection logic changed (`broker.py`, commit `d944f64`).
- **Broker JSON log events:** `broker_start` (echoes all four knobs),
  `job_dispatched` / `resubmitted` (carry `origin=hpc|hybrid`),
  `run_dispatched`, `cap_reached` (carries `tier`), plus hybrid-specific
  `hybrid_overflow_armed` and `hybrid_cap_reached`.

### What this tier does NOT provide (Phase 1 — documented in `job-template.sh`)

- **No Docker daemon.** No `container:` jobs, no `services:`, no dind, no
  `ACTIONS_RUNNER_CONTAINER_HOOKS` (the podman hook spike is Phase 2). Steps run
  directly inside the enroot container. Contrast: every ARC set except
  `ebpro-ai-review` ships a real `dind` sidecar.
- **No `actions/cache`** — the cache-service URL is not wired, so
  `actions/cache` save/restore cannot hit a backend here.
- **Nothing persists between jobs.** The workspace is node-local
  `/scratch/$USER/gha-slurm/work/<jobid>`, created lazily and shredded on exit,
  and `/scratch` is periodically wiped on every compute node. Upload artifacts
  you need to keep.
- **Toolchain = the pinned image build.** Since the 2026-12-30 re-pin (OPS-74)
  BOTH tiers share the same `quarkus-ci-runner` build (`c535a22d…`, runner
  2.339.0), so tool versions match between ARC and HPC. Historically this tier
  was pinned to `9873f7da…` (runner 2.337.0 — same GitHub-deprecated generation
  as the ARC tier's former `72ac7d9f…`: OPS-1 incident, runner exit 7). The
  pinned digest still governs the toolchain: a new `quarkus-ci-runner` build
  requires rebuilding the digest via the private build pipeline and pre-warming
  the `.sqsh` for the new digest (step B pre-warm) before the first job runs.
- **Batch log is the only pre-registration trail**: `sbatch --output` lands on
  NFS `$HOME/logs/ebrunner-<jobid>.out` on the SMS — check it first when a job
  dies before the runner shows up in the org runner list.

Vault leaf `secret/data/slurm/broker` was provisioned 2026-10-19 and updated
the same day: it now carries `ssh_private_key` / `ssh_public_key` / `sms_host`
(= `sms-ext.lis-lab.fr`) / `slurm_user` / `known_hosts` (ed25519 pin — see A2).
ESO policy `external-secrets` (`secret/data/*` read+list) already covers it —
verified, no Vault change needed for ESO reads.

The broker is **enabled** (`replicas: 1`): it boots and enters its poll loop
even when the runtime prerequisites below are incomplete — if the SMS side is
not ready (key or gate missing) the ssh attempts fail and the loop backs off
(30 s → 300 s, logged as `ssh_backoff`) and keeps retrying instead of
exiting. The **HPC smoke test will not succeed** until ALL of the following
hold:

1. **SMS gate + broker key installed** (step A): the forced command
   `$HOME/.local/bin/ebrunner-gate` exists on the SMS and the broker key is in
   SMS `authorized_keys`.
2. **Harbor/enroot credentials seeded in netrc format** at
   `$HOME/.config/enroot/.credentials` on the SMS (NFS-shared `$HOME` — step
   B). Enroot reads only `$ENROOT_CONFIG_PATH/.credentials` in netrc format —
   never the home-directory netrc file.
3. **Shared lz4 `.sqsh` cache prewarmed** for the pinned runner image digest
   (step B pre-warm — compute nodes lack the import capabilities).
4. **Broker image in lockstep with this repo**: the running
   `slurm-runner-broker:latest` image must contain the current `broker.py`
   (lazy registration-token endpoint + shell-quoted `sbatch` argv that never
   carries the token in argv).
5. **SMS gate version matches the broker's `sbatch` argv arity** (gate and
   broker must be deployed in lockstep; the gate's header comment documents
   its contract).

Brokered key (audit fingerprint):
`SHA256:LfCHXlnnJ8NqjyF0eg1/XJrr5z3eoZVNe4cSpo3wNv4` (ED25519)

---

## Step A — SMS side: install the gate, authorize the broker key, verify `known_hosts`

> **Connectivity (verified 2026-10-19):** the submit gateway is
> `sms-ext.lis-lab.fr` → `192.168.4.2` with TCP/22 **OPEN** from both the
> workstation and in-cluster (the previous cluster-internal gateway name is
> dead: cluster-side NXDOMAIN). Broker-pod egress SNATs to the k3s node
> uplink IPs (`10.2.248.31` amd64 / `10.2.248.247` arm64), so the key's
> `from=` allowlist is `10.2.248.0/24`. Do step A over your own human ssh
> session to the SMS.

### A1. Paste the hardened public key into your SMS authorized_keys

> **Ordering:** the line pins `command="$HOME/.local/bin/ebrunner-gate"` — until
> A3 installs the gate, broker-key sessions fail (missing forced command).
> That is intentional: the key is inert until both halves exist.

Run on SMS (any authorized access path):

```sh
mkdir -p ~/.ssh && chmod 700 ~/.ssh && touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys
echo 'restrict,from="10.2.248.0/24",no-pty,command="$HOME/.local/bin/ebrunner-gate" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKNORGDO6WO6brOnHO8geiseMqyf93WymLowzDHRq8Si slurm-runner-broker@ebpro' >> ~/.ssh/authorized_keys
```

Verify (once A3's gate is installed — this is one of the gate's allow-listed
commands; expect `/home/emmanuel.bruno`, no password):
`ssh -o BatchMode=yes emmanuel.bruno@localhost 'printf %s "$HOME"' && echo BROKER_KEY_OK`

### A2. Verify the `known_hosts` pin (ALREADY seeded in Vault — verify-only)

The host-key pin was written into the Vault leaf on 2026-10-19:
`sms-ext.lis-lab.fr ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINSgk2mAdOLBfQnjiabHLr1D65kPeMm52zc21uN+CYBc`
(host-key fingerprint `SHA256:hld4/x9bw43eb7bdc4oiz72pDykYBh/pzTFin7csaio`). The
hostname-form pin is deliberate: `broker.py` dials `SMS_HOST` with
`StrictHostKeyChecking=yes` + a dedicated `UserKnownHostsFile`, so ssh matches
the name it dialled. Nothing to write here — **verify only**:

```sh
# 1. key list (5 entries incl. known_hosts) + sms_host value
kubectl exec -i vault-0 -n vault -c vault \
  -- env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN="$VAULT_ROOT" \
  vault kv get -format=json secret/slurm/broker \
  | python3 -c "import json,sys; d=json.load(sys.stdin)['data']['data']; print(sorted(d)); print(d['sms_host'])"
# expect: ['known_hosts','slurm_user','sms_host','ssh_private_key','ssh_public_key'] + sms-ext.lis-lab.fr

# 2. pinned line prints the expected host-key fingerprint
kubectl exec -i vault-0 -n vault -c vault \
  -- env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN="$VAULT_ROOT" \
  vault kv get -field=known_hosts secret/slurm/broker \
  | ssh-keygen -l -f -
# expect: 256 SHA256:hld4/x9bw43eb7bdc4oiz72pDykYBh/pzTFin7csaio ... (ED25519)
```

(Optional independent re-check from any vantage that can reach
`sms-ext.lis-lab.fr:22`: `ssh-keyscan -T 10 sms-ext.lis-lab.fr` and compare the
ed25519 blob byte-for-byte. A mismatch is a **stop condition** — suspect a
man-on-the-side and confirm the key with the SMS admin before touching the pin.)

### A3. Install the `ebrunner-gate` forced command on the SMS

Copy `slurm-runner-broker/ebrunner-gate.sh` from this repo to the SMS and
install it as `$HOME/.local/bin/ebrunner-gate`, owned by the SMS account, mode
`0755`. No root is involved: the operator is not root on the SMS, so this is a
plain user install. Do it over your own human ssh session — the broker key
cannot do it (that is the point of the gate):

```sh
# from a machine with this checkout
scp slurm-runner-broker/ebrunner-gate.sh emmanuel.bruno@sms-ext.lis-lab.fr:/tmp/ebrunner-gate
ssh emmanuel.bruno@sms-ext.lis-lab.fr \
  'mkdir -p "$HOME/.local/bin" && install -m 755 /tmp/ebrunner-gate "$HOME/.local/bin/ebrunner-gate" && shred -u /tmp/ebrunner-gate'
```

The gate's header comment carries the security model + the exact
authorized_keys line template (must match A1). After A1+A3, run the A1 verify
line.

### Residual risk — the gate path is user-writable

A root-owned `/usr/local/bin` install would mean only root can change the
forced command. Because we have no root on the SMS, the gate lives in
`$HOME/.local/bin` — a path the account itself can write — so anyone who
obtains the operator's `emmanuel.bruno` account on the SMS can replace the
forced-command script and thereby obtain everything the gate authorizes
(`sbatch` on `cpu`, the `$HOME/.ebrunner-*.env` write/read shape, `squeue`,
`shred`), with the broker's own connections as the trigger. This is a
deliberate consequence of not having root, not an oversight. Accepted
compensating controls: the key is `restrict` + `from="10.2.248.0/24"` +
`no-pty`, and the key itself lives in a mode-`0700` `~/.ssh`. It strengthens
the case for the already-planned Cilium NetworkPolicy mitigation restricting
in-cluster/host access to the SMS: the broker's default-deny egress policy
[`cilium-networkpolicy.yaml`](cilium-networkpolicy.yaml) is the first tier of
that containment (it pins the only pod-side channel to
`sms-ext.lis-lab.fr:22`).

## Step B — SMS side: Harbor login for enroot + NFS cache/logs bootstrap

The compute nodes' `enroot import` authenticates against Harbor using
`$ENROOT_CONFIG_PATH/.credentials` in `$HOME` (NFS-shared — one seed covers all
nodes). Per the NVIDIA enroot docs, this file follows the **netrc file format**
("Credentials can be configured through the file `$ENROOT_CONFIG_PATH/.credentials`
following the netrc file format") — it is *not* a Docker `config.json` document
and enroot does *not* read the home-directory netrc file. The job template sets
`ENROOT_CONFIG_PATH="$HOME/.config/enroot"`, so the working runtime file is
`$HOME/.config/enroot/.credentials`. Credentials are the same robot account the
cluster already uses for node pulls (Secret `harbor-node-pull` in ns
`arc-runners`, whose `.dockerconfigjson` field holds a Docker `config.json`
document: base64 `user:password` under `auths["harbor.ebruno.fr"].auth`).
**Never print the extracted auth.**

```sh
kubectl get secret harbor-node-pull -n arc-runners -o jsonpath='{.data.\.dockerconfigjson}' \
  | base64 -d \
  | python3 -c 'import base64, json, sys; a=json.load(sys.stdin)["auths"]["harbor.ebruno.fr"]["auth"]; user,password=base64.b64decode(a).decode("utf-8").split(":", 1); sys.stdout.write("machine harbor.ebruno.fr\nlogin %s\npassword %s\n" % (user, password))' \
  | ssh emmanuel.bruno@sms-ext.lis-lab.fr 'umask 077; mkdir -p ~/.config/enroot && cat > ~/.config/enroot/.credentials && chmod 600 ~/.config/enroot/.credentials'
```

Verify-only — checks the netrc shape (counts) without printing any content;
expect `1` on all three lines:

```sh
ssh emmanuel.bruno@sms-ext.lis-lab.fr 'grep -c "^machine harbor.ebruno.fr$" ~/.config/enroot/.credentials; grep -c "^login " ~/.config/enroot/.credentials; grep -c "^password " ~/.config/enroot/.credentials'
```

One-time NFS bootstrap — `--output=$HOME/logs/ebrunner-%j.out` (broker-resolved
absolute path) is opened by `slurmd` **before** the batch script runs, and the
image cache + logs live in `$HOME` (NFS-shared `nfs-cluster-1:/HOME`, mounted
identically on every node), so ONE mkdir covers the whole cluster:

```sh
ssh emmanuel.bruno@sms-ext.lis-lab.fr \
  'srun -p cpu mkdir -p $HOME/.cache/ebpro-runner $HOME/logs'
```

### Pre-warm the shared image cache (required — compute nodes cannot import)

The SMS compute nodes **lack the enroot import file capabilities**
(`cap_sys_admin` on `enroot-aufs2ovlfs`), so an in-job `enroot import` on a
node fails. The broker job template detects this and **fails fast** with a
clear message instead of attempting an import — the shared cache
`$HOME/.cache/ebpro-runner` must therefore be **pre-built on the SMS gateway**
(which has the capabilities). One pre-warm per digest serves the whole cluster.

The pre-warm must use the **same** `ENROOT_SQUASH_OPTIONS` the nodes boot with
(`-comp lz4 -noD -exit-on-error`): the `.sqsh` must be **lz4-compressed, not
lzo**, for the direct `enroot start` node boot path.

Run on SMS (as `emmanuel.bruno`):

```sh
export ENROOT_CONFIG_PATH="$HOME/.config/enroot"
export ENROOT_TEMP_PATH=/var/tmp/enroot-$USER
export ENROOT_DATA_PATH=/var/tmp/enroot-$USER
export ENROOT_RUNTIME_PATH=/var/tmp/enroot-$USER/run
export ENROOT_SQUASH_OPTIONS='-comp lz4 -noD -exit-on-error'

IMG="harbor.ebruno.fr/quarkus-microservices/quarkus-ci-runner@sha256:c535a22d855a764780b815e02f849c8d635ceda82d155af935ed993b6cdbde42"
SQSH="$HOME/.cache/ebpro-runner/docker-sha256-c535a22d855a764780b815e02f849c8d635ceda82d155af935ed993b6cdbde42.sqsh"
TMP_SQSH="${SQSH%/*}/.tmp.$(hostname)-$$"
mkdir -p "$(dirname "$SQSH")" "$ENROOT_TEMP_PATH" "$ENROOT_DATA_PATH" "$ENROOT_RUNTIME_PATH"
enroot import -o "$TMP_SQSH" "docker://$IMG"
mv -f "$TMP_SQSH" "$SQSH"
```

> **Multi-node & wiped-scratch semantics:** the first job to see a new image
> digest imports once into the NFS `$HOME/.cache/ebpro-runner` cache and every
> node reuses it (wipe-surviving; concurrent cross-node imports are
> safe — atomic NFS rename of byte-identical files). Per-job work dirs stay on
> node-local `/scratch`, lazily re-created in-job after any wipe; job logs
> persist under `$HOME/logs`. Jobs opportunistically GC `.tmp.*` import orphans
> older than 4 h in the shared NFS cache (fresh in-progress imports on any node
> are never touched).

## Step C — Build the broker image (Gitea repo)

1. Create Gitea repo `bruno/slurm-runner-broker`; copy the scaffold directory
   [`slurm-runner-broker/`](../../slurm-runner-broker/) **as-is** (broker.py,
   job-template.sh, Dockerfile, .woodpecker.yaml, README.md) and push to `main`.
2. Repo secrets (Woodpecker): `HARBOR_USERNAME` = `robot$library+backstage`,
   `HARBOR_PASSWORD` = robot token from Vault `secret/data/harbor/backstage`
   (same pattern as `bruno/link-shortener`).
3. Pipeline pushes `harbor.ebruno.fr/library/slurm-runner-broker:latest`
   (`library` is a **public** Harbor project — no pull secret anywhere).
4. Confirm: `kubectl run srb-pull-test --image=harbor.ebruno.fr/library/slurm-runner-broker:latest --restart=Never -n default -- true` then
   delete the pod — or simply watch the broker pod come up in step D/E (image
   pull errors surface as `ErrImagePull`).

## Step D — Enabling / disabling the broker (git-only)

The broker is currently **enabled** (`spec.replicas: 1`). To take the tier
offline or bring it back, edit `spec.replicas` in `deployment.yaml` in this
directory (1 = live, 0 = inert) and push a signed commit. ArgoCD reconciles
the chain (`gitops-platform` → `kubernetes-manifests` AppSet → app
`slurm-runner-broker`). If not picked up within ~2 min, nudge the chain per
repo rules:
`kubectl annotate application gitops-platform -n argocd argocd.argoproj.io/refresh=hard --overwrite`

Smoke the wiring before/after the flip:

```sh
kubectl get externalsecret -n slurm-runner-broker            # both Synced
kubectl get secret slurm-broker-ssh slurm-broker-github -n slurm-runner-broker
kubectl logs deploy/slurm-runner-broker -n slurm-runner-broker | head -5
# expect boot line "broker starting" with config echo; a hard-fail on the
# known_hosts file => Vault leaf pin missing (A2) or ESO not Synced yet.
```

## Step E — Smoke test the tier

Push to any repo in `ebpro`:

```yaml
# .github/workflows/hpc-smoke.yaml
name: hpc-smoke
on: workflow_dispatch
jobs:
  hello:
    runs-on: [self-hosted, linux, hpc, x64]
    steps:
      - run: |
          whoami; hostname; scontrol show config | head -5
          nproc; free -g | head -2
```

Expected chain (broker log, JSON lines): `queued run detected` →
`runner registration token minted` → `sbatch dispatched` (job id + env-file
path) → `squeue` poll `R` → GitHub shows runner `ebrunner-<jobid>` online →
job passes → runner `Offline`→ deleted (ephemeral self-deregister), Slurm job
`COMPLETED`, env-file shredded (`ls ~/.ebrunner-*.env` empty).

Failure triage: `sacct -j <id> -X -o jobid,state,exitcode,workdir` +
`cat $HOME/logs/ebrunner-<id>.out` (NFS-shared — readable from the SMS too).

## Step F — Phase-1 limitations / future work

* **No** `container:` jobs, `services:`, dind, container hooks, `actions/cache`.
* Submissions run as your `emmanuel.bruno` Slurm account (usage/accounting
  mixed with interactive work). Phase-2: dedicated `ghaci` account — then
  update Vault `slurm_user` + ConfigMap `SLURM_USER`, no image change.
* Registration tokens are 1 h GitHub-issued, single-use per runner boot,
  shredded at job end. Phase-2: JIT tokens + rotation hardening.
* Broker state is in-memory: a restart may re-dispatch a still-queued run once;
  the duplicate ephemeral runner self-exits and the zombie sweeper deletes its
  registration after >10 min offline (`squeue` reconciliation guards deletion
  of live ones).
* `/scratch` is node-local and periodically wiped: it holds ONLY per-job work
  dirs + the node-local import lock (lazily re-created in-job). The enroot
  image cache is cluster-wide in NFS `$HOME/.cache/ebpro-runner` — one import
  per digest for the whole cluster, no per-node seeding needed on new nodes.
* SMS must keep allowing ssh/22 from `10.2.248.0/24` to `sms-ext.lis-lab.fr`
  (step A banner); the key's `from=` option pins the same source range.
* Key rotation: re-run the Vault provisioning pattern
  `vault kv patch secret/slurm/broker ssh_private_key=... ssh_public_key=...`
  (never in git), replace the authorized_keys line from A1, restart the broker.
