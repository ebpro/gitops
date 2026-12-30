# OPS-79 — IVPOL event storm + status-conflict loop: investigation evidence (2026-12-30)

Investigator: `orchestration/lead` (session `ses_1652d794d7e291add6936a`), read-only cluster
lane. All commands below were run 2026-12-30 ~14:50–15:35 UTC from the admin host with
`--request-timeout` caps. No cluster mutation was performed (golden rule respected).

Revision 3 (second independent review): closes the residual findings — the Timeline restart
row no longer asserts the retracted "~14:14" onset (measured floor is 14:51:47Z), conflict
window B is stated as a count over the retained-log span (no per-minute denominator is
preserved for it), and the per-minute histogram is reconciled against its own snapshot
header: the earlier "14h–60,950" figure was WRONG and is retracted (correct ~15:13Z-snapshot
figures: 14h–53,572, 15:00–15:13–15,583, early–670; sum = 69,825 = that snapshot's empty
count exactly). Revision 2 had addressed all first-review findings; revision 3 changes are
arithmetic/wording only — no verdict, classification, or substantive claim changed.

Post-synthesis addendum (same branch): the live failurePolicy/validationActions measurement now quoted in
E1/E6 closes the single evidence gap flagged by the final synthesis stress-test — an
already-correct assertion that lacked a quoted block; no claim changed.

Revision 4 (post-delivery addendum, human-directed probes 2026-12-30): (a) `verify-qms-images`
provenance probed to exhaustion — no artifact exists in any git repo, GitHub-wide code search,
or local agent-session storage (E1 addendum); the applier is NOT attributable. (b) The upstream
issue-search flagged as human-gated was run by the lead (human-approved "just check it
yourself"): the status-conflict class has a merged upstream fix (kyverno/kyverno#15754,
milestone 1.19.0) that is **provably NOT in the running v1.18.2**, and open issue
kyverno/kyverno#19513 matches the `policy not evaluated` shape (§ Upstream status).
(c) Recommendation #4 executed — restart-pattern ticket filed as **OPS-83**. No verdict,
classification, or existing claim changed.

## Verdict (classification)

Both symptoms reported in OPS-79 are **kyverno-side** (Kyverno v1.18.2 runtime behaviour),
with one **out-of-band artifact** as a contributing factor. Neither is ArgoCD-side nor
reconciler-side:

1. **The ~69k truncated `PolicyViolation` events** are 100% `action: "Resource Passed"` —
   pass notifications, not violations — with a **single** broken message shape
   `policy verify-arc-runner-images/ :` (policy named; every slot after it empty), emitted by
   Kyverno's scan path (`reportingComponent: kyverno-scan`,
   `reportingInstance: kyverno-scan-kyverno-reports-controller-*`). The empty bucket spans
   **39 namespaces** (measured per-bucket, E3) despite the policy's
   `matchConstraints.namespaceSelector` pinning `arc-runners`. Whether the scan path *ignores*
   the selector or emits generically-attributed pass events is a **hypothesis, not a measured
   mechanism** (Limitations). The burst starts 14:12Z; its trigger is **not discriminated**
   between the container restart rounds and the 13:54:50Z `arc` sync / policy churn
   (Limitations). Upstream-bug candidate; functionally harmless.
2. **The `the object has been modified` conflict loop** is on **`verify-qms-images`** — NOT on
   `verify-arc-runner-images` as the ticket assumed (misattribution corrected). That policy was
   applied **out-of-band via `kubectl` at 2026-12-30T10:40:19Z and has never existed in this
   git repo** (E1). Its `metadata.resourceVersion` advances between reads while its status
   payload stays byte-identical (sha256 stable; E5), and status-controller **workers**
   (in-process ids 0/1/2 of the single admission-controller pod, `replicas=1`) hit
   optimistic-concurrency conflicts on it — rate time-varying: ~6/min in the 15:02–15:07Z
   window (31 conflicts / 5m08), then 4 conflicts over the entire retained-log span after
   15:13:25Z (window B; no per-minute denominator preserved for it — E2).
   Self-conflict vs peer-conflict is not discriminated. Audit-only + failurePolicy=Ignore
   (both fields measured live on both policies — E1/E6) ⇒ log/CPU noise, no functional
   blockage.
