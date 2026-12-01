-- Video input (v0.4): a binding-level capability flag (see the postgres
-- twin for the rationale). The ALTER is deliberately NOT `IF NOT EXISTS`:
-- the runner tracks applied migrations in `schema_migrations`, so each
-- body runs exactly once.
ALTER TABLE model_routes ADD COLUMN video_input INTEGER NOT NULL DEFAULT 0;
