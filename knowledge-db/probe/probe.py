#!/usr/bin/env python3
"""OPS-115 FR/EN lexical recall probe.

Runs 6 FR + 6 EN queries against the seeded corpus and compares recall@10 of
two lexical candidates for kb_search's signal (1):

  (a) per-language tsvector config: french for lang='fr', english for lang='en'
  (b) single 'simple' config + unaccent()

Only the lexical signal is compared (ranking by ts_rank, default search
filters: deleted_at IS NULL AND superseded_by IS NULL, LIMIT 10).
Writes the recorded table to probe_output.txt (stdout too).
"""

from __future__ import annotations

import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "tests"))

import kbcommon  # noqa: E402

# (qid, lang, query, gold note ids) — gold sets are hand-labelled from seed.sql.
QUERIES = [
    (1, "fr", "réconciliation argocd forcée", {2}),
    (2, "fr", "mot de passe postgresql refus rotation", {3}),
    (3, "fr", "sauvegarde certificats acme garage", {5}),
    (4, "fr", "sonde servicemonitor kyverno port métrique", {8}),
    (5, "fr", "jeton oauth woodpecker expiration", {9}),
    (6, "fr", "disque gelé montage lecture seule", {21}),
    (7, "en", "argocd application outofsync sync", {1}),
    (8, "en", "password authentication failed rotation postgresql", {4}),
    (9, "en", "acme certificates garage backup job", {6}),
    (10, "en", "kyverno servicemonitor zero target metric port", {7}),
    (11, "en", "woodpecker oauth token expiry pipeline", {10}),
    (12, "en", "vlan syn packets dropped port 443", {19}),
]


def sql_literal(s: str) -> str:
    return "'" + s.replace("'", "''") + "'"


def queries_cte() -> str:
    rows = ",\n".join(f"({qid}, {sql_literal(q)})" for qid, _lang, q, _g in QUERIES)
    return f"queries(qid, q) AS (\n  VALUES {rows}\n)"


def variant_sql(variant: str) -> str:
    if variant == "a":
        # per-language config
        cfg = "CASE WHEN d.lang = 'fr' THEN 'french'::regconfig ELSE 'english'::regconfig END"
        tsv = f"to_tsvector({cfg}, d.doc)"
        tsq = f"plainto_tsquery({cfg}, qs.q)"
    elif variant == "b":
        tsv = "to_tsvector('simple', unaccent(d.doc))"
        tsq = "plainto_tsquery('simple', unaccent(qs.q))"
    else:
        raise ValueError(variant)
    return f"""
WITH {queries_cte()},
docs AS (
  SELECT n.id, n.lang, string_agg(c.text, E'\\n' ORDER BY c.ordinal) AS doc
  FROM notes n
  JOIN chunks c ON c.note_id = n.id
  WHERE n.deleted_at IS NULL AND n.superseded_by IS NULL
  GROUP BY n.id, n.lang
),
scored AS (
  SELECT qs.qid, d.id,
         ts_rank({tsv}, tsq.tq) AS r
  FROM queries qs
  CROSS JOIN docs d
  CROSS JOIN LATERAL (SELECT {tsq} AS tq) tsq
  WHERE tsq.tq <> ''::tsquery
    AND {tsv} @@ tsq.tq
),
ranked AS (
  SELECT qid, id, r,
         row_number() OVER (PARTITION BY qid ORDER BY r DESC, id) AS rk
  FROM scored
)
SELECT qid, rk, id, round(r::numeric, 4)
FROM ranked
WHERE rk <= 10
ORDER BY qid, rk;
"""


def run_variant(variant: str) -> dict[int, list[int]]:
    out = kbcommon.psql(variant_sql(variant), tuples_only=True, timeout=120)
    result: dict[int, list[int]] = {qid: [] for qid, *_ in QUERIES}
    for line in out.splitlines():
        if not line.strip():
            continue
        parts = line.split("|")
        qid, _rk, note_id = int(parts[0]), int(parts[1]), int(parts[2])
        result[qid].append(note_id)
    return result


def main() -> int:
    lines: list[str] = []
    kbcommon.ensure_container(log=lambda m: lines.append(m))
    lines.append("applied tests/fixture-schema.sql")
    kbcommon.psql_file(kbcommon.ROOT / "tests" / "fixture-schema.sql")
    lines.append("applied tests/seed.sql")
    kbcommon.psql_file(kbcommon.ROOT / "tests" / "seed.sql")

    res_a = run_variant("a")
    res_b = run_variant("b")

    lines.append("")
    lines.append("FR/EN lexical recall probe — recall@10 over seeded corpus (24 notes, 12 queries)")
    lines.append("variant (a) = per-language tsvector config (french/english on notes.lang)")
    lines.append("variant (b) = simple tsvector + unaccent")
    lines.append("")
    lines.append(f"{'qid':>3} {'lang':<4} {'query':<46} {'gold':<8} {'a_hits':<16} {'b_hits':<16} {'rec_a':<6} {'rec_b':<6}")
    tot_gold = tot_a = tot_b = 0
    for qid, lang, query, gold in QUERIES:
        top_a = res_a[qid]
        top_b = res_b[qid]
        hit_a = set(top_a) & gold
        hit_b = set(top_b) & gold
        rec_a = len(hit_a) / len(gold) if gold else 0.0
        rec_b = len(hit_b) / len(gold) if gold else 0.0
        tot_gold += len(gold)
        tot_a += len(hit_a)
        tot_b += len(hit_b)
        lines.append(
            f"{qid:>3} {lang:<4} {query[:46]:<46} {sorted(gold)!s:<8} "
            f"{top_a!s:<16} {top_b!s:<16} {rec_a:<6.2f} {rec_b:<6.2f}"
        )
    lines.append("")
    lines.append(f"micro-recall(a) = {tot_a}/{tot_gold} = {tot_a/tot_gold:.3f}")
    lines.append(f"micro-recall(b) = {tot_b}/{tot_gold} = {tot_b/tot_gold:.3f}")
    lines.append("")
    if tot_a > tot_b:
        winner = "a"
        lines.append("DECISION INPUT: variant (a) wins on measured recall -> adopt per-language tsvector config")
    elif tot_b > tot_a:
        winner = "b"
        lines.append("DECISION INPUT: variant (b) wins on measured recall -> adopt simple+unaccent")
    else:
        winner = "tie"
        lines.append("DECISION INPUT: tie -> tie-break documented in DECISION.md")
    lines.append(f"WINNER={winner}")

    text = "\n".join(lines) + "\n"
    (HERE / "probe_output.txt").write_text(text)
    print(text)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