3. **`verify-arc-runner-images` itself is clean**: live spec == git HEAD (`kubectl diff`
   exit 0), namespaceSelector intact, `validationActions: [Audit]`. The ArgoCD app `arc`
   (path `kubernetes/arc`) synced it at 13:54:49→50Z Succeeded; the app `kyverno` has been
   Synced/Healthy since its 08:22:58→59Z sync.

## Timeline (all UTC, 2026-12-30 unless noted)

| Time | Event | Source |
|---|---|---|
| 2026-10-14 02:37:14 | earliest full-message `PolicyViolation` event — legit evaluations predate the incident | E3 |
| 04:45:30 | earliest empty-message event (ticket anchor was 05:05:23) | E3 |
| 05:00–05:59 | 660 empty events (initial trickle; nothing 06h–13h) | E3 |
| 08:22:58→08:22:59 | ArgoCD app `kyverno` last sync, Succeeded (chart 3.8.2) — before every event below | E4 |
| 10:40:19 | `verify-qms-images` IVPOL created via `kubectl` client-side apply (manager `kubectl-client-side-apply`; never in git) | E1 |
| 12:37–14:53 | OPS-75/OPS-77 commit churn on `verify-arc-runner-images` (Enforce→Deny→Audit revert→re-pin `c5090d7` @13:53:08+01:00) — separate, already-closed story | E6 |
| 12:50:55 | admission-controller pod `fdd78c489-967xg` (re)created — template-change source not identified in this investigation | E4 |
| 13:54:49→13:54:50 | ArgoCD app `arc` (path `kubernetes/arc`) sync Succeeded, rev `3cd488c` — `argocd-controller` Apply of `verify-arc-runner-images` spec | E4/E6 |
| 14:12 | empty-event burst onset: 1,159 events in the minute; typically ~800–1,550/min (intermittent dips to 208–767) through 15:13 | E3 |
| 14:13:00 | first `policy not evaluated` event (65 total, all `verify-arc-runner-images` on arc-runners pods; cause open — Limitations) | E3 |
| 14:51:47→15:02:14 | latest observed kyverno container-restart termination round (all three controllers, identical seconds, exit 0 "Completed"); earlier rounds have NO preserved timestamps — restartCount is cumulative (4/8/10), window start unknown | E4 |
| 15:02:20→15:07:28 | conflict window A: 31 conflicts / 5m08 (~6/min), all `verify-qms-images` | E2 |
| 15:13:25Z→capture | conflict window B: 4 conflicts in the retained admission-controller log (retention floor 15:13:25Z; capture timestamp not preserved) — vs 31 in window A's 5m08 | E2 |

## Evidence

### E1 — `verify-qms-images` is out-of-band (never in git)

```
$ kubectl get imagevalidatingpolicy verify-qms-images -o json --show-managed-fields
creationTimestamp: 2026-12-30T10:40:19Z  generation: 1
manager=kubectl-client-side-apply op=Update time=2026-12-30T10:40:19Z subresource=''
manager=kyverno                op=Update time=2026-12-30T15:01:42Z subresource='status'

$ git log --all --oneline -S 'verify-qms-images' -- . ':!docs/ivpol-event-storm-20261230.md'
# (empty — measured ~15:30Z, AFTER this doc was committed; the pathspec excludes the
#  evidence doc so re-running this check stays meaningful)
$ ls kubernetes/arc/ | grep -i qms
# (no match — no qms policy manifest exists anywhere in kubernetes/arc/)
```

Spec: Audit, **no namespaceSelector (cluster-wide)**, glob
`harbor.ebruno.fr/quarkus-microservices/ms-*`, large `status.autogen` block (kinds:
`cronjobs`, `defaults`).

