#!/usr/bin/env bash
# OPS-115 M2 smoke harness — knowledge-db read-only query functions.
#
# Runs the seven milestone checks against the seeded fixture corpus and writes
# deterministic, trimmed outputs under knowledge-db/tests/output/:
#   a-recall.txt         recall smoke: rg -i over exported corpus vs kb_search top-10
#   b-ac1-superseded.txt AC1: superseded note excluded by default, included with
#                        include_superseded=true
#   c-ac2-related.txt    AC2: kb_related walks supersession/provenance chain (hops=2)
#   d-hops-guard.txt     hops guard on deep chain 25..30: clamped vs unclamped, hops=0/-1
#   e-deleted-excluded.txt deleted note 20 never returned (default and include_superseded)
#   f-filters.txt        filter_project/repo/type/tag restrict; unmatched filter -> 0 rows
#   g-kclamp-vector.txt  k clamp (0 -> 1, 1000 -> <=100); vector signal; wrong-dim safe
#   summary.txt          one line per check with PASS/FAIL
#
# The psql invocation lives in one variable (KB_PSQL_CMD) so the same harness
# runs in-container (default: podman exec kb115-test) or host-side:
#   KB_PSQL_CMD='psql -h 127.0.0.1 -p 55432 -U postgres -d kb' PGPASSWORD=test \
#     bash knowledge-db/tests/smoke.sh
#
# The harness resets the fixture schema + seed + migration before running so
# repeated invocations are deterministic. Committed SQL files are never edited.
# Exit code: 0 if every check passes, 1 otherwise (outputs are always written).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

KB_CONTAINER="${KB_CONTAINER:-kb115-test}"
KB_PGUSER="${KB_PGUSER:-postgres}"
KB_PGDB="${KB_PGDB:-kb}"
KB_PSQL_CMD="${KB_PSQL_CMD:-podman exec -i ${KB_CONTAINER} psql -U ${KB_PGUSER} -d ${KB_PGDB}}"
CORPUS_DIR="${KB_CORPUS_DIR:-/tmp/kb115-corpus}"
OUT_DIR="${KB_OUT_DIR:-${SCRIPT_DIR}/output}"

mkdir -p "$OUT_DIR"

# run_sql <sql>  -> tuples-only, '|' separated, ON_ERROR_STOP
run_sql() {
  printf '%s\n' "$1" | $KB_PSQL_CMD -X -tA -F '|' -v ON_ERROR_STOP=1 -P pager=off -f -
}

run_sql_tsv() {
  printf '%s\n' "$1" | $KB_PSQL_CMD -X -tA -F "$(printf '\t')" -v ON_ERROR_STOP=1 -P pager=off -f -
}

# run_sql_file <host-path> -> pipes the file through stdin so the same harness
# works when KB_PSQL_CMD is `podman exec ... psql` (host path is invisible to
# the container). The leading SQL comment echoes the source path for traceability.
run_sql_file() {
  { printf -- '-- file: %s\n' "$1"; cat -- "$1"; } \
    | $KB_PSQL_CMD -X -q -v ON_ERROR_STOP=1 -P pager=off -f -
}

# SQL single-quoted string literal
sql_lit() {
  printf "'%s'" "${1//\'/\'\'}"
}

# ---------------------------------------------------------------- fixture reset
run_sql "DROP TABLE IF EXISTS chunks, note_relations, notes CASCADE;" >/dev/null
run_sql_file "${ROOT_DIR}/tests/fixture-schema.sql"
run_sql_file "${ROOT_DIR}/tests/seed.sql"
run_sql_file "${ROOT_DIR}/migrations/001_kb_search_kb_related.sql"

FAILS=0
declare -a SUMMARY=()

