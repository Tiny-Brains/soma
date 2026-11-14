SELECT json_build_object(
    'id', es.id,
    'slug', es.slug,
    'scoring', es.scoring,
    'seed', es.seed,
    'engine_digest', es.engine_digest,
    'visits', es.visits,
    'retry_max', es.retry_max,
    'created_at', es.created_at
) AS body
  FROM evaluation_suites es
  JOIN seasons s ON s.id = es.season_id
  JOIN games g ON g.id = es.game_id
 WHERE g.slug = ($1)::text AND s.slug = ($2)::text AND es.slug = ($3)::text;
