-- Queue the next visit of every live evaluation suite, for every active version.
--
-- IDEMPOTENT AND ORDERED. A suite's visits are an ordered array; a version may only start visit
-- n+1 after visit n committed. The statement reads the highest committed visit, inserts the next
-- one only if no row for it exists, and carries the previous visit's saved map as this one's
-- initial map. Two clock ticks racing each other cannot double-insert: match_evaluations has
-- UNIQUE (suite_id, version_id, visit).
--
-- The match is an ordinary `matches` row with one seat, so the lease, claim token, start and finish
-- are the existing ones. `evaluation_suite_id` marks it as not a rated game; count ignores it.
WITH progressed AS (
    SELECT s.id AS suite_id, s.season_id, s.game_id, s.engine_digest, s.seed, s.visits,
           v.id AS version_id, v.weights_hash, v.manifest_hash,
           coalesce((SELECT max(me.visit)
                       FROM match_evaluations me
                      WHERE me.suite_id = s.id
                        AND me.version_id = v.id
                        AND me.committed_at IS NOT NULL), -1) AS done
      FROM evaluation_suites s
      JOIN seasons se ON se.id = s.season_id AND se.closed_at IS NULL
      JOIN model_versions v ON v.season_id = s.season_id AND v.status = 'active'
     WHERE s.closed_at IS NULL
), next AS (
    SELECT p.*, p.done + 1 AS visit
      FROM progressed p
     WHERE p.done + 1 < jsonb_array_length(p.visits)
       AND NOT EXISTS (SELECT 1
                         FROM match_evaluations me
                        WHERE me.suite_id = p.suite_id
                          AND me.version_id = p.version_id
                          AND me.visit = p.done + 1)
), spec AS (
    SELECT n.*, n.visits -> n.visit AS v
      FROM next n
), ready AS (
    SELECT n.suite_id, n.season_id, n.game_id, n.engine_digest,
           coalesce((n.v ->> 'seed')::bigint, n.seed + n.visit) AS seed,
           coalesce((n.v ->> 'visit')::int, n.visit) AS visit,
           n.version_id, n.weights_hash, n.manifest_hash,
           sm.id AS season_map_id,
           coalesce(n.v ->> 'location', 'home') AS location_id,
           -- A fresh visit pins an EMPTY snapshot rather than null: the runner's worldgen call has
           -- one shape, and Orion refuses a null where an object is declared.
           CASE WHEN n.visit = 0
                THEN '{"format":"slam-model-map-v1","known_cells":0,"tiles":[]}'::jsonb
                ELSE (SELECT me.saved_map FROM match_evaluations me
                       WHERE me.suite_id = n.suite_id AND me.version_id = n.version_id
                         AND me.visit = n.visit - 1 AND me.committed_at IS NOT NULL)
           END AS initial_map,
           CASE WHEN n.visit = 0
                THEN 'sha256:' || encode(sha256(convert_to(
                     '{"format":"slam-model-map-v1","known_cells":0,"tiles":[]}', 'UTF8')), 'hex')
                ELSE (SELECT me.saved_digest FROM match_evaluations me
                       WHERE me.suite_id = n.suite_id AND me.version_id = n.version_id
                         AND me.visit = n.visit - 1 AND me.committed_at IS NOT NULL)
           END AS initial_digest
      FROM spec n
      JOIN season_maps sm
        ON sm.season_id = n.season_id
       AND sm.map_id = (n.v ->> 'map_id')
       AND sm.enabled
     WHERE n.visit = 0 OR EXISTS (SELECT 1 FROM match_evaluations me
                                   WHERE me.suite_id = n.suite_id
                                     AND me.version_id = n.version_id
                                     AND me.visit = n.visit - 1
                                     AND me.committed_at IS NOT NULL)
), ins AS (
    INSERT INTO matches (game_id, season_id, engine_digest, seed, season_map_id, seat_count, ladders,
                         trial_version_id, pairing_id, strike_ceiling,
                         evaluation_suite_id, evaluation_version_id, evaluation_visit)
    SELECT r.game_id, r.season_id, r.engine_digest, r.seed, r.season_map_id, 1,
           '{}'::ladder[], NULL, NULL,
           coalesce((se.rules -> 'pairing' ->> 'forfeit_strikes')::smallint, 5),
           r.suite_id, r.version_id, r.visit
      FROM ready r
      JOIN seasons se ON se.id = r.season_id
    RETURNING id, evaluation_suite_id, evaluation_version_id, evaluation_visit
), seats AS (
    INSERT INTO match_seats (match_id, seat, version_id, weights_hash, manifest_hash)
    SELECT i.id, 0, i.evaluation_version_id, r.weights_hash, r.manifest_hash
      FROM ins i
      JOIN ready r ON r.suite_id = i.evaluation_suite_id
                  AND r.version_id = i.evaluation_version_id
                  AND r.visit = i.evaluation_visit
    RETURNING match_id
), evals AS (
    INSERT INTO match_evaluations (match_id, suite_id, version_id, visit, location_id,
                                   initial_map, initial_digest)
    SELECT i.id, i.evaluation_suite_id, i.evaluation_version_id, i.evaluation_visit, r.location_id,
           r.initial_map, r.initial_digest
      FROM ins i
      JOIN ready r ON r.suite_id = i.evaluation_suite_id
                  AND r.version_id = i.evaluation_version_id
                  AND r.visit = i.evaluation_visit
    RETURNING match_id
)
SELECT count(*)::int AS queued,
       coalesce(json_agg(json_build_object('match_id', i.id, 'suite_id', i.evaluation_suite_id,
                                           'visit', i.evaluation_visit) ORDER BY i.id), '[]'::json) AS items
  FROM ins i;