# ------------------------------------------------------------------- check (a)
# Recall smoke vs rg. The corpus text exported is the default-searchable set
# (deleted_at IS NULL AND superseded_by IS NULL) — the same filter kb_search
# applies by default. Gold note ids are the hand-labelled sets from probe.py.
rm -rf "$CORPUS_DIR"
mkdir -p "$CORPUS_DIR"
run_sql_tsv "SELECT n.id, string_agg(c.text, ' ' ORDER BY c.ordinal)
             FROM notes n JOIN chunks c ON c.note_id = n.id
             WHERE n.deleted_at IS NULL AND n.superseded_by IS NULL
             GROUP BY n.id ORDER BY n.id;" > "${CORPUS_DIR}/.export.tsv"
while IFS=$'\t' read -r nid ntext; do
  [ -n "$nid" ] && printf '%s\n' "$ntext" > "${CORPUS_DIR}/note-${nid}.txt"
done < "${CORPUS_DIR}/.export.tsv"
rm -f "${CORPUS_DIR}/.export.tsv"
CORPUS_COUNT=$(find "$CORPUS_DIR" -name 'note-*.txt' | wc -l | tr -d ' ')

# qid|lang|query|gold(comma-separated)
QUERIES=(
  "1|fr|réconciliation argocd forcée|2"
  "2|fr|mot de passe postgresql refus rotation|3"
  "4|fr|sonde servicemonitor kyverno port métrique|8"
  "5|fr|jeton oauth woodpecker expiration|9"
  "6|fr|disque gelé montage lecture seule|21"
  "7|en|argocd application outofsync sync|1"
  "8|en|password authentication failed rotation postgresql|4"
  "10|en|kyverno servicemonitor zero target metric port|7"
  "11|en|woodpecker oauth token expiry pipeline|10"
  "12|en|vlan syn packets dropped port 443|19"
)

A_OUT="${OUT_DIR}/a-recall.txt"
{
  echo "check=a recall smoke — rg -i vs kb_search top-10"
  echo "corpus=${CORPUS_DIR} notes=${CORPUS_COUNT} (default-searchable: deleted_at IS NULL AND superseded_by IS NULL)"
  echo "format: qid=<id> lang=<fr|en> gold=[..] rg=[..] kb=[id:score,...] rg_hit=<yes|no> kb_hit=<yes|no> query=\"...\""
} > "$A_OUT"

KB_HITS=0
RG_HITS=0
for row in "${QUERIES[@]}"; do
  IFS='|' read -r qid lang q gold <<< "$row"
  # rg: OR of query terms, case-insensitive, file list -> note ids
  read -r -a terms <<< "$q"
  pattern=$(IFS='|'; echo "${terms[*]}")
  rg_out=$(rg -i -l -e "$pattern" "$CORPUS_DIR" 2>/dev/null || true)
  rg_ids=$(printf '%s\n' "$rg_out" | sed -n 's|.*/note-\([0-9]*\)\.txt$|\1|p' | sort -n | paste -sd, -)
  rg_ids="${rg_ids:-}"

  # kb_search top-10 ranked ids with scores
  kb_raw=$(run_sql "SELECT coalesce(string_agg(note_id::text || ':' || round(score::numeric, 4)::text, ',' ORDER BY score DESC, note_id), '(empty)') FROM kb_search($(sql_lit "$q"), 10);")
  if [ "$kb_raw" = "(empty)" ]; then
    kb_ids=""
    kb_disp="(empty)"
  else
    kb_ids=$(printf '%s' "$kb_raw" | sed 's/:[^,]*//g')
    kb_disp="$kb_raw"
  fi

  case ",${rg_ids}," in *",${gold},"*) rg_hit=yes; RG_HITS=$((RG_HITS+1)) ;; *) rg_hit=no ;; esac
  case ",${kb_ids}," in *",${gold},"*) kb_hit=yes; KB_HITS=$((KB_HITS+1)) ;; *) kb_hit=no ;; esac

  {
    echo "qid=${qid} lang=${lang} gold=[${gold}] rg=[${rg_ids}] kb=[${kb_disp}] rg_hit=${rg_hit} kb_hit=${kb_hit} query=\"${q}\""
  } >> "$A_OUT"
