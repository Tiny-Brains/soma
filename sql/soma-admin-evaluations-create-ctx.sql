WITH se AS (
    SELECT s.id, s.game_id, s.closed_at, g.slug AS game
      FROM seasons s JOIN games g ON g.id = s.game_id
     WHERE g.enabled AND g.slug = ($1)::text AND s.slug = ($2)::text
)
SELECT json_build_object(
    'season', EXISTS (SELECT 1 FROM se),
    'closed', (SELECT se.closed_at IS NOT NULL FROM se),
    'duplicate', EXISTS (SELECT 1 FROM evaluation_suites es, se
                          WHERE es.season_id = se.id AND es.slug = ($3)::text),
    'valid', coalesce((
        SELECT jsonb_typeof(($4)::jsonb) = 'array'
           AND jsonb_array_length(($4)::jsonb) > 0
           AND coalesce(($5)::int, 2) BETWEEN 0 AND 10
           AND NOT EXISTS (
               SELECT 1 FROM jsonb_array_elements(($4)::jsonb) v
                WHERE jsonb_typeof(v -> 'map_id') <> 'string'
                   OR jsonb_typeof(v -> 'location') <> 'string'
                   OR NOT EXISTS (SELECT 1 FROM season_maps sm
                                   WHERE sm.season_id = se.id
                                     AND sm.map_id = v ->> 'map_id'
                                     AND sm.enabled)
           )
        FROM se), false)
) AS body;
