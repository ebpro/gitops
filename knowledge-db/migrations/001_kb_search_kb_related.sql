-- OPS-115 — knowledge-db read-only query functions
-- File: migrations/001_kb_search_kb_related.sql
--
-- Naming rationale: zero-padded 3-digit forward-only sequence, one file per
-- shipped change; never edited once applied — a later change adds 002_*.sql.
--
-- Preconditions: PostgreSQL 17/18 with extensions vector (pgvector), pg_trgm,
-- unaccent (all three are present in cloudnative-pg/postgresql:18.4-system-trixie).
-- Creates: kb_search(...) and kb_related(...) — both LANGUAGE sql, STABLE,
-- strictly read-only (SELECT only: no DML, no session GUC, no planner/vector
-- tuning). Both functions pin search_path at the function level
-- (SET search_path = pg_catalog, public), which is a per-function setting, not
-- a session GUC.
-- No embedding dimension is hardcoded: dimension is derived from vector_dims()
-- and from notes.dim rows at call time.
--
-- Bilingual lexical choice: per-language tsvector config (french for
-- lang='fr', english for lang='en'), selected by the measured FR/EN recall
-- probe (see probe/DECISION.md and probe/probe_output.txt; variant (a)
-- 0.833 vs variant (b) 0.500 micro-recall@10).

BEGIN;

-- ============================================================================
-- OPS-114 SCHEMA CONTRACT BINDING — the ONLY place table/column names live.
-- The real OPS-114 schema v1 is not merged yet; the functions below reference
-- these views only. When OPS-114 lands, reconcile by editing this block alone.
-- Contract columns:
--   notes(id, project, repo, type, tags, lang, content_hash, superseded_by,
--         deleted_at, commit_sha, embedding_model, dim)
--   chunks(id, note_id, ordinal, text, embedding)
--   note_relations(from_note, to_note, relation)  -- provenance/supersedes/depends
-- ============================================================================
CREATE OR REPLACE VIEW kb_v_notes AS
SELECT
  id, project, repo, type, tags, lang, content_hash,
  superseded_by, deleted_at, commit_sha, embedding_model, dim
FROM notes;

CREATE OR REPLACE VIEW kb_v_chunks AS
SELECT id, note_id, ordinal, text, embedding
FROM chunks;

CREATE OR REPLACE VIEW kb_v_note_relations AS
SELECT from_note, to_note, relation
FROM note_relations;

