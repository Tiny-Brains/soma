-- The open evaluation suites of one public season.
-- 
-- The public aggregate route needs a suite slug; this is how a reader finds one. A closed suite is
-- a comparable set that has been reset and is not published, so it is not listed here, and neither
-- is anything in a private season.
SELECT json_build_object(
    'game', g.slug,
    'season', s.slug,
    'suites', coalesce((
        SELECT json_agg(json_build_object(
            'slug', es.slug,
            'scoring', es.scoring,
            'seed', es.seed,
            'visits', jsonb_array_length(es.visits),
            'retry_max', es.retry_max,
            'created_at', es.created_at
        ) ORDER BY es.created_at DESC)
          FROM evaluation_suites es
         WHERE es.season_id = s.id
           AND es.closed_at IS NULL
    ), '[]'::json)
) AS body
  FROM games g
  JOIN seasons s ON s.game_id = g.id
 WHERE g.enabled AND g.slug = ($1)::text
   AND s.slug = ($2)::text
   AND s.visibility = 'public';
