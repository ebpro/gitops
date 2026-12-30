# Matrix CI notifications — plumbing (OPS-69)

Record of the CI → Matrix notification plumbing: who the bot is, where the
token lives, the Teaching room id, and the GitHub org-level names the TCH
notification workflows (teaching repo) consume. The notification workflows
themselves are owned by the companion TCH ticket — this doc and the probe
workflow are plumbing reference only.

## Homeserver & bot

- Homeserver: `https://matrix.famillebruno.net:8443` — tiers Synapse at the
  family home, NOT ours. The org Synapse was decommissioned 2026-12-04 (see
  `docs/matrix-decommission.md`).
- Bot: `@ebpro-k3s-alerts:famillebruno.net` (device `RPBQSGMKVF`) — the same
  bot the alertmanager famille webhook uses
  (`kubernetes/alertmanager/alertmanager-config/alertmanager-webhook-famille.yaml`).
  Reused, not re-created (OPS-69 constraint: no new bot account).

## Teaching room

- Room id: `!-Hy58GzcqZILLw4Dy-YfbB9XlHH0U3eFqrOxpf0bbco` (name `Teaching`,
  created by a human 2026-12-24).
- The bot was invited by a human 2026-12-24 and joined 2026-12-26 via
  `POST /_matrix/client/v3/join/<room-id>` (CS API v3 join shape — the
  `/rooms/{roomId}/join` form does not exist on Synapse; same pattern as the
  famille webhook's boot-time join loop).

## Token sourcing

- Source of truth: Vault `secret/data/matrix/famille-bot`, key
  `familleAccessToken` (read-only for OPS-69; no rotation needed).
- In-cluster mirror: k8s secret `alertmanager-matrix-famille-token`
  (ns `kube-prometheus`, ESO-managed) — same value; fingerprint sha12
  `3b0314e9e95a`, len 54 (Vault == mirror, verified 2026-12-26).
- CI consumption: GitHub org secret `MATRIX_FAMILLE_TOKEN` (org `ebpro`,
  visibility `all`, set 2026-12-26). The value was piped from Vault straight
  into `gh secret set` stdin — never printed, never committed, never argv'd.
- Standing rule: the token never appears in git, logs, or reports; proofs use
  sha12/length/booleans only.

## Org-level names for TCH workflows

| Name | Type | Value / source |
|---|---|---|
| `MATRIX_FAMILLE_TOKEN` | org secret | famille bot access token (Vault `secret/data/matrix/famille-bot`) |
| `MATRIX_TEACHING_ROOM_ID` | org variable | `!-Hy58GzcqZILLw4Dy-YfbB9XlHH0U3eFqrOxpf0bbco` |

Consume in a workflow as `${{ secrets.MATRIX_FAMILLE_TOKEN }}` and
`${{ vars.MATRIX_TEACHING_ROOM_ID }}`.

**Visibility trap (measured 2026-12-30)**: `ebpro/gitops` (and the teaching
repo, if public) — org-level secrets/variables with visibility `private` are
**silently empty** in PUBLIC repos; they resolve to `""` with no error. Both
names above must be visibility `all` (verified: secret fixed 2026-12-26,
variable re-created 2026-12-30 after the first probe run failed on an empty
room id). Check with
`gh api orgs/ebpro/actions/variables/MATRIX_TEACHING_ROOM_ID --jq .visibility`
(and `.../secrets/...` for the secret) before blaming a workflow.

## Runner reachability proof (OPS-69)

`.github/workflows/matrix-reachability-probe.yaml` — workflow_dispatch only
(never push/PR, it would spam the room). Two steps on an x64 ARC runner:

1. `GET /_matrix/client/versions` must return HTTP 200 (egress proof).
2. `PUT /_matrix/client/v3/rooms/<enc>/send/m.room.message/<txn>` with
   `Authorization: Bearer $MATRIX_FAMILLE_TOKEN` — HTTP 200 + `event_id`
   proves runner → homeserver egress AND bot write access to the Teaching
   room. **PUT, not POST** (CS API send shape; POST → 405, measured
   2026-12-30).

TCH notification steps should replicate step 2's shape: percent-encode `!`
(→ `%21`) in the room id, unique txn id per message, token only via the org
secret env, never echoed.

**Proof 2026-12-30**: run 52734307493 (branch `agent/OPS-69`, temporary
carrier) — step 1 HTTP 200, step 2 PUT HTTP 200, event
`$j0R8FS1lbpW5uB2psOEpU6ZXzSb_bPIxOAYus289y9U` verified present in the
Teaching room window (sender `@ebpro-k3s-alerts:famillebruno.net`,
`m.room.message`/`m.text`, body prefix `OPS-69 reachability probe`).

## Out of scope

The publication notification workflows (lectures, notebooks, homepage,
catalogue) are the companion TCH ticket's deliverable. No alertmanager
famille webhook route change was made (OPS-69 anti-goal).