done
{
  echo "kb_hit=${KB_HITS}/${#QUERIES[@]} rg_hit=${RG_HITS}/${#QUERIES[@]}"
  if [ "$KB_HITS" -eq "${#QUERIES[@]}" ]; then echo "check_a=PASS"; else echo "check_a=FAIL"; fi
} >> "$A_OUT"
if [ "$KB_HITS" -eq "${#QUERIES[@]}" ]; then SUMMARY+=("a-recall: PASS kb_hit=${KB_HITS}/${#QUERIES[@]} rg_hit=${RG_HITS}/${#QUERIES[@]}"); else SUMMARY+=("a-recall: FAIL kb_hit=${KB_HITS}/${#QUERIES[@]} rg_hit=${RG_HITS}/${#QUERIES[@]}"); FAILS=$((FAILS+1)); fi

# ------------------------------------------------------------------- check (b)
# AC1: superseded note 13 (superseded_by=14) excluded by default, included with
# include_superseded=true.
AC1_QUERY="anonymous writes pact broker"
AC1_NOTE=13
sup_of=$(run_sql "SELECT coalesce(superseded_by::text, 'NULL') FROM notes WHERE id = ${AC1_NOTE};")
kb_default=$(run_sql "SELECT coalesce(string_agg(note_id::text || ':' || round(score::numeric, 4)::text, ',' ORDER BY score DESC, note_id), '(empty)') FROM kb_search($(sql_lit "$AC1_QUERY"), 10);")
kb_with=$(run_sql "SELECT coalesce(string_agg(note_id::text || ':' || round(score::numeric, 4)::text, ',' ORDER BY score DESC, note_id), '(empty)') FROM kb_search($(sql_lit "$AC1_QUERY"), 10, include_superseded => true);")

def_ids=""; [ "$kb_default" = "(empty)" ] || def_ids=$(printf '%s' "$kb_default" | sed 's/:[^,]*//g')
with_ids=""; [ "$kb_with" = "(empty)" ] || with_ids=$(printf '%s' "$kb_with" | sed 's/:[^,]*//g')
case ",${def_ids}," in *",${AC1_NOTE},"*) def_present=yes ;; *) def_present=no ;; esac
case ",${with_ids}," in *",${AC1_NOTE},"*) with_present=yes ;; *) with_present=no ;; esac

B_OUT="${OUT_DIR}/b-ac1-superseded.txt"
{
  echo "check=b AC1 superseded-note exclusion (note ${AC1_NOTE}, superseded_by=${sup_of})"
  echo "query=\"${AC1_QUERY}\" k=10"
  echo "default:            ids=[${def_ids}] raw=[${kb_default}] note${AC1_NOTE}_present=${def_present}"
  echo "include_superseded: ids=[${with_ids}] raw=[${kb_with}] note${AC1_NOTE}_present=${with_present}"
} > "$B_OUT"
if [ "$def_present" = "no" ] && [ "$with_present" = "yes" ]; then
  echo "check_b=PASS" >> "$B_OUT"; SUMMARY+=("b-ac1-superseded: PASS default_excluded=${def_present} include_present=${with_present}")
else
  echo "check_b=FAIL" >> "$B_OUT"; SUMMARY+=("b-ac1-superseded: FAIL default_excluded=${def_present} include_present=${with_present}"); FAILS=$((FAILS+1))
fi

# ------------------------------------------------------------------- check (c)
# AC2: kb_related walks the provenance chain 17->18->19 (depth 2) and the
# supersession edge 13->14 via notes.superseded_by.
rel17=$(run_sql "SELECT id || '|' || depth || '|' || edge_kind || '|' || coalesce(via_note_id::text, '-') FROM kb_related(17, 2);")
rel13=$(run_sql "SELECT id || '|' || depth || '|' || edge_kind || '|' || coalesce(via_note_id::text, '-') FROM kb_related(13, 2);")

