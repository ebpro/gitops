#!/usr/bin/env python3
"""Tests unitaires HORS-LIGNE du PrometheusRule OPS-81 (stdlib unittest seulement).

Aucune socket, aucun réseau, aucun cluster : le fichier est lu depuis __file__.
Le « grounding guard » charge le PrometheusRule YAML
(arc-runner-image-verify-alerts.yaml) et vérifie que :

  - seuls des noms de métriques / labels / jobs VÉRIFIÉS au TSDB live
    (Kyverno 1.18.2, 2026-12-30) sont utilisés dans les expressions ;
  - la règle de détection cible policy_name="verify-arc-runner-images" avec un
    label result couvrant fail|error|warn(ing) et le prédicat instant-selector
    `_count > 0` (pas increase : la PREMIÈRE évaluation en échec a _count=1) ;
  - l'anti-silence est idle-safe et complète :
      * up{job="kyverno-admission-controller"} == 0 (cible présente mais down) ;
      * absent(up{job="kyverno-admission-controller"}) (zéro cible — classe
        OPS-80, vecteur vide : up==0 ne tire jamais) ;
    aucun bare absent() n'est présent sur la métrique ivpol événementielle ;
  - les labels de routage/sélection sont ceux de la flotte
    (metadata.labels prometheus/release/role=kube-prometheus, namespace
    kube-prometheus) et chaque alerte porte une severity routée
    (critical|warning -> receiver famille-matrix).

Le test « mutant » applique des mutations au texte (nom de métrique/label/job
remplacé par un faux, result="pass", prédicat > 0 retiré, routing label retiré,
severity non routée, bare absent() ajouté, scrape-health désactivée, règle
targets-absent supprimée, ...) et exige que le guard les REJETTE (mutant tué =
preuve de non-vacuité de la détection).

Lancement : python3 kubernetes/observability/arc-runner-image-verify-alerts-tests.py
"""

import os
import re
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
RULE_FILE = os.path.join(HERE, "arc-runner-image-verify-alerts.yaml")

TARGET_POLICY = "verify-arc-runner-images"
KYVERNO_JOB = "kyverno-admission-controller"
IVPOL_METRIC = "kyverno_image_validating_policy_execution_duration_seconds_count"

# Whitelist — chaînes VÉRIFIÉES au TSDB live (Kyverno 1.18.2, 2026-12-30).
VERIFIED_METRICS = {
    IVPOL_METRIC,
    "up",
}
VERIFIED_LABELS = {
    "policy_name",
    "policy_validation_mode",
    "execution_cause",
    "result",
    "resource_kind",
    "policy_background_mode",
    "job",
}
FORBIDDEN_METRICS = {"kyverno_image_validating_policy_results_total"}

EXPECTED_METADATA_LABELS = {
    "prometheus": "kube-prometheus",
    "release": "kube-prometheus",
    "role": "alert-rules",
}
ALLOWED_SEVERITIES = {"critical", "warning"}

# Vocabulaire result que la regex de détection DOIT couvrir (F1/F4) :
# fail/error mesurés, warn/warning via warn(ing)? (les deux graphies).
RESULT_REQUIRED_VALUES = ("fail", "error", "warn", "warning")

SELECTOR_RE = re.compile(r"([A-Za-z_:][A-Za-z0-9_:]*)\s*\{([^{}]*)\}")
MATCHER_RE = re.compile(r"^\s*([A-Za-z_][A-Za-z0-9_]*)\s*(=~|!~|!=|=)\s*(.+?)\s*$")
ABSENT_RE = re.compile(r"absent(_over_time)?\s*\(")


def _strip_quotes(value):
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
        return value[1:-1]
    return value


def result_regex_covers_failures(op, pattern):
    """La regex `=~` couvre-t-elle fail, error, warn et warning ?"""
    if op != "=~":
        return False
    try:
        rx = re.compile(pattern)
    except re.error:
        return False
    return all(rx.fullmatch(value) for value in RESULT_REQUIRED_VALUES)


def has_gt_zero(expr):
    """Prédicat instant-selector `> 0` présent (et pas `>= 0`)."""
    return re.search(r">\s*0(?:\s|$)", expr) is not None


