-- ADR 0026, amended: a relay-wide count of orphan tombstones, those of topics
-- purged with no owner and no registered compaction key, which
-- RELAY_MAX_ORPHAN_TOMBSTONES caps. One row per counter, so a purge moves
-- the count and checks the cap in one UPDATE, and every instance shares it.
CREATE TABLE IF NOT EXISTS relay_counter (
    name  TEXT   PRIMARY KEY,
    value BIGINT NOT NULL
);

-- A tombstone keeps no owner, so which of the existing ones were orphans
-- cannot be told afterwards. Those at head 0 were never stored, and so had
-- no owner: they start the count. Topics purged with content are not
-- counted, which only leaves the cap a little looser than it reads.
INSERT INTO relay_counter (name, value)
SELECT 'orphan_tombstones', count(*) FROM note_head WHERE gone AND seq = 0
ON CONFLICT (name) DO NOTHING;