has_18=$(printf '%s\n' "$rel17" | grep -c '^18|1|provenance|17$' || true)
has_19=$(printf '%s\n' "$rel17" | grep -c '^19|2|provenance|18$' || true)
has_14=$(printf '%s\n' "$rel13" | grep -c '^14|1|superseded_by|13$' || true)

C_OUT="${OUT_DIR}/c-ac2-related.txt"
{
  echo "check=c AC2 kb_related chain (hops=2)"
  echo "kb_related(17,2):"
  printf '%s\n' "$rel17" | sed 's/^/  /'
  echo "kb_related(13,2):"
  printf '%s\n' "$rel13" | sed 's/^/  /'
  echo "chain_17_18=${has_18} chain_18_19=${has_19} supersession_13_14=${has_14}"
} > "$C_OUT"
if [ "$has_18" -ge 1 ] && [ "$has_19" -ge 1 ] && [ "$has_14" -ge 1 ]; then
  echo "check_c=PASS" >> "$C_OUT"; SUMMARY+=("c-ac2-related: PASS chain17_19=yes supersession13_14=yes")
else
  echo "check_c=FAIL" >> "$C_OUT"; SUMMARY+=("c-ac2-related: FAIL chain17_18=${has_18} chain18_19=${has_19} supersession13_14=${has_14}"); FAILS=$((FAILS+1))
fi

# ------------------------------------------------------------------- check (d)
# Hops guard on the DEEP provenance chain 25->26->27->28->29->30 (5 edges,
# 6 nodes). From chain head 25:
#   - hops=99 is hard-clamped to 4: count == hops=4, max(depth) <= 4, ids equal;
#   - hops=4 truncates: it reaches 5 of the 6 nodes, strictly fewer than the
#     UNCLAMPED equivalent (inline recursive walk with no hop limit, which
#     reaches all 6 distinct nodes);
#   - hops=0 and hops=-1 return exactly the seed row only (1 row each, equal).
# The original 17-based clamp check is kept as well.
guard=$(run_sql "WITH RECURSIVE unclamped(id, depth, path) AS (
  SELECT n.id, 0, ARRAY[n.id] FROM notes n WHERE n.id = 25
  UNION ALL
  SELECT e.to_id, u.depth + 1, u.path || e.to_id
  FROM unclamped u
  JOIN (
    SELECT r.from_note AS from_id, r.to_note AS to_id FROM note_relations r
    UNION ALL SELECT r.to_note, r.from_note FROM note_relations r
    UNION ALL SELECT n.id, n.superseded_by FROM notes n WHERE n.superseded_by IS NOT NULL
    UNION ALL SELECT n.superseded_by, n.id FROM notes n WHERE n.superseded_by IS NOT NULL
  ) e ON e.from_id = u.id
  WHERE NOT (e.to_id = ANY (u.path))
)
SELECT
  (SELECT count(*) FROM kb_related(25, 99)),
  (SELECT count(*) FROM kb_related(25, 4)),
  (SELECT coalesce(max(depth), -1) FROM kb_related(25, 99)),
  (SELECT coalesce(max(depth), -1) FROM kb_related(25, 4)),
  ((SELECT array_agg(id ORDER BY id) FROM kb_related(25, 99)) =
   (SELECT array_agg(id ORDER BY id) FROM kb_related(25, 4))),
  (SELECT count(DISTINCT id) FROM unclamped),
  (SELECT count(*) FROM kb_related(25, 0)),
  (SELECT count(*) FROM kb_related(25, -1)),
  (SELECT coalesce(string_agg(id::text || ':' || depth::text, ',' ORDER BY depth, id), '(empty)') FROM kb_related(25, 99)),
  (SELECT coalesce(string_agg(id::text || ':' || depth::text, ',' ORDER BY depth, id), '(empty)') FROM kb_related(25, 4)),
  (SELECT coalesce(string_agg(id::text || ':' || depth::text, ',' ORDER BY depth, id), '(empty)') FROM kb_related(25, 0)),
  (SELECT coalesce(string_agg(id::text || ':' || depth::text, ',' ORDER BY depth, id), '(empty)') FROM kb_related(25, -1));")