Enforcement fields re-measured 2026-12-30 (read-only; closes the synthesis-flagged gap
where the verdict's "failurePolicy=Ignore" clause was asserted without a quoted block):

```
$ kubectl get imagevalidatingpolicies.policies.kyverno.io verify-qms-images verify-arc-runner-images -o jsonpath='{range .items[*]}{.metadata.name}: failurePolicy={.spec.failurePolicy} | validationActions={.spec.validationActions} | evaluation={.spec.evaluation}{"\n"}{end}'
verify-qms-images: failurePolicy=Ignore | validationActions=["Audit"] | evaluation=
verify-arc-runner-images: failurePolicy=Ignore | validationActions=["Audit"] | evaluation=
```

Provenance probes (revision 4, read-only; honest negative — the applier is NOT attributable
from available evidence):

```
$ kubectl get ivpol verify-qms-images -o json   # annotation inventory
labels: null
annotation keys: [argocd.argoproj.io/sync-wave, kubectl.kubernetes.io/last-applied-configuration,
                  policies.kyverno.io/description, policies.kyverno.io/subject]
# last-applied-configuration present => client-side `kubectl apply` (consistent with the
# managedFields manager kubectl-client-side-apply). It carries argocd.argoproj.io/sync-wave: "0"
# — the applier mimicked GitOps conventions — and a description citing the ebpro/ci-actions
# `image-publish-and-gate` workflow and the quarkus-microservices/signatures repository.

$ gh search code "verify-qms-images" --limit 20                 # => 0 matches (GitHub-wide)
$ gh search code "quarkus-microservices/signatures" --limit 10  # => 0 matches
$ gh search code "ImageValidatingPolicy" --owner ebpro          # => ONLY our own gitops artifacts
                                                                #   (kubernetes/arc manifest, README,
                                                                #    helm values comment)
$ grep -rl "verify-qms-images" ~/.local/share/opencode          # => 0 matches (local agent-session
                                                                #   storage: no session here created it)
```

Conclusion: a one-shot manual `kubectl apply` by an actor knowledgeable about the QMS CI
chain, leaving **no artifact anywhere** (no git commit, no GitHub code, no local session
record). Recommendation #2 stands unchanged (GitOps adoption or human-executed deletion).

### E2 — conflict loop targets `verify-qms-images`; rate is time-varying

Window A (first measurement, ~15:07Z):

```
$ kubectl logs -n kyverno deploy/kyverno-admission-controller --tail=300   # window 15:02:20→15:07:28 (5m08)
31 lines matching 'object has been modified'   # ≈ 6/min

ERR github.com/kyverno/kyverno/pkg/utils/controller/run.go:84 > Failed to process request
error="Operation cannot be fulfilled on imagevalidatingpolicies.policies.kyverno.io
\"verify-qms-images\": the object has been modified; please apply your changes to the
latest version and try again" id=1 logger=status-controller/worker
obj=ImageValidatingPolicy/verify-qms-images
```

Window B (follow-up `--since` capture after the 15:02Z restart round; 234 retained lines,
log retention floor 15:13:25Z; the exact capture timestamp was NOT preserved, so no
per-minute denominator exists for this window): **4** conflict lines — worker `id=0`,
`id=1`, `id=2` observed once each plus one further line whose worker id was not recorded
in the notes; all `verify-qms-images`. Qualitatively: 4 lines over the whole retained span
vs 31 in window A's 5m08 — a substantial drop, but the exact rate is not computable.
The earlier "grep over last 5000 lines: 3 hits" quote is **retracted** (different,
undisclosed stream/window; it produced the arithmetic contradiction flagged in review and
is superseded by windows A+B). background-controller and reports-controller logs: 0
conflict lines in both windows.

Interpretation: conflicts are **intermittent, not a fixed-rate loop**; the rate dropped
sharply after the 15:02:14Z restart round. `replicas=1` on `kyverno-admission-controller`
(measured) ⇒ the ids are in-process workers of a single pod; self-conflict (one worker
invalidating another's cached RV) vs peer-conflict is **not discriminated** by this evidence.

### E3 — event-stream census, per-bucket (core/v1 events, reason=PolicyViolation)

Census snapshot 2026-12-30 ~15:14Z — authoritative for shape/kind/namespace analysis; its
histograms close exactly (69,154 + 70,247 = 139,401). An earlier snapshot ~1 minute prior
read total=140,747 / empty=69,825 / full=70,922 — i.e. BOTH buckets were ~671/675 lower one
snapshot later. Event aggregation cannot explain a decrease (it increments `count`, never
removes objects); this is an unresolved measurement discrepancy (TTL batch-eviction vs
query/paging differences not discriminated — Limitations). The per-minute histogram below
is quoted from the earlier (~15:13Z) snapshot, where it reconciles EXACTLY with its own
header: 670 (04h–05h) + 69,155 (per-minute sum ≥13:00Z) = 69,825 = that snapshot's empty
count.

```
total=139,401   empty/truncated=69,154   full-message=70,247

EMPTY bucket (69,154):
  actions: 100% 'Resource Passed'
  messages: ONE shape, x69,154 — 'policy verify-arc-runner-images/ :'
  involvedObject kinds: ReplicaSet 42,239 / Pod 14,572 / Deployment 6,899 / Job 2,420 /
                        StatefulSet 1,792 / CronJob 700 / DaemonSet 532
  namespaces: 39 (plane 10,227, argocd 7,890, harbor 5,431, kube-system 4,619,
                 kube-prometheus 4,312, kyverno 2,764, …)
  onset 2026-12-30T04:45:30.174318Z, latest 15:14:17 (ongoing)
  per-minute (empty, ~15:13Z snapshot): 04h→10, 05h→660, [06h–13h→0],
    14:12→1,159 (burst onset), 14h→53,572, 15:00–15:13→15,583 (15:13 partial: 84);
    burst minutes typically ~800–1,550 with intermittent dips to 208–767
    (the earlier "14h→60,950" figure is RETRACTED — miscalculated; see reconciliation above)

FULL bucket (70,247):
  namespaces: 2 ONLY — default 69,921 / arc-runners 326
  involvedObject kinds: ImageValidatingPolicy 69,390 (ns default) / Pod 528 / ClusterPolicy 329
  actions: Resource Passed 70,210 / Resource Blocked 37
  messages name real cross-namespace objects ('ReplicaSet plane/…' ×7,865,
    'ReplicaSet argocd/…' ×6,130, 'Pod kube-system/…' ×1,873, …)
  onset earliest 2026-10-14T02:37:14Z
```

The two buckets are structurally distinct: empty events are recorded **in each target
object's namespace** (39 ns) with the policy named and every slot after it empty; full
events are recorded in `default`/`arc-runners` with the **IVPOL as involvedObject** and the
target object named in the message. The earlier revision's mixed per-namespace line (40 ns)
was a merge of both buckets and is **retracted**; the "cluster-wide" property belongs to the
EMPTY bucket only, now measured directly per bucket.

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

`policy not evaluated` sub-class (65 events): onset **14:13:00.010458Z**, all
`verify-arc-runner-images fail: policy not evaluated` on arc-runners runner pods
(first: `Pod arc-runners/ebpro-ai-review-zhrmk-runner-4gwk6`). Cause open: consistent with
the reverted OPS-75 churn window and equally consistent with admission-controller
unavailability during the restart rounds (E4) — not discriminated.

Legit full-message events confirm real evaluations still work, e.g.
`policy verify-qms-images/… fail: qms tenant image must carry a valid cosign keyless
signature…` (197 counted in the first census; 37 `Resource Blocked` at the ~15:14Z
snapshot — counts are snapshot-dependent), `policy arc-runner-toleration/… fail: …` ×126.

### E4 — kyverno restarts: measured pattern, unidentified cause

```
$ kubectl get pod -n kyverno <pods> -o json   # ~15:2xZ
kyverno-admission-controller-fdd78c489-967xg    created 2026-12-30T12:50:55Z  restarts=4
kyverno-background-controller-76fb4d965c-dlwss  created 2026-12-29T18:04:11Z  restarts=8
kyverno-reports-controller-75bd7f5fd7-hkgws     created 2026-12-29T18:04:11Z  restarts=10
all three: curRunningSince=15:02:20Z
  lastState.terminated: started=14:51:47Z  finished=15:02:13-14Z  exitCode=0  reason=Completed
```

Measured facts: `restartCount` is a **lifetime cumulative** counter (it read 3/7/9 at ~15:0x
and 4/8/10 at ~15:2x — the earlier revision's "14:14–14:51 restart window" mapped cumulative
counts onto one termination round and is **retracted**). What is measured: repeated in-place
restarts with ~10-minute container lifetimes, exit 0 "Completed", and **all three controllers
terminating at the same second** — a common-cause signal whose origin is NOT identified: no
recent Killing/Unhealthy events exist for the current pods (only 93–94-day-old ones from
previous pod generations), liveness probes are configured (30s period, failureThreshold 2,
5s timeout) but no recent probe failures were observed, and the admission pod's 12:50:55Z
(re)creation has no identified trigger.

App-sync disambiguation (resolves the 08:22-vs-13:54 contradiction flagged in review):

```
$ kubectl get app kyverno -n argocd -o jsonpath='{.status.operationState.startedAt}…'
opStart=2026-12-30T08:22:58Z opFinish=2026-12-30T08:22:59Z phase=Succeeded lastSyncRev=3.8.2
$ kubectl get app arc -n argocd -o jsonpath='{.status.operationState.startedAt}…'
opStart=2026-12-30T13:54:49Z opFinish=2026-12-30T13:54:50Z phase=Succeeded rev=3cd488c3fff8…
```

The 13:54:50Z `argocd-controller` Apply of the `verify-arc-runner-images` spec came from the
**`arc`** app (path `kubernetes/arc`), not the `kyverno` app. The restart rounds were not an
ArgoCD sync of the `kyverno` app (last sync 08:22:59Z, hours earlier); however the 13:54:50Z
`arc` sync is an unexcluded confounder for the 14:12Z burst onset (Limitations).

### E5 — `verify-qms-images` status hot-loop (RV advances, payload stable)

```
$ sampling loop (4s interval); two samples 10s apart quoted:
metadata.resourceVersion: 169582400 → 169582918   # ADVANCES between reads
status sha256[:12]=e954956d330f                    # STABLE across all samples (byte-identical)
$ control: verify-arc-runner-images rv 168959375 → 168959375 (ZERO churn over the same span)
```

Correction (review): the ~50/s delta between the two quoted RVs is the **cluster-global etcd
revision rate**, NOT this object's write rate — `metadata.resourceVersion` is the global
storage revision. What the measurement does support: this object's RV **advances between
reads while its status payload stays byte-identical**, and the control object shows zero
churn ⇒ the object is being rewritten with no-op status content. The inference that each
rewrite invalidates cached RVs of other workers (⇒ the E2 conflicts) is the plausible
mechanism consistent with upstream's dual-writer/retry contract (§ Upstream status), but
"self-sustaining loop" is a hypothesis at this evidence level.

### E6 — `verify-arc-runner-images` is clean (no drift, no rogue writer)

```
$ kubectl diff -f kubernetes/arc/kyverno-runner-image-verify.yaml   → exit 0 (no diff)
live spec.matchConstraints.namespaceSelector = {"matchLabels":{"kubernetes.io/metadata.name":"arc-runners"}}
live spec.validationActions = ["Audit"]
kubectl diff clean vs c5090d7 ("OPS-77: re-pin ARC runner image to signed sha256:c9a0665e
+ policy-header hygiene (#107)", committed 2026-12-30T13:53:08+01:00)
managedFields: argocd-controller Apply on spec @13:54:50Z + kyverno Update on STATUS SUBRESOURCE ONLY
@2026-12-29T21:57:40Z  → the "two writers" pattern is the standard spec/status split, not a rogue writer.
```

Re-measured 2026-12-30 (read-only, same probe as E1): `spec.failurePolicy = "Ignore"` on this
policy as well — the Audit+Ignore harm-boundedness claim (rec 1) is measured on BOTH policies.

Note: the IVPOL "two writers in managedFields" observation in the ticket is the normal
Kubernetes controller pattern (spec owner ≠ status subresource owner), present on every
policy; it is not itself an anomaly.

## Upstream status (research/scout, 2026-12-30)

Scout (`ses_d3880bd72ffe1x8NiVxrih2wKO`) confirmed the mechanism from upstream source; the
scout environment had no issue-search tooling and refused to fabricate links. **Revision 4
(human-approved "just check it yourself"): the lead ran the issue-search via the GitHub API
on 2026-12-30** — the results below supersede the scout's "NOT FOUND" for the conflict class.

- **Dual status-writer + conflict-retry contract — CONFIRMED** (verbatim,
  `pkg/controllers/AGENTS.md`): "Generation and policy-status controllers both update CEL
  policy status. The admission-policy generator must return status-write errors through
  reconciliation so the workqueue retries resource-version conflicts using a fresh informer
  object." ⇒ RV conflicts on IVPOL status are an expected, must-be-retried condition; a
  *continuous* loop would be a defect, an intermittent one is within contract.
  https://github.com/kyverno/kyverno/blob/main/pkg/controllers/AGENTS.md
- **Active status-heal path — CONFIRMED**: `reconcileBeta1Conditions` in
  `pkg/controllers/policystatus/controller.go` rewrites condition status — a plausible
  contributor to no-op RV churn.
  https://github.com/kyverno/kyverno/blob/main/pkg/controllers/policystatus/controller.go
- **Event knob — EXISTS, UNTESTED**: Kyverno 1.18 ships `successEventActions` (ConfigMap,
  "Fine-Grained Success Event Filtering"); present in the running 1.18.2, **not configured**
  in `helm/releases/kyverno/values.yaml` (grep: no matches). Whether its scope covers the
  scan-scheduler/reports-controller emission path is only medium-confidence — hypothesis,
  validate in a non-production window before relying on it.
  https://github.com/kyverno/website/blob/main/src/content/blog/announcing-kyverno-release-1.18/index.md
- **Conflict class — upstream fix FOUND, provably absent from v1.18.2** (revision 4, GitHub
  API): kyverno/kyverno#15126 "[Bug] Operation cannot be fulfilled" (closed 2026-05-05) is
  the exact symptom on ImageValidatingPolicy status updates; the fix is
  kyverno/kyverno#15754 "fix: retry on conflict when updating policy status" (merged to
  `main` 2026-05-05, modifies `pkg/controllers/policystatus/controller.go`, milestone
  **Kyverno Release 1.19.0**). Three independent signals it is NOT in the running v1.18.2:
  (1) milestone 1.19.0 is unreleased as of 2026-12-30 (latest release v1.18.2, published
  2026-07-10); (2) compare API `v1.18.2...7b31196` = `diverged` — the merge commit is not an
  ancestor of the tag; (3) `controller.go` at tag v1.18.2 contains no retry/conflict logic.
  ⇒ the observed conflict loop is a **known upstream bug fixed after 1.18.2**; clean closure
  = upgrade to Kyverno >= 1.19.0 when released.
  https://github.com/kyverno/kyverno/issues/15126 —
  https://github.com/kyverno/kyverno/pull/15754
- **`policy not evaluated` shape — closest open match FOUND** (revision 4):
  kyverno/kyverno#19513 (OPEN, filed 2026-12-30T15:43:43Z under account `emmanuelbruno`,
  label `triage`): "ImageValidatingPolicy (v1.18.2): image verification never completes …
  synthesized failing 'policy not evaluated' rule" on self-hosted K3s v1.36.4 — same Kyverno
  version, same cluster family, and its body quotes the policy name `verify-arc-runner-images`
  plus the exact `policy not evaluated` message observed x65 in our v2 snapshot. Its Deny-mode
  CI freeze (~264 denials/3h) is the **OPS-78 bucket** — kept separate per ticket scoping.
  Relevance to OPS-79: strongest available upstream anchor for the
  verification-never-completes class; whether it explains the empty-template pass events is
  NOT established. https://github.com/kyverno/kyverno/issues/19513
