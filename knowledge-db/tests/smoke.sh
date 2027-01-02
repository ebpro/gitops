#!/usr/bin/env bash
# OPS-115 M2 smoke harness — knowledge-db read-only query functions.
#
# Runs the four milestone checks against the seeded fixture corpus and writes
# deterministic, trimmed outputs under knowledge-db/tests/output/:
#   a-recall.txt         recall smoke: rg -i over exported corpus vs kb_search top-10
#   b-ac1-superseded.txt AC1: superseded note excluded by default, included with
#                        include_superseded=true
#   c-ac2-related.txt    AC2: kb_related walks supersession/provenance chain (hops=2)
#   d-hops-guard.txt     hops guard: kb_related(id,99) row count == kb_related(id,4)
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
# Hops guard: kb_related(17,99) is hard-clamped to 4 -> same rows as hops=4.
guard=$(run_sql "SELECT
  (SELECT count(*) FROM kb_related(17, 99)),
  (SELECT count(*) FROM kb_related(17, 4)),
  (SELECT coalesce(max(depth), -1) FROM kb_related(17, 99)),
  (SELECT coalesce(max(depth), -1) FROM kb_related(17, 4)),
  ((SELECT array_agg(id ORDER BY id) FROM kb_related(17, 99)) =
   (SELECT array_agg(id ORDER BY id) FROM kb_related(17, 4)));")
IFS='|' read -r c99 c4 d99 d4 eq <<< "$guard"
eq_yes=no; [ "$eq" = "t" ] && eq_yes=yes

D_OUT="${OUT_DIR}/d-hops-guard.txt"
{
  echo "check=d hops guard kb_related(17,99) vs kb_related(17,4)"
  echo "count_99=${c99} count_4=${c4} maxdepth_99=${d99} maxdepth_4=${d4} ids_equal=${eq_yes}"
} > "$D_OUT"
if [ "$c99" = "$c4" ] && [ "$eq_yes" = "yes" ]; then
  echo "check_d=PASS" >> "$D_OUT"; SUMMARY+=("d-hops-guard: PASS count_99=${c99} count_4=${c4} ids_equal=${eq_yes}")
else
  echo "check_d=FAIL" >> "$D_OUT"; SUMMARY+=("d-hops-guard: FAIL count_99=${c99} count_4=${c4} ids_equal=${eq_yes}"); FAILS=$((FAILS+1))
fi

# --------------------------------------------------------------------- summary
{
  for line in "${SUMMARY[@]}"; do echo "$line"; done
  echo "overall=$( [ "$FAILS" -eq 0 ] && echo PASS || echo FAIL )"
} > "${OUT_DIR}/summary.txt"
cat "${OUT_DIR}/summary.txt"
exit "$( [ "$FAILS" -eq 0 ] && echo 0 || echo 1 )"
