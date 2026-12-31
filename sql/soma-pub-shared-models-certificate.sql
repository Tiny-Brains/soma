-- SHARED by the public route (no session: $4 and $5 are null, the anonymous public) and the
-- member's /v1/private route (the session's claims): session_viewer() is the viewer, and a
-- private season is visible to whoever season_visible() lets see it.
--
-- A model's closed-season certificate (optional ?season=$2), addressed by model id alone.
-- Reads entered public versions (version_public) in visible seasons (season_visible), picks the
-- final active version in the requested (or latest) closed season, and reads standings through
-- model_ratings() (from season_version_ratings when recorded, never re-ranking a closed season
-- with ladder_standings()). Active baselines keep their ladder rank and have no owner place.
-- `record` sums all versions of the model in that season on Open so it matches /models/{id}/season.
-- When ?season=$2 is set and the model has no visible public entry there, body is NULL so the
-- workflow answers 404 unknown_season; when the model id is unknown or malformed (try_uuid), no
-- row is returned so the workflow answers 404 unknown_model.
WITH e AS (
    SELECT e.id, e.name, e.game_id, e.retired_at,
           u.handle AS owner_handle, u.display_name AS owner_display_name, u.avatar_url AS owner_avatar_url,
           u.role = 'baseline' AS baseline,
           g.slug AS game, g.name AS game_name
      FROM models e
      JOIN users u ON u.id = e.owner_id
      JOIN games g ON g.enabled AND g.id = e.game_id
     WHERE e.id = try_uuid(($1)::text) ),
w AS (
    SELECT session_viewer(($4)::uuid, ($5)::uuid) AS viewer ),
entered AS (
    SELECT s.id AS season_id, s.slug, s.name, s.closed_at, s.created_at AS season_created_at, s.rules,
           v.id AS version_id, v.status, v.version, v.weight_class, v.size_bytes, v.memory_bytes,
           v.param_count, v.infer_us, v.weights_hash, v.manifest_hash, v.created_at AS version_created_at
      FROM e
      CROSS JOIN w
      JOIN model_versions v ON v.model_id = e.id AND version_public(v.status)
      JOIN seasons s        ON s.id = v.season_id AND season_visible(s, w.viewer)
     WHERE ($2)::text IS NULL OR s.slug = ($2)::text ),
pick AS (
    SELECT *
      FROM entered
     WHERE closed_at IS NOT NULL AND status = 'active'
     ORDER BY closed_at DESC, season_id DESC
     LIMIT 1 ),
rated AS (
    SELECT p.*,
           model_ratings(
               p.version_id,
               coalesce((p.rules -> 'rating' ->> 'settled_sigma')::float8, ($3)::float8)) AS ratings
      FROM pick p ),
-- The podium takes each non-baseline owner's best entry on each ladder.
-- Use the sealed order so a second model keeps its leaderboard rank but has no owner place.
-- A capped entry can have a hypothetical rank in model_ratings but no sealed row.
standings AS (
    SELECT st.ladder, st.version_id, st.owner_id, st.rank
      FROM pick p
     CROSS JOIN LATERAL season_record_latest(p.season_id) rec
      JOIN season_standings st ON st.season_id = rec.season_id AND st.revision = rec.revision
     WHERE st.ladder IN ('open', p.weight_class) ),
owner_places AS (
    SELECT best.ladder, best.version_id,
           row_number() OVER (PARTITION BY best.ladder ORDER BY best.rank) AS place
      FROM (SELECT DISTINCT ON (st.ladder, st.owner_id) st.ladder, st.version_id, st.rank
              FROM standings st
              JOIN users u ON u.id = st.owner_id AND u.role <> 'baseline'
             ORDER BY st.ladder, st.owner_id, st.rank) best ),
pending AS (
    SELECT season_id, slug, name, closed_at
      FROM entered
     ORDER BY (closed_at IS NULL) DESC, closed_at DESC NULLS LAST, season_created_at DESC, season_id DESC
     LIMIT 1 ),