- **Pass-event template bug — still NO filed issue** (revision 4 searches): `"Resource Passed"`
  (226 hits), `"policy not evaluated"` (57), scan+namespaceSelector (10) — top hits are
  unrelated (VAP reports, CLI panics, verifyImages cache). The empty-template emission bug
  remains unfiled; recommendation #3's filing offer stands.
- Scout's discriminating experiment (independent of this doc's recommendations): bring
  `verify-qms-images` under git or remove it, then watch whether the conflict rate drops.

## Classification

| Symptom | Side | Root cause (evidence level) |
|---|---|---|
| 69k truncated `PolicyViolation` events | **kyverno-side** | Scan path (`kyverno-scan` in reports-controller) emits `Resource Passed` events with a broken message template (`policy <name>/ :`), recorded across 39 namespaces for a policy pinned to `arc-runners`. Mechanism (selector ignored vs generic emission) = **hypothesis**; burst trigger (restarts vs 13:54:50Z `arc` sync/churn) = **not discriminated**. Upstream-bug candidate. |
| `object has been modified` conflicts | **kyverno-side** + out-of-band artifact | No-op status rewrites of `verify-qms-images` (created outside GitOps 10:40:19Z) × in-process status-controller workers (single pod, ids 0/1/2) ⇒ intermittent optimistic-concurrency conflicts; rate time-varying (~6/min in window A's 5m08; 4 conflicts over window B's retained span). Self- vs peer-conflict not discriminated. Upstream fix for this class merged post-1.18.2 (kyverno/kyverno#15754, milestone 1.19.0 — not in the running version). |
| ArgoCD / reconciler | **not implicated** | app `kyverno` Synced/Healthy since 08:22:59Z; app `arc` synced cleanly 13:54:50Z; `kubectl diff` clean; keycloak-reconciler unrelated to this object class. The kyverno container restart rounds remain **unexplained** (E4) — not attributable to ArgoCD, cause open. |

## Recommendations

1. **No git change is required to stop the harm** — both symptoms are non-blocking (events are
   `Resource Passed`; the policy is Audit + failurePolicy Ignore). Do NOT "fix" by editing
   `verify-arc-runner-images` (it is correct in git and ArgoCD-owned).
2. **`verify-qms-images` ownership** (human decision): identify who applied it at 10:40:19Z
   (likely a QMS-side session — the glob targets `quarkus-microservices/ms-*`). Either bring
   it under GitOps (proper repo + ArgoCD app) or delete it if orphaned. It currently produces
   real audit signal (cosign signature failures). If deleted: the object is proven NOT
   ArgoCD-managed (E1), so `kubectl delete` is a **human-executed data-level op** (the
   sanctioned class for non-ArgoCD objects) — never an agent action; verify reachability of
   its audit consumers (QMS pipelines) first; do NOT touch `verify-arc-runner-images` or
   anything ArgoCD-managed.
3. **Upstream** (issue-search DONE by lead 2026-12-30, human-approved; § Upstream status):
   the conflict class is fixed by kyverno/kyverno#15754 (milestone 1.19.0, **not in the
   running v1.18.2**) ⇒ clean closure = upgrade to Kyverno >= 1.19.0 when released (chart
   3.8.2 pins 1.18.2; watch the 1.19.0 milestone). Open issue #19513 anchors the
   verification-never-completes class. The pass-event template bug is still unfiled — if
   filing, lead with E3 (single-shape empty-template pass events across 39 namespaces) + E4
   (unexplained exit-0 restart rounds). Optional local mitigation to *evaluate* (not
   confirmed): the 1.18 `successEventActions` knob — scope over the scan path unverified.
