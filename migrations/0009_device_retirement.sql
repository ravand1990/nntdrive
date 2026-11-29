-- Retirement is a reversible identity marker, never a namespace rewrite.
ALTER TABLE devices ADD COLUMN retired_at TIMESTAMPTZ;
ALTER TABLE devices ADD COLUMN retired_to UUID;
ALTER TABLE devices ADD COLUMN repair_revision BIGINT NOT NULL DEFAULT 0;
CREATE UNIQUE INDEX devices_account_id_unique ON devices(account_id, id);
ALTER TABLE devices ADD CONSTRAINT devices_retired_to_fk
    FOREIGN KEY (account_id, retired_to) REFERENCES devices(account_id, id) ON DELETE RESTRICT;
ALTER TABLE devices ADD CONSTRAINT devices_retirement_check CHECK (
    (retired_at IS NULL AND retired_to IS NULL) OR
    (retired_at IS NOT NULL AND retired_to IS NOT NULL AND retired_to <> id)
);
CREATE INDEX devices_account_key_idx ON devices(account_id, public_key);
CREATE INDEX devices_retired_to_idx ON devices(account_id, retired_to) WHERE retired_to IS NOT NULL;
