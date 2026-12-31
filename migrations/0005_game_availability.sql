-- Availability controls new play only. Keep all season and replay references intact.
ALTER TABLE games ADD COLUMN enabled boolean NOT NULL DEFAULT true;
UPDATE games SET enabled = false WHERE slug = 'slam';
GRANT SELECT (enabled) ON games TO runner_gate;
