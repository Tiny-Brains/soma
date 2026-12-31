WITH se AS (
    SELECT s.id, s.game_id, s.engine_digest
      FROM seasons s JOIN games g ON g.id = s.game_id
     WHERE g.enabled AND g.slug = ($1)::text AND s.slug = ($2)::text
       AND s.closed_at IS NULL
)
INSERT INTO evaluation_suites (season_id, game_id, engine_digest, slug, scoring, seed, visits, retry_max)
SELECT se.id, se.game_id, se.engine_digest, ($3)::text, ($4)::text, ($5)::bigint, ($6)::jsonb,
       coalesce(($7)::smallint, 2)
  FROM se
 WHERE jsonb_typeof(($6)::jsonb) = 'array'
   AND jsonb_array_length(($6)::jsonb) > 0
ON CONFLICT (season_id, slug) DO NOTHING
RETURNING id, slug;
