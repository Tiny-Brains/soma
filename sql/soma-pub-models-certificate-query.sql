-- PUBLIC GET /v1/models/{id}/certificate (optional ?season=$2).
-- A model's closed-season certificate, addressed by model id alone.
-- Issued only once the season is closed, for the model's single active (final) version in that
-- season. If the model exists and has no closed season with an active version yet, returns
-- issued=false so the certificate page can show a pending notice rather than 404.
WITH req AS (
    SELECT CASE WHEN ($1)::text ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                THEN ($1)::uuid END AS model_id ),
e AS (
    SELECT e.id, e.name, e.owner_id, e.game_id, e.retired_at,
           u.handle AS owner_handle, u.display_name AS owner_display_name, u.avatar_url AS owner_avatar_url,
           u.role = 'baseline' AS baseline,
           g.slug AS game, g.name AS game_name
      FROM req
      JOIN models e ON e.id = req.model_id
      JOIN users u  ON u.id = e.owner_id
      JOIN games g  ON g.id = e.game_id ),
closed_pick AS (
    SELECT s.id AS season_id, s.slug, s.name, s.closed_at,
           coalesce((s.rules -> 'rating' ->> 'settled_sigma')::float8, ($3)::float8) AS settled_sigma,
           v.id AS version_id, v.version, v.weight_class, v.size_bytes, v.memory_bytes,
           v.param_count, v.infer_us, v.weights_hash, v.manifest_hash, v.created_at AS version_created_at
      FROM e
      JOIN model_versions v ON v.model_id = e.id AND v.status = 'active'
      JOIN seasons s        ON s.id = v.season_id
     WHERE s.closed_at IS NOT NULL
       AND season_visible(s, NULL::uuid)
       AND (($2)::text IS NULL OR s.slug = ($2)::text)
     ORDER BY s.closed_at DESC, s.id DESC
     LIMIT 1 ),
fallback_season AS (
    SELECT s.id AS season_id, s.slug, s.name, s.closed_at
      FROM e
      JOIN seasons s ON s.game_id = e.game_id
     WHERE season_visible(s, NULL::uuid)
       AND (
         (($2)::text IS NOT NULL AND s.slug = ($2)::text)
         OR (($2)::text IS NULL AND EXISTS (
               SELECT 1 FROM model_versions v WHERE v.model_id = e.id AND v.season_id = s.id))
       )
     ORDER BY (s.closed_at IS NOT NULL) DESC, s.closed_at DESC NULLS LAST, s.created_at DESC
     LIMIT 1 ),
rec AS (
    SELECT r.revision FROM closed_pick cp CROSS JOIN LATERAL season_record_latest(cp.season_id) r ),
open_board AS (
    SELECT st.rank, st.version_id
      FROM closed_pick cp, rec, season_standings st
     WHERE st.season_id = cp.season_id AND st.revision = rec.revision AND st.ladder = 'open'
    UNION ALL
    SELECT l.rank, l.version_id
      FROM closed_pick cp, ladder_standings(cp.season_id, 'open', cp.settled_sigma) l
     WHERE NOT EXISTS (SELECT 1 FROM rec) ),
class_board AS (
    SELECT st.rank, st.version_id
      FROM closed_pick cp, rec, season_standings st
     WHERE st.season_id = cp.season_id AND st.revision = rec.revision AND st.ladder = cp.weight_class
    UNION ALL
    SELECT l.rank, l.version_id
      FROM closed_pick cp, ladder_standings(cp.season_id, cp.weight_class, cp.settled_sigma) l
     WHERE NOT EXISTS (SELECT 1 FROM rec) ),
open_rating AS (
    SELECT r.wins, r.draws, r.losses, r.matches_played, r.mu, r.sigma, r.conservative
      FROM closed_pick cp
      JOIN ratings r ON r.version_id = cp.version_id AND r.ladder = 'open' )
SELECT CASE
         WHEN ($2)::text IS NOT NULL AND NOT EXISTS (SELECT 1 FROM fallback_season) THEN NULL::json
         WHEN EXISTS (SELECT 1 FROM closed_pick) THEN (
           SELECT json_build_object(
                    'issued',             true,
                    'model_id',           e.id,
                    'model',              e.name,
                    'baseline',           e.baseline,
                    'retired',            e.retired_at IS NOT NULL,
                    'owner_handle',       e.owner_handle,
                    'owner_display_name', e.owner_display_name,
                    'owner_avatar_url',   e.owner_avatar_url,
                    'game',               e.game,
                    'game_name',          e.game_name,
                    'season',             cp.slug,
                    'season_name',        cp.name,
                    'season_closed_at',   cp.closed_at,
                    'version_id',         cp.version_id,
                    'version',            cp.version,
                    'class',              cp.weight_class::text,
                    'size_bytes',         cp.size_bytes,
                    'memory_bytes',       cp.memory_bytes,
                    'param_count',        cp.param_count,
                    'infer_us',           cp.infer_us,
                    'weights_hash',       cp.weights_hash,
                    'manifest_hash',      cp.manifest_hash,
                    'version_created_at', cp.version_created_at,
                    'record', json_build_object(
                        'played', coalesce((SELECT matches_played FROM open_rating), 0),
                        'won',    coalesce((SELECT wins           FROM open_rating), 0),
                        'drawn',  coalesce((SELECT draws          FROM open_rating), 0),
                        'lost',   coalesce((SELECT losses         FROM open_rating), 0)),
                    'open', json_build_object(
                        'rank',         (SELECT rank FROM open_board WHERE version_id = cp.version_id LIMIT 1),
                        'field',        (SELECT count(*) FROM open_board),
                        'rating',       (SELECT conservative FROM open_rating),
                        'mu',           (SELECT mu FROM open_rating),
                        'sigma',        (SELECT sigma FROM open_rating),
                        'provisional',  coalesce((SELECT sigma > cp.settled_sigma FROM open_rating), true),
                        'podium_place', (SELECT p.place FROM season_podium p
                                          WHERE p.season_id = cp.season_id AND p.ladder = 'open'
                                            AND p.version_id = cp.version_id)),
                    'class_standing', json_build_object(
                        'ladder',       cp.weight_class::text,
                        'rank',         (SELECT rank FROM class_board WHERE version_id = cp.version_id LIMIT 1),
                        'field',        (SELECT count(*) FROM class_board),
                        'podium_place', (SELECT p.place FROM season_podium p
                                          WHERE p.season_id = cp.season_id AND p.ladder = cp.weight_class
                                            AND p.version_id = cp.version_id)))
             FROM closed_pick cp)
         ELSE json_build_object(
                'issued',             false,
                'reason',             CASE
                                        WHEN EXISTS (SELECT 1 FROM fallback_season WHERE closed_at IS NULL)
                                        THEN 'season_not_closed'
                                        ELSE 'no_final_version'
                                      END,
                'model_id',           e.id,
                'model',              e.name,
                'baseline',           e.baseline,
                'retired',            e.retired_at IS NOT NULL,
                'owner_handle',       e.owner_handle,
                'owner_display_name', e.owner_display_name,
                'owner_avatar_url',   e.owner_avatar_url,
                'game',               e.game,
                'game_name',          e.game_name,
                'season',             (SELECT slug FROM fallback_season),
                'season_name',        (SELECT name FROM fallback_season),
                'season_closed_at',   (SELECT closed_at FROM fallback_season))
       END AS body
  FROM e
