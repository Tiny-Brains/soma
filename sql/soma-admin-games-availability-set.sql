-- Repeat writes also invalidate, so an operator can retry a cache outage.
WITH changed AS (
    UPDATE games SET enabled = (($2)::text = 'enabled')
    WHERE slug = ($1)::text AND ($2)::text IN ('enabled', 'disabled')
    RETURNING slug, enabled
)
INSERT INTO audit_log (admin_id, action, target_kind, target_id, detail)
SELECT ($3)::uuid, 'game.availability', 'game', slug, jsonb_build_object('enabled', enabled)
FROM changed
