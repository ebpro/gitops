# ouranos-tunnel — dynamic SLURM node resolution (OPS-24)

Keeps the `compute-lsis-2 → SMS → ouranos vLLM` SSH tunnel (`127.0.0.1:8001`)
pointing at whatever node the SLURM job `qwen-vllm` currently runs on, so the
litellm route `qwen4-35b-a3b` (static `localhost:8001` backend in
`kubernetes/llm-gateway/configmap.yaml`) survives job migrations without
manual intervention.

## Problem (evidence 2026-12-17, OPS-24)

- `/etc/systemd/system/autossh-tunnel.service` on compute-lsis-2 hardcoded the
  node (`-L 8001:node09.lis-lab.fr:8000`). It pointed at `node07` since Dec 10
  → the litellm route was dead (connection reset) for ~7 days until a manual
  hotfix to `node09` (job 57268). Hardcoded = breaks again on the next
  migration (job 57268 ends Dec 24 16:46).
- The Mac pm2 watchdog (`~/.dotfiles` `dot_local/bin/executable_ouranos-tunnel`)
  resolves via `squeue --name=qwen38-27b-vllm` — a stale job name (current:
  `qwen-vllm`) → can never resolve. Fixed in the dotfiles repo (separate
  one-line change, branch `agent/OPS-24` there).
- Measured constraint: **compute-lsis-2 has no `squeue`/`sbatch`** — the
  resolver must query the SMS over ssh (same pattern as the Mac watchdog).

## Design

`autossh-tunnel.service` (same unit name — drop-in replacement) now runs
`ouranos-tunnel-run.sh`, the **"autossh loop with re-resolution"** option from
the OPS-24 Fix scope:

1. **Resolve** — `resolve-ouranos-node.sh` runs the contract query over ssh:
   `squeue --name=qwen-vllm -t R -o %N --noheader | head -1` (`-t R` = RUNNING
   only; a PENDING job has no node, and a stale target is the exact bug being
   closed). Prints the node on stdout, exits 3 on failure; diagnostics on
   stderr, so it is pipeline-safe.
2. **Tunnel** — `autossh -M 0 -N -L 8001:<node>.lis-lab.fr:8000
   emmanuel.bruno@sms.lis-lab.fr` as a child process (same ssh options as the
   old unit: `ServerAliveInterval=30`, `ServerAliveCountMax=3`,
   `ExitOnForwardFailure=yes`, `AUTOSSH_GATETIME=0`).
3. **Watch loop** (every 20 s):
   - **Health**: `curl http://127.0.0.1:8001/v1/models` — vLLM answers **401**
     to a keyless probe (200 when auth is off); both prove a LIVE vLLM at the
     far end. **No API key ever touches this host** — the key lives only in the
     litellm gateway (Vault → ESO → Secret).
   - **Migration watch**: re-resolve every cycle; if the node CHANGED while
     healthy → rebuild the tunnel. Detection latency ≤ 20 s + ssh timeout
     (25 s) = **~45 s worst case < 60 s acceptance**.
   - **Repair**: unhealthy `FAIL_THRESHOLD` (2) times in a row → re-resolve +
     rebuild (covers dead child, dead forward, stale node).
   - **Cool-down**: resolution failure (job PENDING / SMS down) → cool off 3
     cycles, then retry. A healthy tunnel is never killed on a resolver blip.
4. **State**: the resolved node is cached in `~/.cache/ouranos-tunnel/node`
   (observability only; the loop is stateless).

Files:

| File | Role |
|---|---|
| `resolve-ouranos-node.sh` | resolver (contract query over ssh); testable standalone |
| `ouranos-tunnel-run.sh` | watchdog wrapper = unit `ExecStart` |
| `autossh-tunnel.service` | new unit (replaces the hardcoded-node one) |
| `install.sh` | idempotent host installer (`--dry-run` supported; needs root) |

## Install (HITL — sudo required)