certs AS (
    SELECT coalesce(json_agg(s.slug ORDER BY s.closed_at DESC, s.id DESC), '[]'::json) AS slugs
      FROM e
      CROSS JOIN w
      JOIN model_versions v ON v.model_id = e.id AND v.status = 'active'
      JOIN seasons s        ON s.id = v.season_id
     WHERE s.closed_at IS NOT NULL
       AND season_visible(s, w.viewer) )
SELECT CASE
         WHEN ($2)::text IS NOT NULL AND NOT EXISTS (SELECT 1 FROM entered) THEN NULL::json
         WHEN EXISTS (SELECT 1 FROM rated) THEN (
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
                    'season',             r.slug,
                    'season_name',        r.name,
                    'season_closed_at',   r.closed_at,
                    'certificates',       (SELECT slugs FROM certs),
                    'version_id',         r.version_id,
                    'version',            r.version,
                    'class',              r.weight_class::text,
                    'size_bytes',         r.size_bytes,
                    'memory_bytes',       r.memory_bytes,
                    'param_count',        r.param_count,
                    'infer_us',           r.infer_us,
                    'weights_hash',       r.weights_hash,
                    'manifest_hash',      r.manifest_hash,
                    'version_created_at', r.version_created_at,
                    'record', (
                      SELECT json_build_object(
                               'played', coalesce(sum(rt.wins + rt.draws + rt.losses), 0),
                               'won',    coalesce(sum(rt.wins), 0),
                               'drawn',  coalesce(sum(rt.draws), 0),
                               'lost',   coalesce(sum(rt.losses), 0))
                        FROM model_versions mv
                        JOIN ratings rt ON rt.version_id = mv.id AND rt.ladder = 'open'
                       WHERE mv.model_id = e.id AND mv.season_id = r.season_id),
                    'open', json_build_object(
                        'rank',         (SELECT st.rank FROM standings st
                                          WHERE st.ladder = 'open' AND st.version_id = r.version_id),
                        'field',        (SELECT count(*) FROM standings st WHERE st.ladder = 'open'),
                        'place',        (SELECT op.place FROM owner_places op
                                          WHERE op.ladder = 'open' AND op.version_id = r.version_id),
                        'of',           (SELECT count(*) FROM owner_places op WHERE op.ladder = 'open'),
                        'rating',       (r.ratings -> 'open' -> 'rating'),
                        'mu',           (r.ratings -> 'open' -> 'mu'),
                        'sigma',        (r.ratings -> 'open' -> 'sigma'),
                        'provisional',  coalesce((r.ratings -> 'open' ->> 'provisional')::bool, true),
                        'podium_place', (SELECT sp.place FROM season_podium sp
                                          WHERE sp.season_id = r.season_id AND sp.ladder = 'open'
                                            AND sp.version_id = r.version_id)),
                    'class_standing', CASE WHEN r.weight_class IS NOT NULL THEN json_build_object(
                        'ladder',       r.weight_class::text,
                        'rank',         (SELECT st.rank FROM standings st
                                          WHERE st.ladder = r.weight_class AND st.version_id = r.version_id),
                        'field',        (SELECT count(*) FROM standings st WHERE st.ladder = r.weight_class),
                        'place',        (SELECT op.place FROM owner_places op
                                          WHERE op.ladder = r.weight_class AND op.version_id = r.version_id),
                        'of',           (SELECT count(*) FROM owner_places op WHERE op.ladder = r.weight_class),
                        'podium_place', (SELECT sp.place FROM season_podium sp
                                          WHERE sp.season_id = r.season_id AND sp.ladder = r.weight_class
                                            AND sp.version_id = r.version_id)) END)
             FROM rated r)
         ELSE json_build_object(
                'issued',             false,
                'reason',             CASE
                                        WHEN EXISTS (SELECT 1 FROM pending WHERE closed_at IS NULL)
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
                'season',             (SELECT slug FROM pending),
                'season_name',        (SELECT name FROM pending),
                'season_closed_at',   (SELECT closed_at FROM pending),
                'certificates',       (SELECT slugs FROM certs))
       END AS body
  FROM e