-- ============================================================================
-- kb_search — hybrid RRF search over the knowledge store (read-only)
--
-- Parameters:
--   query              text     free-text query; blank/NULL disables the
--                               lexical and trigram signals
--   k                  int      result count, clamped to 1..100 (default 10)
--   filter_project     text     exact match on notes.project (NULL = any)
--   filter_repo        text     exact match on notes.repo    (NULL = any)
--   filter_type        text     exact match on notes.type    (NULL = any)
--   filter_tag         text     exact membership in notes.tags (NULL = any)
--   include_superseded boolean  false (default) excludes notes with
--                               superseded_by IS NOT NULL; notes with
--                               deleted_at IS NOT NULL are ALWAYS excluded
--   query_embedding    vector   optional query vector; the cosine signal joins
--                               only chunks whose vector_dims() equals the
--                               query's (never a hardcoded dimension)
--
-- Signals fused with Reciprocal Rank Fusion, pure SQL, no BM25:
--   score = sum over signals of 1 / (60 + rank_i)
--   rank_1 = tsvector lexical match (per-language config, ts_rank ordering)
--   rank_2 = pg_trgm word_similarity over unaccented text
--   rank_3 = pgvector cosine distance (<=>) over chunk embeddings
-- A signal that does not match contributes nothing (its 1/(60+rank) term is 0).
--
-- Trigram threshold: the trgm signal is gated at
-- word_similarity(unaccent(q), unaccent(doc)) >= 0.3 (constant `trgm_min` in
-- the params CTE). This is a tunable-by-redefinition constant, NOT a GUC:
-- change the literal in params and re-apply the function to retune.
-- ============================================================================
CREATE OR REPLACE FUNCTION kb_search(
  query text,
  k int DEFAULT 10,
  filter_project text DEFAULT NULL,
  filter_repo text DEFAULT NULL,
  filter_type text DEFAULT NULL,
  filter_tag text DEFAULT NULL,
  include_superseded boolean DEFAULT false,
  query_embedding vector DEFAULT NULL
)
RETURNS TABLE (
  note_id bigint,
  project text,
  repo text,
  type text,
  tags text[],
  lang text,
  score double precision,
  lexical_rank int,
  trgm_rank int,
  vector_rank int
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, public
AS $fn$
WITH params AS (
  SELECT
    GREATEST(1, LEAST(COALESCE(k, 10), 100)) AS k,
    COALESCE(include_superseded, false) AS inc_sup,
    NULLIF(btrim(COALESCE(query, '')), '') AS q,
    query_embedding AS qe,
    -- trgm threshold: tunable-by-redefinition constant, NOT a GUC
    0.3::double precision AS trgm_min
),
candidates AS (
  SELECT
    n.id, n.project, n.repo, n.type, n.tags, n.lang,
    COALESCE(string_agg(ch.text, E'\n' ORDER BY ch.ordinal), '') AS doc_text
  FROM kb_v_notes n
  LEFT JOIN kb_v_chunks ch ON ch.note_id = n.id
  CROSS JOIN params p
  WHERE n.deleted_at IS NULL
    AND (p.inc_sup OR n.superseded_by IS NULL)
    AND (filter_project IS NULL OR n.project = filter_project)
    AND (filter_repo IS NULL OR n.repo = filter_repo)
    AND (filter_type IS NULL OR n.type = filter_type)
    AND (filter_tag IS NULL OR filter_tag = ANY (n.tags))
  GROUP BY n.id, n.project, n.repo, n.type, n.tags, n.lang
),
-- signal 1: lexical tsvector match (per-language config, measured decision)
lex_scored AS (
  SELECT c.id, ts_rank(tsv.v, lexq.tq) AS r
  FROM candidates c
  CROSS JOIN params p
  CROSS JOIN LATERAL (
    SELECT to_tsvector(
             CASE WHEN c.lang = 'fr' THEN 'french'::regconfig ELSE 'english'::regconfig END,
             c.doc_text) AS v
  ) tsv
  CROSS JOIN LATERAL (
    SELECT plainto_tsquery(
             CASE WHEN c.lang = 'fr' THEN 'french'::regconfig ELSE 'english'::regconfig END,
             p.q) AS tq
  ) lexq
  WHERE p.q IS NOT NULL
    AND lexq.tq <> ''::tsquery
    AND tsv.v @@ lexq.tq
),
lex AS (
  SELECT id, row_number() OVER (ORDER BY r DESC, id) AS rk
  FROM lex_scored
  WHERE r > 0
),
-- signal 2: pg_trgm similarity (unaccented, word-window similarity)
trgm_scored AS (
  SELECT c.id, word_similarity(unaccent(p.q), unaccent(c.doc_text)) AS s
  FROM candidates c
  CROSS JOIN params p
  WHERE p.q IS NOT NULL
    AND c.doc_text <> ''
),
trgm AS (
  SELECT t.id, row_number() OVER (ORDER BY t.s DESC, t.id) AS rk
  FROM trgm_scored t
  CROSS JOIN params p
  WHERE t.s >= p.trgm_min
),
-- signal 3: vector cosine distance over chunk embeddings (dimension-agnostic)
vec_scored AS (
  SELECT ch.note_id AS id, MIN(ch.embedding <=> p.qe) AS d
  FROM kb_v_chunks ch
  JOIN candidates c ON c.id = ch.note_id
  CROSS JOIN params p
  WHERE p.qe IS NOT NULL
    AND vector_dims(ch.embedding) = vector_dims(p.qe)
  GROUP BY ch.note_id
),
vec AS (
  SELECT id, row_number() OVER (ORDER BY d ASC, id) AS rk
  FROM vec_scored
  WHERE d IS NOT NULL
)
SELECT
  c.id AS note_id,
  c.project,
  c.repo,
  c.type,
  c.tags,
  c.lang,
  (COALESCE(1.0 / (60 + lex.rk), 0)
   + COALESCE(1.0 / (60 + trgm.rk), 0)
   + COALESCE(1.0 / (60 + vec.rk), 0))::double precision AS score,
  lex.rk::int AS lexical_rank,
  trgm.rk::int AS trgm_rank,
  vec.rk::int AS vector_rank
FROM candidates c
CROSS JOIN params p
LEFT JOIN lex ON lex.id = c.id
LEFT JOIN trgm ON trgm.id = c.id
LEFT JOIN vec ON vec.id = c.id
WHERE lex.rk IS NOT NULL OR trgm.rk IS NOT NULL OR vec.rk IS NOT NULL
ORDER BY score DESC, c.id
LIMIT (SELECT p2.k FROM params p2);
$fn$;

-- ============================================================================
-- kb_related — relation neighbourhood of a note (read-only, STABLE)
--
-- Parameters:
--   note_id bigint  seed note (non-existent seed -> empty result)
--   hops    int     traversal depth, HARD-CLAMPED to 0..4 via
--                   LEAST(GREATEST(COALESCE(hops, 2), 0), 4) — over-large
--                   values do not raise; they behave as 4.
--
-- Walks note_relations (provenance / depends / supersedes) and
-- notes.superseded_by undirected: the supersession/provenance chain is
-- returned regardless of edge direction. Edge kinds are normalised so
-- 'supersedes' reports as 'superseded_by'. Cycles are cut by a path array.
-- Returns one row per reached note: id, depth (0 = seed), edge_kind, the
-- parent note id it was reached from (via_note_id), and note metadata.
-- ============================================================================
CREATE OR REPLACE FUNCTION kb_related(
  note_id bigint,
  hops int DEFAULT 2
)
RETURNS TABLE (
  id bigint,
  depth int,
  edge_kind text,
  via_note_id bigint,
  project text,
  repo text,
  type text,
  tags text[],
  lang text,
  superseded_by bigint,
  deleted_at timestamptz
)
LANGUAGE sql
STABLE
SET search_path = pg_catalog, public
AS $fn$
WITH RECURSIVE
params AS (
  SELECT LEAST(GREATEST(COALESCE(hops, 2), 0), 4) AS max_hops
),
edges AS (
  SELECT DISTINCT from_id, to_id, kind
  FROM (
    -- declared relations, both directions
    SELECT r.from_note AS from_id, r.to_note AS to_id,
           CASE r.relation WHEN 'supersedes' THEN 'superseded_by' ELSE r.relation END AS kind
    FROM kb_v_note_relations r
    UNION ALL
    SELECT r.to_note, r.from_note,
           CASE r.relation WHEN 'supersedes' THEN 'superseded_by' ELSE r.relation END
    FROM kb_v_note_relations r
    UNION ALL
    -- supersession carried on the note row, both directions
    SELECT n.id, n.superseded_by, 'superseded_by'
    FROM kb_v_notes n
    WHERE n.superseded_by IS NOT NULL
    UNION ALL
    SELECT n.superseded_by, n.id, 'superseded_by'
    FROM kb_v_notes n
    WHERE n.superseded_by IS NOT NULL
  ) u
),
walk AS (
  SELECT n.id AS id, 0 AS depth, 'seed'::text AS edge_kind,
         NULL::bigint AS via_note_id, ARRAY[n.id] AS path
  FROM kb_v_notes n
  WHERE n.id = note_id
  UNION ALL
  SELECT e.to_id, w.depth + 1, e.kind, w.id, w.path || e.to_id
  FROM walk w
  JOIN edges e ON e.from_id = w.id
  CROSS JOIN params p
  WHERE w.depth < p.max_hops
    AND NOT (e.to_id = ANY (w.path))
)
SELECT
  w.id,
  w.depth,
  w.edge_kind,
  w.via_note_id,
  n.project,
  n.repo,
  n.type,
  n.tags,
  n.lang,
  n.superseded_by,
  n.deleted_at
FROM walk w
JOIN kb_v_notes n ON n.id = w.id
ORDER BY w.depth, w.id;
$fn$;

COMMIT;