def parse_metadata(text):
    """Extrait apiVersion/kind et metadata.{name,namespace,labels} du texte."""
    lines = text.splitlines()
    meta = {
        "apiVersion": None,
        "kind": None,
        "name": None,
        "namespace": None,
        "labels": {},
    }
    in_metadata = False
    metadata_indent = 0
    i = 0
    while i < len(lines):
        raw = lines[i]
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            i += 1
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        if indent == 0:
            m = re.match(r"^(apiVersion|kind):\s*(.+?)\s*$", raw)
            if m:
                meta[m.group(1)] = _strip_quotes(m.group(2))
                i += 1
                continue
            if stripped == "metadata:":
                in_metadata = True
                metadata_indent = indent
                i += 1
                continue
            if in_metadata:
                in_metadata = False
        if in_metadata:
            if indent <= metadata_indent:
                in_metadata = False
                continue
            m = re.match(r"^\s*([A-Za-z0-9_.-]+):\s*(.*)$", raw)
            if m:
                key, val = m.group(1), m.group(2).strip()
                if key in ("name", "namespace") and indent == 2:
                    meta[key] = _strip_quotes(val)
                elif key == "labels" and val == "":
                    j = i + 1
                    while j < len(lines):
                        bl = lines[j]
                        if bl.strip() == "" or bl.lstrip().startswith("#"):
                            j += 1
                            continue
                        bind = len(bl) - len(bl.lstrip(" "))
                        if bind <= indent:
                            break
                        sm = re.match(r"^\s*([A-Za-z0-9_.-]+):\s*(.*)$", bl)
                        if sm:
                            meta["labels"][sm.group(1)] = _strip_quotes(sm.group(2))
                        j += 1
                    i = j
                    continue
        i += 1
    return meta


def parse_alerts(text):
    """Extrait chaque item `- alert:` (expr, for, labels, annotations)."""
    lines = text.splitlines()
    alerts = []
    cur = None
    rule_indent = None
    i = 0
    while i < len(lines):
        raw = lines[i]
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            i += 1
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        m = re.match(r"^\s*-\s+alert:\s*(.+?)\s*$", raw)
        if m:
            cur = {
                "alert": _strip_quotes(m.group(1)),
                "expr": None,
                "for": None,
                "labels": {},
                "annotations": {},
            }
            alerts.append(cur)
            rule_indent = indent
            i += 1
            continue
        if cur is not None and indent <= rule_indent:
            # tout retour au niveau de l'item (ou au-dessus) clôt la règle
            cur = None
            continue
        if cur is not None:
            key_indent = indent
            km = re.match(r"^\s*([A-Za-z0-9_.-]+):\s*(.*)$", raw)
            if km:
                key, val = km.group(1), km.group(2).strip()
                if key == "expr":
                    if val in ("|", "|-", ">", ">-", "|+", ">+"):
                        block = []
                        j = i + 1
                        while j < len(lines):
                            bl = lines[j]
                            if bl.strip() == "":
                                block.append("")
                                j += 1
                                continue
                            bind = len(bl) - len(bl.lstrip(" "))
                            if bind <= key_indent:
                                break
                            block.append(bl.strip())
                            j += 1
                        cur["expr"] = " ".join(x for x in block if x).strip()
                        i = j
                        continue
                    cur["expr"] = _strip_quotes(val)
                elif key == "for":
                    cur["for"] = _strip_quotes(val)
                elif key in ("labels", "annotations") and val == "":
                    target = cur[key]
                    j = i + 1
                    while j < len(lines):
                        bl = lines[j]
                        if bl.strip() == "" or bl.lstrip().startswith("#"):
                            j += 1
                            continue
                        bind = len(bl) - len(bl.lstrip(" "))
                        if bind <= key_indent:
                            break
                        sm = re.match(r"^\s*([A-Za-z0-9_.-]+):\s*(.*)$", bl)
                        if sm:
                            target[sm.group(1)] = _strip_quotes(sm.group(2))
                        j += 1
                    i = j
                    continue
        i += 1
    return alerts