IFS='|' read -r c99 c4 d99 d4 eq total c0 cm1 ids99 ids4 ids0 idsm1 <<< "$guard"
eq_yes=no; [ "$eq" = "t" ] && eq_yes=yes
lt_total=no; [ "$c4" -lt "$total" ] 2>/dev/null && lt_total=yes
neg_eq=no; [ "$cm1" = "$c0" ] && neg_eq=yes
depth_ok=no; [ "$d99" -le 4 ] 2>/dev/null && [ "$d4" -le 4 ] && depth_ok=yes

guard17=$(run_sql "SELECT
  (SELECT count(*) FROM kb_related(17, 99)),
  (SELECT count(*) FROM kb_related(17, 4)),
  ((SELECT array_agg(id ORDER BY id) FROM kb_related(17, 99)) =
   (SELECT array_agg(id ORDER BY id) FROM kb_related(17, 4)));")
IFS='|' read -r c17_99 c17_4 eq17 <<< "$guard17"
eq17_yes=no; [ "$eq17" = "t" ] && eq17_yes=yes

D_OUT="${OUT_DIR}/d-hops-guard.txt"
{
  echo "check=d hops guard on deep chain 25..30 from head 25 (unclamped vs clamped)"
  echo "count_99=${c99} count_4=${c4} maxdepth_99=${d99} maxdepth_4=${d4} ids_equal=${eq_yes}"
  echo "unclamped_reachable=${total} hops4_strictly_lt_unclamped=${lt_total} depth_le_4=${depth_ok}"
  echo "count_0=${c0} count_neg1=${cm1} neg1_equals_0=${neg_eq}"
  echo "ids_99=[${ids99}]"
  echo "ids_4=[${ids4}]"
  echo "ids_0=[${ids0}]"
  echo "ids_neg1=[${idsm1}]"
  echo "check17: count_99=${c17_99} count_4=${c17_4} ids_equal=${eq17_yes}"
} > "$D_OUT"
if [ "$c99" = "$c4" ] && [ "$eq_yes" = "yes" ] && [ "$depth_ok" = "yes" ] \
   && [ "$lt_total" = "yes" ] && [ "$c0" = "1" ] && [ "$neg_eq" = "yes" ] \
   && [ "$c17_99" = "$c17_4" ] && [ "$eq17_yes" = "yes" ]; then
  echo "check_d=PASS" >> "$D_OUT"; SUMMARY+=("d-hops-guard: PASS chain25_30 count_99=${c99} count_4=${c4} unclamped=${total} count_0=${c0} neg1_equals_0=${neg_eq} ids_equal=${eq_yes}")
else
  echo "check_d=FAIL" >> "$D_OUT"; SUMMARY+=("d-hops-guard: FAIL count_99=${c99} count_4=${c4} maxdepth_99=${d99} maxdepth_4=${d4} unclamped=${total} lt_total=${lt_total} count_0=${c0} neg1_equals_0=${neg_eq} ids_equal=${eq_yes} check17=${eq17_yes}"); FAILS=$((FAILS+1))
fi

# ------------------------------------------------------------------- check (e)
# Deleted-always-excluded: a query lexical-matching soft-deleted note 20
# (seed.sql: 'Draft: purge the frozen disk mount. Soft-deleted scratch note...')
# must never return note 20 — neither with default filters nor with
# include_superseded=true (deleted_at IS NOT NULL always excludes). The same
# words also match live note 22 so the result set is non-empty (non-vacuous).
DEL_QUERY="frozen disk mount"
DEL_NOTE=20
e_default=$(run_sql "SELECT coalesce(string_agg(note_id::text || ':' || round(score::numeric, 4)::text, ',' ORDER BY score DESC, note_id), '(empty)') FROM kb_search($(sql_lit "$DEL_QUERY"), 100);")
e_with=$(run_sql "SELECT coalesce(string_agg(note_id::text || ':' || round(score::numeric, 4)::text, ',' ORDER BY score DESC, note_id), '(empty)') FROM kb_search($(sql_lit "$DEL_QUERY"), 100, include_superseded => true);")
e_def_ids=""; [ "$e_default" = "(empty)" ] || e_def_ids=$(printf '%s' "$e_default" | sed 's/:[^,]*//g')
e_with_ids=""; [ "$e_with" = "(empty)" ] || e_with_ids=$(printf '%s' "$e_with" | sed 's/:[^,]*//g')
case ",${e_def_ids}," in *",${DEL_NOTE},"*) edef_present=yes ;; *) edef_present=no ;; esac
case ",${e_with_ids}," in *",${DEL_NOTE},"*) ewith_present=yes ;; *) ewith_present=no ;; esac
edef_n=0; [ -z "$e_def_ids" ] || edef_n=$(printf '%s' "$e_def_ids" | tr ',' '\n' | grep -c . || true)
ewith_n=0; [ -z "$e_with_ids" ] || ewith_n=$(printf '%s' "$e_with_ids" | tr ',' '\n' | grep -c . || true)

