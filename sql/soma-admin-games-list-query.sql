SELECT coalesce(json_agg(json_build_object(
    'id', g.slug, 'name', g.name, 'enabled', g.enabled,
    'seasons', coalesce((SELECT json_agg(season_json(s) ORDER BY s.number DESC)
                         FROM seasons s WHERE s.game_id = g.id), '[]'::json)
) ORDER BY g.name), '[]'::json) AS body
FROM games g
