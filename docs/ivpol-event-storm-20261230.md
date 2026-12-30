# OPS-79 — IVPOL event storm + status-conflict loop: investigation evidence (2026-12-30)

Investigator: `orchestration/lead` (session `ses_1652d794d7e291add6936a`), read-only cluster
lane. All commands below were run 2026-12-30 ~14:50–15:10 UTC from the admin host with
`--request-timeout` caps. No cluster mutation was performed (golden rule respected).

## Verdict (classification)

Both symptoms reported in OPS-79 are **kyverno-side** (Kyverno v1.18.2 runtime behaviour),
with one **out-of-band artifact** as a contributing factor. Neither is ArgoCD-side nor
reconciler-side:

1. **The ~68k truncated `PolicyViolation` events** (`policy verify-arc-runner-images/ : `,
   empty message) are emitted by Kyverno's own **scan scheduler** (`reportingComponent:
   kyverno-scan`, `reportingInstance: kyverno-scan-kyverno-reports-controller-*`) with
   `action: "Resource Passed"` — they are **pass notifications, not violations**, with a
   broken/empty message template. They fire cluster-wide (40 namespaces) despite the policy's
   `matchConstraints.namespaceSelector` pinning `arc-runners`, and their volume explodes on
   kyverno container restarts (rescan sweeps). Upstream-bug candidate; functionally harmless.
2. **The `the object has been modified` conflict loop** is on **`verify-qms-images`** — NOT on
   `verify-arc-runner-images` as the ticket assumed (misattribution corrected). That policy was
   applied **out-of-band via `kubectl` at 2026-12-30T10:40:19Z and has never existed in this
   git repo**. Its status is rewritten continuously (resourceVersion churns ~50 RV/s while the
   status payload stays byte-identical), and the 3 admission-controller status-controller
   workers (id=0/1/2) conflict against each other at ~6 conflicts/min. Audit-only +
   failurePolicy=Ignore ⇒ log/CPU noise, no functional blockage.
3. **`verify-arc-runner-images` itself is clean**: live spec == git HEAD (`kubectl diff` exit 0),
   namespaceSelector intact, `validationActions: [Audit]`, ArgoCD app `kyverno` Synced/Healthy.

## Timeline (all UTC, 2026-12-30 unless noted)

| Time | Event | Source |
|---|---|---|
| 10:40:19 | `verify-qms-images` IVPOL created via `kubectl` client-side apply (manager `kubectl-client-side-apply`; never in git) | managedFields, E1 |
| ~04:45:30 | earliest empty-message `PolicyViolation` event (ticket anchor was 05:05:23) | E3 |
| 05:00–05:59 | 660 empty events (initial trickle) | E3 |
| 12:37–14:53 | OPS-75/OPS-77 commit churn on `verify-arc-runner-images` (Enforce→Deny→Audit revert→re-pin) — separate, already-closed story | E6 |
| 13:54:50 | `argocd-controller` last Apply of `verify-arc-runner-images` spec (OPS-77 re-pin) | managedFields |
| 14:14–14:51 | kyverno containers restart in place (admission ×3, background ×7, reports ×9; last terminations 14:51:40, exit 0 "Completed") | E4 |
| 14:00–14:59 | **60,950** empty-message events (burst = post-restart rescan sweep) | E3 |
| 15:00–15:05 | 6,749 more empty events; conflict loop still active at ~6/min | E3, E5 |

## Evidence

### E1 — `verify-qms-images` is out-of-band (never in git)

```
$ kubectl get imagevalidatingpolicy verify-qms-images -o json --show-managed-fields
creationTimestamp: 2026-12-30T10:40:19Z  generation: 1
manager=kubectl-client-side-apply op=Update time=2026-12-30T10:40:19Z subresource=''
manager=kyverno                op=Update time=2026-12-30T15:01:42Z subresource='status'

$ git log --all --oneline -S 'verify-qms-images'   # (this repo, all branches)
# (empty — the string never appears in any commit)
```

Spec: Audit, **no namespaceSelector (cluster-wide)**, glob
`harbor.ebruno.fr/quarkus-microservices/ms-*`, large `status.autogen` block (kinds:
`cronjobs`, `defaults`).

### E2 — conflict loop targets `verify-qms-images`, continuously

```
$ kubectl logs -n kyverno deploy/kyverno-admission-controller --tail=300   # window 15:02:20→15:07:28 (5m08)
31 lines matching 'object has been modified'   # ≈ 6/min, ongoing

