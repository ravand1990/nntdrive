-- Presentation-only owner review; deliberately independent of retirement/security.
-- Additive defaults preserve old INSERT/UPDATE writers and all namespace data.
ALTER TABLE devices ADD COLUMN archived_at TIMESTAMPTZ;
ALTER TABLE devices ADD COLUMN archive_revision BIGINT NOT NULL DEFAULT 0;
ALTER TABLE devices ADD CONSTRAINT devices_archive_revision_nonnegative
    CHECK (archive_revision >= 0);