4. **Restart pattern — TICKET FILED (OPS-83, 2026-12-30, human-approved "ok")**: all three
   kyverno controllers restart in ~10-minute cycles with exit 0 "Completed" at identical
   seconds, cause unidentified (E4). Distinct anomaly from OPS-79's two symptoms; may be the
   actual burst driver; NOT root-caused here. OPS-83 carries the evidence pointers and
   suggested read-only first probes.
5. **Event-store hygiene** (optional): ~140k PolicyViolation events retained cluster-wide
   (oldest 2026-10-14); if etcd/event pressure matters, review the API-server event TTL —
   out of OPS-79 scope, noted only.
6. **Ticket correction**: OPS-79's premise attributed the conflict loop to
   `verify-arc-runner-images`; evidence E2/E5 shows it is `verify-qms-images`. The
   `verify-arc-runner-images` half of the ticket (truncated events) is real but is a pass-event
   template bug, not a violation storm.

## Limitations (self-flagged, post-review)

- **Onset trigger (04:45Z)**: the 04h/05h event objects DO survive (counts via eventTime —
  the earlier "TTL expired them" rationale was wrong and is retracted); what is missing is
  any kyverno log from that window (rotated away by the restart rounds), so the trigger
  cannot be cross-referenced. Unproven.
- **Burst causality (14:12Z)**: per-minute data pins the onset but cannot discriminate
  restart-rescan from the 13:54:50Z `arc` sync / OPS-75–77 policy churn (churn ran
  12:37–14:53; sync 13:54:50; restarts overlap). Both confounders are open.
