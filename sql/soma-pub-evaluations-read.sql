WITH suite AS (
    SELECT es.id, es.slug, es.scoring, es.seed, es.visits, es.engine_digest,
           se.slug AS season_slug, g.slug AS game_slug, jsonb_array_length(es.visits) AS expected
      FROM evaluation_suites es
      JOIN seasons se ON se.id = es.season_id
      JOIN games g ON g.id = es.game_id
     WHERE g.enabled AND g.slug = ($1)::text
       AND se.slug = ($2)::text
       AND es.slug = ($3)::text
       AND se.visibility = 'public'
       AND es.closed_at IS NULL
), runs AS (
    -- ONE ROW PER VISIT: the committed attempt if there is one, else the latest attempt. A retry
    -- never adds a second visit to the aggregate.
    SELECT DISTINCT ON (me.version_id, me.visit)
           me.version_id, me.visit, me.match_id, me.attempt, me.committed_at,
           me.initial_digest, me.saved_digest,
           m.status, m.reason, m.turns, m.replay_key,
           ms.score, ms.strikes, ms.components
      FROM suite s
      JOIN match_evaluations me ON me.suite_id = s.id
      JOIN matches m ON m.id = me.match_id
      -- LEFT, not inner: an attempt row with no seat is still a visit, and dropping it would remove
      -- it from the denominator rather than report it uncommitted.
      LEFT JOIN match_seats ms ON ms.match_id = m.id AND ms.seat = 0
     ORDER BY me.version_id, me.visit,
              (me.committed_at IS NOT NULL) DESC, me.attempt DESC
), per AS (
    SELECT r.version_id,
           count(*)::int AS visits,
           count(*) FILTER (WHERE r.committed_at IS NOT NULL)::int AS committed,
           count(*) FILTER (WHERE r.committed_at IS NOT NULL
                              AND r.status = 'finished'
                              AND coalesce(r.strikes, 0) = 0)::int AS clean,
           coalesce(sum(r.score) FILTER (WHERE r.committed_at IS NOT NULL), 0)::bigint AS total,
           coalesce(floor(avg(r.score) FILTER (WHERE r.committed_at IS NOT NULL)), 0)::bigint AS mean,
           avg((r.components ->> 'coverage_ppm')::numeric)
               FILTER (WHERE r.committed_at IS NOT NULL) AS coverage_ppm,
           avg((r.components ->> 'mapping_ppm')::numeric)
               FILTER (WHERE r.committed_at IS NOT NULL) AS mapping_ppm,
           avg((r.components ->> 'energy_ppm')::numeric)
               FILTER (WHERE r.committed_at IS NOT NULL) AS energy_ppm,
           avg((r.components ->> 'time_ppm')::numeric)
               FILTER (WHERE r.committed_at IS NOT NULL) AS time_ppm
      FROM runs r
     GROUP BY r.version_id
), ranked AS (
    SELECT p.*,
           row_number() OVER (ORDER BY p.total DESC, p.version_id) AS rank
      FROM per p
)
SELECT json_build_object(
    'suite', s.slug,
    'game', s.game_slug,
    'season', s.season_slug,
    'scoring', s.scoring,
    'engine_digest', s.engine_digest,
    'expected_visits', s.expected,
    'models', coalesce((
        SELECT json_agg(json_build_object(
            'rank', r.rank,
            'version_id', r.version_id,
            'model_id', mv.model_id,
            'model', m.name,
            'visits', r.visits,
            'committed', r.committed,
            'clean', r.clean,
            'complete', (r.committed = s.expected AND r.clean = s.expected),
            'total', r.total,
            'mean', r.mean,
            'components', json_build_object(
                'coverage_ppm', r.coverage_ppm,
                'mapping_ppm', r.mapping_ppm,
                'energy_ppm', r.energy_ppm,
                'time_ppm', r.time_ppm
            ),
            -- One entry per visit, so a standings page can open the run that produced the number:
            -- the public match route answers an evaluation by id and hands back its replay URL.
            'runs', coalesce((
                SELECT json_agg(json_build_object(
                    'visit', v.visit,
                    'match_id', v.match_id,
                    'attempt', v.attempt,
                    'committed', v.committed_at IS NOT NULL,
                    'status', v.status,
                    'reason', v.reason,
                    'turns', v.turns,
                    'score', v.score,
                    'components', v.components
                ) ORDER BY v.visit)
                  FROM runs v
                 WHERE v.version_id = r.version_id
            ), '[]'::json)
        ) ORDER BY r.rank)
        FROM ranked r
        JOIN model_versions mv ON mv.id = r.version_id
        JOIN models m ON m.id = mv.model_id
    ), '[]'::json)
) AS body
  FROM suite s;