def parse_matchers(selector_body):
    out = []
    for part in selector_body.split(","):
        part = part.strip()
        if not part:
            continue
        m = MATCHER_RE.match(part)
        if m:
            out.append((m.group(1), m.group(2), _strip_quotes(m.group(3))))
    return out


def validate(text):
    """Grounding guard : retourne la liste des violations (vide = sain)."""
    violations = []
    meta = parse_metadata(text)
    if meta["apiVersion"] != "monitoring.coreos.com/v1":
        violations.append("apiVersion must be monitoring.coreos.com/v1")
    if meta["kind"] != "PrometheusRule":
        violations.append("kind must be PrometheusRule")
    if meta["namespace"] != "kube-prometheus":
        violations.append(
            f"metadata.namespace must be kube-prometheus (got {meta['namespace']!r})"
        )
    for key, want in EXPECTED_METADATA_LABELS.items():
        got = meta["labels"].get(key)
        if got != want:
            violations.append(
                f"metadata.labels[{key}] must be {want!r} (got {got!r})"
            )

    alerts = parse_alerts(text)
    if not alerts:
        violations.append("no alert rules parsed")
        return violations

    has_detection = False
    has_scrape_health = False
    has_targets_absent = False

    for alert in alerts:
        name = alert["alert"]
        expr = (alert["expr"] or "").strip()
        if not expr:
            violations.append(f"{name}: empty expr")
            continue
        severity = alert["labels"].get("severity")
        if severity not in ALLOWED_SEVERITIES:
            violations.append(
                f"{name}: severity {severity!r} not in "
                f"{sorted(ALLOWED_SEVERITIES)} (must route to famille-matrix)"
            )
        if not alert["annotations"].get("summary"):
            violations.append(f"{name}: missing annotations.summary")
        if not alert["annotations"].get("description"):
            violations.append(f"{name}: missing annotations.description")

        is_detection = False
        is_scrape_health = False
        is_targets_absent = False

        for metric, body in SELECTOR_RE.findall(expr):
            if metric in FORBIDDEN_METRICS:
                violations.append(
                    f"{name}: phantom metric {metric!r} used in expr "
                    "(kyverno_image_validating_policy_results_total does not exist)"
                )
            if metric not in VERIFIED_METRICS:
                violations.append(
                    f"{name}: unverified metric {metric!r} in expr"
                )
            matchers = parse_matchers(body)
            for label, _op, _value in matchers:
                if label not in VERIFIED_LABELS:
                    violations.append(
                        f"{name}: unverified label {label!r} on {metric}"
                    )
            if metric == IVPOL_METRIC:
                policy_names = [v for (l, _o, v) in matchers if l == "policy_name"]
                if policy_names != [TARGET_POLICY]:
                    violations.append(
                        f"{name}: policy_name selector must be {TARGET_POLICY!r} "
                        f"(got {policy_names!r})"
                    )
                result_matchers = [
                    (o, v) for (l, o, v) in matchers if l == "result"
                ]
                result_covers_failures = any(
                    result_regex_covers_failures(op, val)
                    for op, val in result_matchers
                )
                if result_covers_failures and has_gt_zero(expr):
                    is_detection = True
            if metric == "up":
                jobs = [v for (l, _o, v) in matchers if l == "job"]
                if jobs != [KYVERNO_JOB]:
                    violations.append(
                        f"{name}: up job selector must be {KYVERNO_JOB!r} "
                        f"(got {jobs!r})"
                    )
                if ABSENT_RE.search(expr):
                    is_targets_absent = True
                if re.search(r"==\s*0\b", expr):
                    is_scrape_health = True

        # bare absent() sur la métrique ivpol événementielle = interdit
        # (faux positif à chaque période d'inactivité CI). L'absent() sur `up`
        # (targets-absent) n'est pas visé : il ne référence ni la métrique
        # ivpol ni le policy_name cible.
        if ABSENT_RE.search(expr) and (
            IVPOL_METRIC in expr or TARGET_POLICY in expr
        ):
            violations.append(
                f"{name}: forbidden bare absent() over the event-driven ivpol "
                "metric (false-positive on idle CI)"
            )

        if is_detection:
            has_detection = True
        if is_scrape_health:
            has_scrape_health = True
        if is_targets_absent:
            has_targets_absent = True

    if not has_detection:
        violations.append(
            "missing fail/error/warn detection alert on "
            f"{IVPOL_METRIC}{{policy_name={TARGET_POLICY!r}}} "
            '(instant selector `_count > 0`, result=~"fail|error|warn(ing)?")'
        )
    if not has_scrape_health:
        violations.append(
            f"missing idle-safe anti-silence alert "
            f"up{{job={KYVERNO_JOB!r}}} == 0"
        )
    if not has_targets_absent:
        violations.append(
            f"missing idle-safe targets-absent anti-silence alert "
            f"absent(up{{job={KYVERNO_JOB!r}}})"
        )
    return violations