E_OUT="${OUT_DIR}/e-deleted-excluded.txt"
{
  echo "check=e deleted-always-excluded (note ${DEL_NOTE}, deleted_at IS NOT NULL)"
  echo "query=\"${DEL_QUERY}\" k=100"
  echo "default:            rows=${edef_n} ids=[${e_def_ids}] note${DEL_NOTE}_present=${edef_present} raw=[${e_default}]"
  echo "include_superseded: rows=${ewith_n} ids=[${e_with_ids}] note${DEL_NOTE}_present=${ewith_present} raw=[${e_with}]"
} > "$E_OUT"
if [ "$edef_present" = "no" ] && [ "$ewith_present" = "no" ] && [ "$edef_n" -gt 0 ] && [ "$ewith_n" -gt 0 ]; then
  echo "check_e=PASS" >> "$E_OUT"; SUMMARY+=("e-deleted-excluded: PASS default_rows=${edef_n} include_rows=${ewith_n} note${DEL_NOTE}_present=no")
else
  echo "check_e=FAIL" >> "$E_OUT"; SUMMARY+=("e-deleted-excluded: FAIL default_rows=${edef_n} include_rows=${ewith_n} default_present=${edef_present} include_present=${ewith_present}"); FAILS=$((FAILS+1))
fi

# ------------------------------------------------------------------- check (f)
# Filters: query "argocd sync" matches notes 1,2 (both project=gitops,
# repo=ebpro/gitops, type=runbook, tag argocd). Each positive filter returns
# only matching rows; mismatched / unknown filters return 0 rows.
FILT_QUERY="argocd sync"
f_row=$(run_sql "SELECT
  (SELECT count(*) FROM kb_search($(sql_lit "$FILT_QUERY"), 100, filter_project => 'gitops')),
  (SELECT count(*) FROM kb_search($(sql_lit "$FILT_QUERY"), 100, filter_project => 'gitops') WHERE project <> 'gitops'),
  (SELECT count(*) FROM kb_search($(sql_lit "$FILT_QUERY"), 100, filter_project => 'no-such-project')),
  (SELECT count(*) FROM kb_search($(sql_lit "$FILT_QUERY"), 100, filter_project => 'teaching')),
  (SELECT count(*) FROM kb_search($(sql_lit "$FILT_QUERY"), 100, filter_repo => 'ebpro/gitops')),
  (SELECT count(*) FROM kb_search($(sql_lit "$FILT_QUERY"), 100, filter_repo => 'ebpro/gitops') WHERE repo <> 'ebpro/gitops')),
  (SELECT count(*) FROM kb_search($(sql_lit "$FILT_QUERY"), 100, filter_repo => 'no-such-repo')),
  (SELECT count(*) FROM kb_search($(sql_lit "$FILT_QUERY"), 100, filter_type => 'runbook')),
  (SELECT count(*) FROM kb_search($(sql_lit "$FILT_QUERY"), 100, filter_type => 'runbook') WHERE type <> 'runbook')),
  (SELECT count(*) FROM kb_search($(sql_lit "$FILT_QUERY"), 100, filter_type => 'no-such-type')),
  (SELECT count(*) FROM kb_search($(sql_lit "$FILT_QUERY"), 100, filter_type => 'incident')),
  (SELECT count(*) FROM kb_search($(sql_lit "$FILT_QUERY"), 100, filter_tag => 'argocd')),
  (SELECT count(*) FROM kb_search($(sql_lit "$FILT_QUERY"), 100, filter_tag => 'argocd') WHERE NOT ('argocd' = ANY (tags))),
  (SELECT count(*) FROM kb_search($(sql_lit "$FILT_QUERY"), 100, filter_tag => 'no-such-tag')),
  (SELECT coalesce(string_agg(note_id::text, ',' ORDER BY note_id), '(empty)') FROM kb_search($(sql_lit "$FILT_QUERY"), 100));")
