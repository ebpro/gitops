# knowledge-db (OPS-115)

Read-only PostgreSQL query functions over the knowledge store: hybrid search
(`kb_search`) and relation-neighbourhood traversal (`kb_related`), plus the
fixture schema, seed corpus, FR/EN recall probe and smoke harness that validate
them.

## Contents

| Path | Purpose |
|---|---|
| `migrations/001_kb_search_kb_related.sql` | Shipped SQL: `kb_search`, `kb_related`, and the three `kb_v_*` contract views |
| `tests/fixture-schema.sql` | Fixture DDL mirroring the OPS-114 schema v1 contract (dim=4 fixture only) |
| `tests/seed.sql` | 30-note seeded corpus used by the probe and the smoke harness (includes the deep chain 25..30) |
| `tests/smoke.sh` | Seven-check smoke harness (recall, AC1, AC2, hops guard, deleted-excluded, filters, k-clamp/vector) |
| `tests/output/` | Harness outputs (see `summary.txt` for the PASS/FAIL roll-up) |
| `probe/probe.py`, `probe/probe_output.txt`, `probe/DECISION.md` | FR/EN lexical recall probe and its recorded decision |

## Function signatures

Both functions are `LANGUAGE sql`, `STABLE`, and strictly read-only (SELECT
only — no DML, no session GUC changes, no planner/vector tuning; each pins
`search_path` via a function-level `SET`, which is not a session GUC).

### `kb_search`

```sql
kb_search(
  query              text,
  k                  int     DEFAULT 10,      -- clamped to 1..100
  filter_project     text    DEFAULT NULL,    -- exact match on notes.project
  filter_repo        text    DEFAULT NULL,    -- exact match on notes.repo
  filter_type        text    DEFAULT NULL,    -- exact match on notes.type
  filter_tag         text    DEFAULT NULL,    -- exact membership in notes.tags
  include_superseded boolean DEFAULT false,   -- see semantics below
  query_embedding    vector  DEFAULT NULL     -- optional query vector
)
```

- `k` is clamped with `GREATEST(1, LEAST(COALESCE(k, 10), 100))`.
- `query` blank or NULL disables the lexical and trigram signals (a vector-only
  call is still valid when `query_embedding` is supplied).
- Filters are exact matches; NULL means "any".
- **Deleted rows are always excluded** (`deleted_at IS NOT NULL` never
  participates).
- **Superseded rows** (`superseded_by IS NOT NULL`) are excluded by default and
  included only when `include_superseded => true`.
- `query_embedding` is optional; the cosine signal joins only chunks whose
  `vector_dims()` equals the query vector's dimension — **no embedding dimension
  is hardcoded**.
- Ranking is **Reciprocal Rank Fusion** in pure SQL (no BM25):
  `score = Σ 1/(60 + rank_i)` over three signals —
  1. tsvector lexical match (per-language config, `ts_rank` ordering),
  2. `pg_trgm` `word_similarity` over unaccented text, **gated at
     `word_similarity(unaccent(q), unaccent(doc)) >= 0.3`** (constant `trgm_min`
     in the `params` CTE — tunable by redefining the function, not a GUC),
  3. pgvector cosine distance (`<=>`) over chunk embeddings.
  A signal that does not match contributes 0. A candidate with no matching
  signal is not returned.
- Returns `note_id, project, repo, type, tags, lang, score, lexical_rank,
  trgm_rank, vector_rank`.
- **Query-plan note:** at the current corpus scale every signal is a full scan
  over candidates/chunks; there is no GIN/trgm index strategy and no ANN
  (pgvector HNSW/IVFFlat) index strategy yet. Index strategy is future work
  after OPS-114 owns the physical schema.
- Both functions pin `search_path = pg_catalog, public` with a function-level
  `SET` (not a session GUC).

### `kb_related`

```sql
kb_related(
  note_id bigint,
  hops    int DEFAULT 2   -- hard-clamped to 0..4
)
```

- `hops` is clamped with `LEAST(GREATEST(COALESCE(hops, 2), 0), 4)` — over-large
  values never raise, they behave as 4.
- A non-existent seed note returns empty.
- Walks `note_relations` (`provenance`, `depends`, `supersedes`) and
  `notes.superseded_by` **undirected**; `supersedes` edges are normalised to
  `edge_kind = 'superseded_by'`. Cycles are cut by a path array.
- Returns **one row per (note, path)** — a note reachable by multiple paths
  appears once per path (different `depth`/`via_note_id`). Columns: `id,
  depth` (0 = seed), `edge_kind`, `via_note_id`, `project, repo, type, tags,
  lang, superseded_by, deleted_at`.
- **Soft-deleted notes ARE traversed and returned** (M1 audit observation,
  kept by design): `kb_related` does not filter `deleted_at`; the column is
  exposed so callers can filter. Traversal semantics are purely relational.

### Bilingual lexical decision

