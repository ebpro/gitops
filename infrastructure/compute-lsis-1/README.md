# compute-lsis-1 host tooling

GitOps-tracked copy of the `lima-k3s-agent` VM config (`lima.yaml`) running on
`compute-lsis-1` (Mac Studio, arm64 k3s worker). The live copy lives at
`~/.lima/k3s-agent/lima.yaml` on that host; the `provision:` scripts run at
instance start.

## Repair history — 2026-10-21

The live file had a duplicate `provision:` key (YAML last-wins silently broke
all `limactl` commands on the instance) and was missing the `nfs-common` seed,
which caused a 4-day `nfs-client` FailedMount on the arm64 node. Fixed by
merging the duplicate provision blocks and adding the `nfs-common` install
script (both are reflected in the tracked `lima.yaml` here).

## Change procedure

Edit `lima.yaml` here, commit, then scp to the Mac over `~/.lima/k3s-agent/`.
One-off package ops go through `limactl shell k3s-agent`.

## Embeddings endpoint probe (OPS-113)

`probe-embeddings.sh` probes the OpenAI-compatible `/v1/embeddings` endpoint
consumed by the knowledge-base sync (historically `compute-lsis-1:8003`
bge-m3, then `:1234` LM Studio nomic-embed-text-v1.5 — both measured down
2027-01-01; no service definition for either lives in any repo, the owner
process runs on this host outside GitOps). The script reports HTTP status +
model ids + MEASURED vector length/L2 norm only — never the vector, never
the bearer key (`EMBEDDINGS_API_KEY` env, populated from gopass at the call
site). Portable bash+curl+python3: runs from the session host and inside a
pod (`kubectl cp` + `kubectl exec`) for the k3s-side leg.
