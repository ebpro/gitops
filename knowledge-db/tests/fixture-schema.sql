-- knowledge-db test fixture schema
--
-- Mirrors OPS-114 schema v1 contract — reconcile when OPS-114 lands.
--
-- Tables: notes + chunks + note_relations (relation edges: provenance,
-- supersedes, depends). Extensions only: vector, pg_trgm, unaccent.
--
-- Fixture embedding dimension is 4 for tests ONLY. Shipped migration SQL
-- never hardcodes a dimension (dimension is always read from data /
-- vector_dims()). Do NOT copy the vector(4) type into production DDL.

CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS unaccent;

CREATE TABLE notes (
  id              bigint PRIMARY KEY,
  project         text NOT NULL,
  repo            text NOT NULL,
  type            text NOT NULL,
  tags            text[] NOT NULL DEFAULT '{}',
  lang            text NOT NULL CHECK (lang IN ('fr', 'en')),
  content_hash    text NOT NULL,
  superseded_by   bigint REFERENCES notes(id),
  deleted_at      timestamptz,
  commit_sha      text NOT NULL,
  embedding_model text NOT NULL,
  dim             int NOT NULL
);

CREATE TABLE chunks (
  id        bigint PRIMARY KEY,
  note_id   bigint NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
  ordinal   int NOT NULL,
  text      text NOT NULL,
  embedding vector(4) NOT NULL  -- fixture-only dim=4; production dim comes from OPS-114
);

CREATE TABLE note_relations (
  from_note bigint NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
  to_note   bigint NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
  relation  text NOT NULL CHECK (relation IN ('provenance', 'supersedes', 'depends')),
  PRIMARY KEY (from_note, to_note, relation)
);

CREATE INDEX notes_project_idx ON notes (project);
CREATE INDEX notes_repo_idx ON notes (repo);
CREATE INDEX notes_superseded_idx ON notes (superseded_by);
CREATE INDEX chunks_note_idx ON chunks (note_id);