- **`policy not evaluated` (14:13Z, ×65)**: cause open — OPS-75 churn revert vs
  restart-window admission unavailability, equally consistent.
- **Conflict rate**: time-varying; window A is ~6/min (31/5m08); window B has no preserved
  capture timestamp, so only the count (4 over the retained span) is quotable — the earlier
  "≤1/min" and "5000 lines: 3 hits" formulations are retracted. The ticket's "since
  06:12:15Z" start could not be re-verified from surviving logs.
- **Cross-snapshot count drop**: the ~15:13Z and ~15:14Z snapshots differ by -671 (empty)
  and -675 (full) despite ≥800/min arrivals; event aggregation cannot decrease counts.
  TTL batch-eviction and query/paging differences are both consistent and not discriminated.
  Each snapshot is internally consistent (v2: 670 + 69,155 = 69,825 ✓); the discrepancy
  affects cross-snapshot rate arithmetic only, not the shape census.
- **Selector mechanism**: "scan ignores namespaceSelector" is a hypothesis. Supporting
  evidence: every empty event's template names `verify-arc-runner-images` explicitly (the
  attribution is not generic). Alternative not excluded: a generic per-object pass emitter
  whose policy slot happens to render this policy.
- **RV rate**: the ~50/s figure is the cluster-global etcd revision rate, not per-object
  writes; only the qualitative "RV advances, payload byte-identical" claim stands (E5).
- **Restart cause**: unidentified (E4); restartCount is cumulative and was never mapped to
  a window in any measurement.
- **Upstream** (updated revision 4): conflict-class fix located and proven absent from
  v1.18.2 (#15754, milestone 1.19.0); #19513 open for the verification-never-completes
  class; pass-event template bug still unfiled (§ Upstream status). Whether #19513's root
  cause also explains our empty-template events is NOT established.