IFS='|' read -r fp_n fp_bad fp_zero fp_teach fr_n fr_bad fr_zero \
  ft_n ft_bad ft_zero ft_incident tg_n tg_bad tg_zero f_ids <<< "$f_row"

f_ok=yes
[ "$fp_n" -gt 0 ] || f_ok=no; [ "$fp_bad" -eq 0 ] || f_ok=no
[ "$fp_zero" -eq 0 ] || f_ok=no; [ "$fp_teach" -eq 0 ] || f_ok=no
[ "$fr_n" -gt 0 ] || f_ok=no; [ "$fr_bad" -eq 0 ] || f_ok=no
[ "$fr_zero" -eq 0 ] || f_ok=no
[ "$ft_n" -gt 0 ] || f_ok=no; [ "$ft_bad" -eq 0 ] || f_ok=no
[ "$ft_zero" -eq 0 ] || f_ok=no; [ "$ft_incident" -eq 0 ] || f_ok=no
[ "$tg_n" -gt 0 ] || f_ok=no; [ "$tg_bad" -eq 0 ] || f_ok=no
[ "$tg_zero" -eq 0 ] || f_ok=no

F_OUT="${OUT_DIR}/f-filters.txt"
{
  echo "check=f filters (query=\"${FILT_QUERY}\" k=100; unfiltered ids=[${f_ids}])"
  echo "filter_project=gitops: rows=${fp_n} nonmatching=${fp_bad}; project=no-such-project rows=${fp_zero}; project=teaching rows=${fp_teach}"
  echo "filter_repo=ebpro/gitops: rows=${fr_n} nonmatching=${fr_bad}; repo=no-such-repo rows=${fr_zero}"
  echo "filter_type=runbook: rows=${ft_n} nonmatching=${ft_bad}; type=no-such-type rows=${ft_zero}; type=incident rows=${ft_incident}"
  echo "filter_tag=argocd: rows=${tg_n} nonmatching=${tg_bad}; tag=no-such-tag rows=${tg_zero}"
} > "$F_OUT"
if [ "$f_ok" = "yes" ]; then
  echo "check_f=PASS" >> "$F_OUT"; SUMMARY+=("f-filters: PASS project=${fp_n} repo=${fr_n} type=${ft_n} tag=${tg_n} unmatched=0")
else
  echo "check_f=FAIL" >> "$F_OUT"; SUMMARY+=("f-filters: FAIL p=${fp_n}/${fp_bad}/${fp_zero}/${fp_teach} r=${fr_n}/${fr_bad}/${fr_zero} t=${ft_n}/${ft_bad}/${ft_zero}/${ft_incident} g=${tg_n}/${tg_bad}/${tg_zero}"); FAILS=$((FAILS+1))