The lexical signal selects its tsvector config per language (`french` for
`lang = 'fr'`, `english` otherwise). Per `probe/DECISION.md`, this is measured,
not chosen by fiat: `probe.py` ran 6 FR + 6 EN queries over the 24-note seeded
corpus and variant (a) (per-language config) scored **10/12 = 0.833**
micro-recall@10 against **6/12 = 0.500** for variant (b) (`simple` + `unaccent`),
winning on every query where stemming matters; `unaccent` remains installed and
feeds the pg_trgm signal only. Recorded output: `probe/probe_output.txt`
(`WINNER=a`).

## Schema-contract caveat (OPS-114)

The real **schema v1** belongs to sibling ticket **OPS-114 and is NOT merged
yet**. This directory's `tests/fixture-schema.sql` mirrors the documented OPS-114
contract — tables `notes`, `chunks`, `note_relations` with the columns listed in
the `OPS-114 SCHEMA CONTRACT BINDING` block at the top of
`migrations/001_kb_search_kb_related.sql`. The fixture's `vector(4)` embedding
dimension is **for tests only**; the shipped migration never hardcodes a
dimension.

To make reconciliation a single edit, the migration binds table/column names in
one place: the three views `kb_v_notes`, `kb_v_chunks`, `kb_v_note_relations`.
When OPS-114 lands, reconcile by editing only that block (or dropping the views
in favour of the real tables if the contract matches verbatim) — no function
body needs to change for a contract-conformant schema. This edit path applies
only while `001_` has not yet been applied to a live schema.

**Ordering precondition:** `001_kb_search_kb_related.sql` requires the OPS-114
schema (`notes`, `chunks`, `note_relations`) to exist first — OPS-114's schema
migration runs before OPS-115's function migration. If OPS-114 lands with
**semantic vocabulary differences** (e.g. different relation names or lang
codes, not just column names), reconciliation needs a **`002_` migration**,
not an edit of `001_` — never-edit-once-applied rule.

The `001_` migration naming anticipates **OPS-114 owning a V001 schema
migration**: OPS-115's `001_kb_search_kb_related.sql` is a forward-only
zero-padded sequence that creates only functions (+ the contract views), not
tables. If OPS-114 also ships a `001_`/`V001__` schema file, the two are
distinct migrations in sequence — OPS-114's schema runs first, then OPS-115's
`001_kb_search_kb_related.sql` applies on top of it (and its `CREATE OR REPLACE
VIEW` statements either confirm or adapt the contract columns). Never edit a
shipped file once applied; a later change adds `002_*.sql`.

## Running the tests

`tests/smoke.sh` resets the fixture schema + seed + migration, then runs seven
checks and writes deterministic outputs to `tests/output/`:
`a-recall.txt`, `b-ac1-superseded.txt`, `c-ac2-related.txt`, `d-hops-guard.txt`,
`e-deleted-excluded.txt`, `f-filters.txt`, `g-kclamp-vector.txt`, `summary.txt`.
Exit code 0 iff all checks pass. Committed SQL files are never edited by the
harness.

**Check (a) oracle:** `rg` is a **reference baseline**, not the oracle. The
oracle is the hand-labelled gold set (10 queries, one gold note id each, taken
from `probe.py`): a query passes iff the gold id appears in `kb_search`'s
top-10, independent of whether `rg` matched it. `rg_hit` is reported alongside
for comparison only.

Other checks: (b) AC1 superseded exclusion/inclusion; (c) AC2 chains; (d) hops
guard on the deep chain 25..30 from head 25 — `hops=99` == `hops=4` with
`max(depth) <= 4`, `hops=4` strictly fewer than the unclamped reachable set (5
< 6), `hops=0` and `hops=-1` return exactly the seed row (1 row each);
(e) soft-deleted note 20 never returned (default or `include_superseded=true`);
(f) `filter_project`/`filter_repo`/`filter_type`/`filter_tag` restrict results
and an unmatched filter returns 0 rows; (g) k-clamp (`k=0` → 1 row, `k=1000` →
≤ 100 rows), vector signal returns the seeded chunk's note, and a wrong-dimension
vector raises no error and yields no `vec` ranks.

Default invocation expects a container named `kb115-test` (image
`docker.io/pgvector/pgvector:pg17`, exposed on `127.0.0.1:55432`):

```bash
bash knowledge-db/tests/smoke.sh
```

Overridable variables:

- `KB_PSQL_CMD` — the psql invocation (default: `podman exec -i kb115-test psql
  -U postgres -d kb`). Host-side example from the harness header:

  ```bash
  KB_PSQL_CMD='psql -h 127.0.0.1 -p 55432 -U postgres -d kb' PGPASSWORD=test \
    bash knowledge-db/tests/smoke.sh
  ```

- `KB_CONTAINER` (default `kb115-test`), `KB_PGUSER` (`postgres`), `KB_PGDB`
  (`kb`), `KB_CORPUS_DIR` (`/tmp/kb115-corpus`), `KB_OUT_DIR` (default
  `knowledge-db/tests/output`).

Harness outputs are written under `tests/output/` on every run; read
`tests/output/summary.txt` for the current PASS/FAIL roll-up and each per-check
file for the evidence.
