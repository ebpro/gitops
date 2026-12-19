# ouranos-tunnel — RETIRED (canonical home: dotfiles)

This directory held the original OPS-24 implementation of the ouranos SSH
tunnel (dynamic SLURM node resolution). **Retired 2026-12-19 by OPS-43** after
the port to the dotfiles repo merged — host-level tooling now lives there, not
here.

## Canonical home

https://github.com/ebpro/dotfiles

- `infra/compute-lsis-2/` — `INSTALL.md`, `qwen-tunnel.sh`,
  `autossh-tunnel-drop-in.conf`
- `tests/qwen-tunnel-tests.sh`
- `docs/RUNBOOKS.md` §H — "autossh-tunnel — dynamic SLURM node resolver"

Port history: dotfiles PR #73, merged 2026-12-19T15:18:37Z; follow-up fix
PR #74, open at filing time.

## History

The OPS-24 implementation lived in this directory until 2026-12-19. The
deleted files (`install.sh`, `ouranos-tunnel-run.sh`, `resolve-ouranos-node.sh`,
`autossh-tunnel.service`) remain recoverable from the git history of this repo.

## Live host state — compute-lsis-2

compute-lsis-2 **keeps running the previously installed copy** until the
dotfiles install is performed — the old install lives under
`/usr/local/libexec/ouranos-tunnel/` + `/etc/systemd/system/autossh-tunnel.service`.
The dotfiles install (per `infra/compute-lsis-2/INSTALL.md`) is **human-gated**.
After that install succeeds, the old libexec copies can be removed manually —
a separate host step, **not part of this PR**.