def read_rule_text():
    with open(RULE_FILE, "r", encoding="utf-8") as fh:
        return fh.read()


def mutate(text, old, new):
    if old not in text:
        raise AssertionError(f"mutation anchor not found: {old!r}")
    return text.replace(old, new)


def remove_alert(text, name):
    """Supprime un bloc `- alert: <name>` (pour le mutant de suppression)."""
    lines = text.splitlines()
    out = []
    skipping = False
    rule_indent = None
    for raw in lines:
        stripped = raw.strip()
        indent = len(raw) - len(raw.lstrip(" "))
        m = re.match(r"^\s*-\s+alert:\s*(.+?)\s*$", raw)
        if m:
            if skipping:
                skipping = False
            if _strip_quotes(m.group(1)) == name:
                skipping = True
                rule_indent = indent
                continue
        if skipping:
            if stripped == "" or stripped.startswith("#"):
                continue
            if indent > rule_indent:
                continue
            skipping = False
        out.append(raw)
    return "\n".join(out) + "\n"


ABSENT_MUTANT_RULE = (
    "        - alert: ArcRunnerImageVerifyAbsentMutant\n"
    "          expr: absent(kyverno_image_validating_policy_execution_duration_seconds_count{policy_name=\"verify-arc-runner-images\"})\n"
    "          for: 5m\n"
    "          labels:\n"
    "            severity: warning\n"
    "          annotations:\n"
    "            summary: \"mutant\"\n"
    "            description: \"mutant\"\n"
)


class GroundingGuardTests(unittest.TestCase):
    def setUp(self):
        self.text = read_rule_text()

    def test_rule_file_is_the_three_expected_alerts(self):
        alerts = parse_alerts(self.text)
        self.assertEqual(
            {a["alert"] for a in alerts},
            {
                "ArcRunnerImageVerifyFailure",
                "KyvernoAdmissionControllerScrapeDown",
                "KyvernoAdmissionControllerTargetsAbsent",
            },
        )

    def test_control_grounding_guard_passes(self):
        violations = validate(self.text)
        print(f"[CONTROL-OK] violations={violations}")
        self.assertEqual(violations, [])

    def test_routing_and_selector_labels_are_fleet_labels(self):
        meta = parse_metadata(self.text)
        self.assertEqual(meta["apiVersion"], "monitoring.coreos.com/v1")
        self.assertEqual(meta["kind"], "PrometheusRule")
        self.assertEqual(meta["namespace"], "kube-prometheus")
        for key, want in EXPECTED_METADATA_LABELS.items():
            self.assertEqual(meta["labels"].get(key), want)

    def test_detection_rule_uses_verified_metric_and_labels(self):
        alerts = {a["alert"]: a for a in parse_alerts(self.text)}
        det = alerts["ArcRunnerImageVerifyFailure"]
        self.assertIn(IVPOL_METRIC, det["expr"])
        self.assertIn('policy_name="verify-arc-runner-images"', det["expr"])
        self.assertIn('result=~"fail|error|warn(ing)?"', det["expr"])
        self.assertIn("> 0", det["expr"])
        self.assertNotIn("increase(", det["expr"])
        self.assertEqual(det["for"], "0s")

    def test_scrape_health_is_idle_safe_up_alert(self):
        alerts = {a["alert"]: a for a in parse_alerts(self.text)}
        scrape = alerts["KyvernoAdmissionControllerScrapeDown"]
        self.assertIn('up{job="kyverno-admission-controller"} == 0', scrape["expr"])

    def test_targets_absent_anti_silence_present(self):
        alerts = {a["alert"]: a for a in parse_alerts(self.text)}
        mars = alerts["KyvernoAdmissionControllerTargetsAbsent"]
        self.assertIn('absent(up{job="kyverno-admission-controller"})', mars["expr"])
        self.assertEqual(mars["for"], "5m")

    def test_no_forbidden_metric_and_no_bare_absent_in_exprs(self):
        for alert in parse_alerts(self.text):
            expr = alert["expr"] or ""
            for forbidden in FORBIDDEN_METRICS:
                self.assertNotIn(forbidden, expr)
            if ABSENT_RE.search(expr):
                self.assertNotIn(IVPOL_METRIC, expr)
                self.assertNotIn(TARGET_POLICY, expr)