fi

# ------------------------------------------------------------------- check (g)
# k-clamp + vector signal:
#   - kb_search(q, 0)  clamps k to 1 -> exactly 1 row;
#   - kb_search(q, 1000) clamps k to 100 -> <= 100 rows;
#   - a vector call with query_embedding equal to seeded chunk 101's embedding
#     (note 1) returns note 1 with a vector_rank;
#   - a wrong-dimension vector '[1,2]' raises NO error and returns results with
#     no vec ranks (dimension-agnostic join skips mismatched chunks).
GQ="argocd sync"
g_k0=$(run_sql "SELECT count(*) FROM kb_search($(sql_lit "$GQ"), 0);")
g_k1000=$(run_sql "SELECT count(*) FROM kb_search($(sql_lit "$GQ"), 1000);")
g_vec_disp=$(run_sql "SELECT coalesce(string_agg(note_id::text || ':' || coalesce(vector_rank::text, '-'), ',' ORDER BY score DESC, note_id), '(empty)') FROM kb_search(query => NULL::text, k => 10, query_embedding => '[0.90,0.05,0.02,0.03]'::vector);")
g_vec_hit=$(run_sql "SELECT count(*) FROM kb_search(query => NULL::text, k => 10, query_embedding => '[0.90,0.05,0.02,0.03]'::vector) WHERE note_id = 1 AND vector_rank IS NOT NULL;")
g_bad=$(run_sql "SELECT count(*) || '|' || count(*) FILTER (WHERE vector_rank IS NOT NULL) FROM kb_search(query => $(sql_lit "$GQ"), k => 10, query_embedding => '[1,2]'::vector);")
IFS='|' read -r g_bad_n g_bad_vec <<< "$g_bad"

g_ok=yes
[ "$g_k0" = "1" ] || g_ok=no
[ "$g_k1000" -le 100 ] || g_ok=no; [ "$g_k1000" -ge 1 ] || g_ok=no
[ "$g_vec_hit" -ge 1 ] || g_ok=no
[ "$g_bad_n" -ge 1 ] || g_ok=no; [ "$g_bad_vec" -eq 0 ] || g_ok=no

G_OUT="${OUT_DIR}/g-kclamp-vector.txt"
{
  echo "check=g k-clamp + vector signal (q=\"${GQ}\")"
  echo "k=0: rows=${g_k0} (expect 1)"
  echo "k=1000: rows=${g_k1000} (expect <= 100, >= 1)"
  echo "vector=chunk101[0.90,0.05,0.02,0.03]: note1_ranked=${g_vec_hit} top=[${g_vec_disp}]"
  echo "wrong-dim vector '[1,2]': rows=${g_bad_n} vec_ranks_present=${g_bad_vec} (no error expected)"
} > "$G_OUT"
if [ "$g_ok" = "yes" ]; then
  echo "check_g=PASS" >> "$G_OUT"; SUMMARY+=("g-kclamp-vector: PASS k0=${g_k0} k1000=${g_k1000} vec_hit=${g_vec_hit} baddim_rows=${g_bad_n} baddim_vec=${g_bad_vec}")
else
  echo "check_g=FAIL" >> "$G_OUT"; SUMMARY+=("g-kclamp-vector: FAIL k0=${g_k0} k1000=${g_k1000} vec_hit=${g_vec_hit} baddim_rows=${g_bad_n} baddim_vec=${g_bad_vec}"); FAILS=$((FAILS+1))
fi

# --------------------------------------------------------------------- summary
{
  for line in "${SUMMARY[@]}"; do echo "$line"; done
  echo "overall=$( [ "$FAILS" -eq 0 ] && echo PASS || echo FAIL )"
} > "${OUT_DIR}/summary.txt"
cat "${OUT_DIR}/summary.txt"
exit "$( [ "$FAILS" -eq 0 ] && echo 0 || echo 1 )"