ERR github.com/kyverno/kyverno/pkg/utils/controller/run.go:84 > Failed to process request
error="Operation cannot be fulfilled on imagevalidatingpolicies.policies.kyverno.io
\"verify-qms-images\": the object has been modified; please apply your changes to the
latest version and try again" id=1 logger=status-controller/worker
obj=ImageValidatingPolicy/verify-qms-images
```

Only `verify-qms-images` appears in conflict logs (grep over last 5000 lines: 3 hits, all
qms; zero for `verify-arc-runner-images`). background-controller and reports-controller logs:
0 conflict lines.

### E3 — event-stream census (core/v1 + events.k8s.io, reason=PolicyViolation)

```
$ kubectl get --raw '/api/v1/events?fieldSelector=reason=PolicyViolation'
total=137,860   empty/truncated=68,369   full-message=69,491
namespaces: 40 (default 69k, plane 10k, argocd 7.8k, harbor 5.4k, kube-system 4.5k, ...)
empty-bucket onset: earliest 2026-12-30T04:45:30.174318Z, latest 15:05:53 (ongoing)
empty by hour: 04h→10, 05h→660, [06h–13h→0], 14h→60,950, 15h→6,749
empty actions: {'Resource Passed': 68,369}   # 100% pass, 0% fail
full onset earliest: 2026-10-14T02:37:14Z    # legit evaluations predate the incident
```

Sample empty event (verbatim):

```json
{
 "reason": "PolicyViolation", "type": "Warning",
 "message": "policy verify-arc-runner-images/ : ",
 "action": "Resource Passed",
 "eventTime": "2026-12-30T04:50:30.447207Z",
 "reportingComponent": "kyverno-scan",
 "reportingInstance": "kyverno-scan-kyverno-reports-controller-75bd7f5fd7-hkgws",
 "involvedObject": {"kind": "Pod", "namespace": "kube-system",
                    "name": "apicurio-db-backup-29976530-97wpk", "apiVersion": "v1"}
}
```

A second truncated shape exists in the same bucket: `Job keycloak/keycloak-reconciler-…: `,
`ReplicaSet cert-manager/…: ` — same emitter, same `Resource Passed` action. The message
template renders `<policy>/<rule> : <message>` with rule and message **empty**.

Legit (full-message) events confirm real evaluations still work, e.g.:
`policy verify-qms-images/verify-qms-images fail: qms tenant image must carry a valid cosign
keyless signature…` ×197, `policy arc-runner-toleration/… fail: …` ×126, and transient
`policy verify-arc-runner-images/verify-arc-runner-images fail: policy not evaluated` events
in `arc-runners` dated 14:16–14:26 (inside the restart window; consistent with the already-
reverted OPS-75 churn, not an independent defect).

### E4 — kyverno restarts correlate with the burst

```
$ kubectl get pod -n kyverno <pods> -o jsonpath='restartCount/lastState'
kyverno-admission-controller-…:  restartCount=3 lastState.terminated.finishedAt=14:51:40Z exitCode=0 reason=Completed
kyverno-background-controller-…: restartCount=7 lastState.terminated.finishedAt=14:51:40Z exitCode=0 reason=Completed
kyverno-reports-controller-…:    restartCount=9 lastState.terminated.finishedAt=14:51:40Z exitCode=0 reason=Completed
```

Live images: `reg.kyverno.io/kyverno/*:v1.18.2` (chart 3.8.2, ArgoCD app `kyverno`
Synced/Healthy, last sync operation 08:22:58Z Succeeded — the 14:1x–14:5x restarts were
**not** an ArgoCD sync).

### E5 — `verify-qms-images` status hot-loop (RV churn, stable payload)

```
$ for i in 1..6: kubectl get imagevalidatingpolicy verify-qms-images -o json   # 4s apart
rv: 169582400 → 169582918 (10 s apart, ≈50 RV/s)   status sha256[:12]=e954956d330f (STABLE across all samples)
$ control: verify-arc-runner-images rv 168959375 → 168959375 (10 s apart, ZERO churn)
```

The object is rewritten continuously with byte-identical status content; each rewrite invalidates
the other workers' cached resourceVersion ⇒ the E2 conflict loop is self-sustaining.

### E6 — `verify-arc-runner-images` is clean (no drift, no rogue writer)

```
$ kubectl diff -f kubernetes/arc/kyverno-runner-image-verify.yaml   → exit 0 (no diff)
live spec.matchConstraints.namespaceSelector = {"matchLabels":{"kubernetes.io/metadata.name":"arc-runners"}}
live spec.validationActions = ["Audit"];  kubectl diff clean vs HEAD (c5090d7)
managedFields: argocd-controller Apply on spec @13:54:50Z + kyverno Update on STATUS SUBRESOURCE ONLY
@2026-12-29T21:57:40Z  → the "two writers" pattern is the standard spec/status split, not a rogue writer.
```

Note: the IVPOL "two writers in managedFields" observation in the ticket is the normal
Kubernetes controller pattern (spec owner ≠ status subresource owner), present on every
policy; it is not itself an anomaly.

## Classification

| Symptom | Side | Root cause |
|---|---|---|
| 68k truncated `PolicyViolation` events | **kyverno-side** | Kyverno 1.18.2 scan scheduler (`kyverno-scan` in reports-controller) emits `Resource Passed` events with an empty message template, cluster-wide, ignoring the policy's namespaceSelector for event emission; volume amplified by container restarts (rescan sweeps). Upstream-bug candidate. |
| `object has been modified` loop | **kyverno-side** + out-of-band artifact | Continuous no-op status rewrites of `verify-qms-images` (itself created outside GitOps at 10:40:19Z) × 3 status-controller replicas ⇒ self-sustaining optimistic-concurrency conflict loop. |
| ArgoCD / reconciler | **not implicated** | app `kyverno` Synced/Healthy; `kubectl diff` clean; no drift; keycloak-reconciler unrelated to this object class. |

## Recommendations

1. **No git change is required to stop the harm** — both symptoms are non-blocking (events are
   `Resource Passed`; the policy is Audit + failurePolicy Ignore). Do NOT "fix" by editing
   `verify-arc-runner-images` (it is correct in git).
2. **`verify-qms-images` ownership** (action, human): identify who applied it at 10:40:19Z
   (likely a QMS-side session — the glob targets `quarkus-microservices/ms-*`). Either bring it
   under GitOps (proper repo + ArgoCD app) or delete it if orphaned. While it stays out-of-band,
   the conflict loop persists. Owner decision needed before deletion (it currently produces real
   audit signal: 197 genuine signature-failure events).
3. **Upstream bug** (optional, human-gated): file against kyverno/kyverno 1.18.2 with E3
   evidence (scan-scheduler empty-template `Resource Passed` events + namespaceSelector not
   honoured for emission + restart-amplified burst). Candidate mitigations to evaluate there:
   kyverno upgrade, or event-TTL/reduction config — not verified in this investigation.
4. **Event-store hygiene** (optional): 137k PolicyViolation events are retained cluster-wide
   (oldest 2026-10-14); if etcd/event pressure matters, review the API-server event TTL —
   out of OPS-79 scope, noted only.
5. **Ticket correction**: OPS-79's premise attributed the conflict loop to
   `verify-arc-runner-images`; evidence E2/E5 shows it is `verify-qms-images`. The
   `verify-arc-runner-images` half of the ticket (truncated events) is real but is a pass-event
   template bug, not a violation storm.

## Limitations (self-flagged)

- The 04:45–05:05Z onset trigger could not be pinned: kube-apiserver event TTL has already
  expired the 04:4x–05:0x window events (only aggregated counts survive via eventTime), and
  kyverno pod logs from that window are rotated away by the 14:1x–14:5x restarts. The
  restart↔burst correlation (E3↔E4) is measured for the 14h burst; the 04:45 initial onset
  trigger is unproven.
- Conflict-rate measurement is a 5-minute sample (31 conflicts / 5m08s); the ticket's
  "since 06:12:15Z" start could not be independently re-verified from surviving logs.
- Whether kyverno-scan ignoring namespaceSelector is a known/fixed upstream issue was not
  verified against kyverno upstream at the time of writing (see follow-up).