`bruno` has no passwordless sudo on compute-lsis-2 (OPS-24 contract), and the
agent sandbox blocks sudo entirely — a **human** runs this from their own
terminal on compute-lsis-2:

```sh
cd /mnt/hdd/home/bruno/gitops
infrastructure/ouranos-tunnel/install.sh --dry-run   # preview (no root needed)
sudo infrastructure/ouranos-tunnel/install.sh        # real install
```

Install steps: pre-flight resolver check + autossh-binary check (both
warning-only) → timestamped backup of the old unit → scripts to
`/usr/local/libexec/ouranos-tunnel/` → unit to
`/etc/systemd/system/autossh-tunnel.service` → `daemon-reload` → `enable` →
`restart` (brief `:8001` blip — the old autossh is replaced) → post-checks:
poll up to ~45 s (`OURANOS_POST_CHECK_WAIT`) for unit active + probe 401/200 —
the resolver alone can take 25 s on a slow SMS day, so a single early probe
would be a false-negative gate. On post-check failure the ERROR line prints
the exact rollback command (with the concrete backup filename).

## Validation

Pre-install (all read-only or test-port, run by the agent):

```sh
bash -n infrastructure/ouranos-tunnel/*.sh                      # syntax
infrastructure/ouranos-tunnel/resolve-ouranos-node.sh           # -> node09 (job 57268)
# test-port harness (real resolver + real autossh, port 18001, state in /tmp):
OURANOS_LOCAL_PORT=18001 OURANOS_STATE_DIR=/tmp/opencode/ouranos-tunnel-test \
  infrastructure/ouranos-tunnel/ouranos-tunnel-run.sh &         # then:
curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18001/v1/models   # -> 401
# unit syntax:
sed 's#/usr/local/libexec/ouranos-tunnel#/PATH/TO/infrastructure/ouranos-tunnel#' \
  infrastructure/ouranos-tunnel/autossh-tunnel.service > /tmp/opencode/unit.check
systemd-analyze verify /tmp/opencode/unit.check
```

Post-install acceptance (OPS-24):

1. `systemctl status autossh-tunnel.service` → active; journal shows
   `resolved node09 at startup`.
2. `curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8001/v1/models` → 401.
3. litellm smoke `qwen4-35b-a3b` green (gateway `10.2.248.31:4000`, master key
   from Vault/gopass — never printed).
4. **Migration auto-follow**: proven by a controlled resubmit in a maintenance
   window (the acceptance criterion's own sanction): after the job moves,
   journal must show `MIGRATED node09 -> nodeNN — rebuilding tunnel` within
   ~60 s and the litellm smoke must stay green with zero manual intervention.

## Rollback

`install.sh` prints the ready-to-paste rollback command on post-check failure
(it knows the concrete backup filename). Manual recipe:

```sh
sudo cp /etc/systemd/system/autossh-tunnel.service.bak-<ts> \
        /etc/systemd/system/autossh-tunnel.service
sudo systemctl daemon-reload && sudo systemctl restart autossh-tunnel.service
```

(The backup restores the hardcoded-node unit — remember to re-point its `-L`
target manually; that is the pre-OPS-24 behaviour.)

## Scope boundaries

- **litellm ConfigMap v2** (replace dead `qwen3.8-flash-next`, add `/v1` to
  lismodel1, cross-host fallbacks) is a **separate gitops PR** per the OPS-24
  "Related" section — not touched here. ArgoCD selfHeal forbids direct apply
  of `kubernetes/llm-gateway/`.
- **Mac side**: the job-name fix (`qwen38-27b-vllm` → `qwen-vllm`) lands in
  `ebpro/dotfiles` (branch `agent/OPS-24` there). Long-term **pm2-vs-manual**
  decision stays with the human; note the watchdog already implements
  reap-before-start (it pkills stale `ssh -N.*-L 8001:` children), so a pm2
  restart does not orphan the manual tunnel — recommendation: keep pm2.