class MutantKillTests(unittest.TestCase):
    """Chaque mutant doit être REJETÉ par le guard (mutant tué)."""

    def setUp(self):
        self.text = read_rule_text()

    def assert_mutant_killed(self, label, mutated):
        self.assertNotEqual(mutated, self.text, "mutation did not change the text")
        violations = validate(mutated)
        first = violations[0] if violations else "SURVIVED"
        print(f"[MUTANT-DETECTED] {label}: {first}")
        self.assertTrue(
            violations,
            f"mutant {label!r} SURVIVED the grounding guard (detection is vacuous)",
        )

    def test_mutant_phantom_metric_killed(self):
        mutated = mutate(
            self.text,
            IVPOL_METRIC,
            "kyverno_image_validating_policy_results_total",
        )
        self.assert_mutant_killed("phantom-metric-name", mutated)

    def test_mutant_wrong_policy_name_killed(self):
        mutated = mutate(
            self.text,
            'policy_name="verify-arc-runner-images"',
            'policy_name="verify-qms-images"',
        )
        self.assert_mutant_killed("wrong-policy-name", mutated)

    def test_mutant_wrong_job_killed(self):
        mutated = mutate(
            self.text,
            'job="kyverno-admission-controller"',
            'job="kyverno-webhook"',
        )
        self.assert_mutant_killed("wrong-job", mutated)

    def test_mutant_result_pass_only_killed(self):
        mutated = mutate(
            self.text,
            'result=~"fail|error|warn(ing)?"',
            'result="pass"',
        )
        self.assert_mutant_killed("result-pass-only", mutated)

    def test_mutant_unverified_label_killed(self):
        mutated = mutate(self.text, "policy_name=", "policy=")
        self.assert_mutant_killed("unverified-label-name", mutated)

    def test_mutant_detection_without_gt_zero_killed(self):
        mutated = mutate(self.text, "} > 0", "} >= 0")
        self.assert_mutant_killed("detection-without-gt-zero", mutated)

    def test_mutant_routing_label_dropped_killed(self):
        mutated = mutate(self.text, "    release: kube-prometheus\n", "")
        self.assert_mutant_killed("routing-release-label-dropped", mutated)

    def test_mutant_severity_info_killed(self):
        mutated = mutate(self.text, "severity: warning", "severity: info")
        self.assert_mutant_killed("severity-info-unrouted", mutated)

    def test_mutant_scrape_health_disabled_killed(self):
        mutated = mutate(
            self.text,
            'expr: up{job="kyverno-admission-controller"} == 0',
            'expr: up{job="kyverno-admission-controller"} == 1',
        )
        self.assert_mutant_killed("scrape-health-disabled", mutated)

    def test_mutant_targets_absent_rule_deleted_killed(self):
        mutated = remove_alert(
            self.text, "KyvernoAdmissionControllerTargetsAbsent"
        )
        self.assert_mutant_killed("targets-absent-rule-deleted", mutated)

    def test_mutant_bare_absent_added_killed(self):
        mutated = self.text.rstrip("\n") + "\n" + ABSENT_MUTANT_RULE
        self.assert_mutant_killed("bare-absent-over-ivpol", mutated)


if __name__ == "__main__":
    unittest.main(verbosity=2)
