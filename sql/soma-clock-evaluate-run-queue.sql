-- Queue the next visit of every live evaluation suite, for every active version.
--
-- IDEMPOTENT AND ORDERED. A suite's visits are an ordered array; a version may only start visit
-- n+1 after visit n COMMITTED. A visit that finished without a saved map, or failed outright, is
-- retried with the SAME pinned initial map and a new attempt number, up to the suite's retry_max.
-- The public aggregate reads one row per visit, so retries never count twice.
--
-- A retry cannot race a live attempt: a pending, claimed or running attempt is left alone. A second
-- tick after the first inserts sees that live attempt and queues nothing; the unique
-- (suite, version, visit, attempt) key refuses a duplicate if two ticks ever overlap.
WITH progressed AS (
    SELECT s.id AS suite_id, s.season_id, s.game_id, s.engine_digest, s.seed, s.visits,
           s.retry_max,
           v.id AS version_id, v.weights_hash, v.manifest_hash,
           coalesce((SELECT max(me.visit)
                       FROM match_evaluations me
                      WHERE me.suite_id = s.id
                        AND me.version_id = v.id
                        AND me.committed_at IS NOT NULL), -1) AS committed_visit
      FROM evaluation_suites s
      JOIN seasons se ON se.id = s.season_id AND se.closed_at IS NULL
      JOIN model_versions v ON v.season_id = s.season_id AND v.status = 'active'
     WHERE s.closed_at IS NULL
       AND EXISTS (SELECT 1 FROM games g WHERE g.id = s.game_id AND g.enabled)
), candidate AS (
    SELECT p.*, p.committed_visit + 1 AS visit,
           last.attempt AS last_attempt, last.match_status, last.initial_map AS last_initial_map,
           last.initial_digest AS last_initial_digest, last.match_id AS last_match_id
      FROM progressed p
      LEFT JOIN LATERAL (
          SELECT me.match_id, me.attempt, me.initial_map, me.initial_digest, m.status AS match_status
            FROM match_evaluations me
            JOIN matches m ON m.id = me.match_id
           WHERE me.suite_id = p.suite_id
             AND me.version_id = p.version_id
             AND me.visit = p.committed_visit + 1
           ORDER BY me.attempt DESC
           LIMIT 1
      ) last ON true
     WHERE p.committed_visit + 1 < jsonb_array_length(p.visits)
), ready AS (
    SELECT c.*
      FROM candidate c
     WHERE (
         c.last_match_id IS NULL
         OR (
             c.match_status NOT IN ('pending', 'claimed', 'running')
             AND c.last_attempt < c.retry_max
         )
     )
), spec AS (
    SELECT r.*, r.visits -> r.visit AS v,
           coalesce(r.last_attempt + 1, 0) AS attempt
      FROM ready r
), pinned AS (
    SELECT s.*,
           -- A retry reuses the map the visit was first pinned with. A fresh visit 0 pins an empty
           -- snapshot (Orion refuses a null where an object is declared); a fresh visit n carries
           -- the previous committed visit's saved map.
           CASE WHEN s.last_match_id IS NOT NULL THEN s.last_initial_map
                WHEN s.visit = 0 THEN '{"format":"slam-model-map-v1","known_cells":0,"tiles":[]}'::jsonb
                ELSE (SELECT me.saved_map FROM match_evaluations me
                       WHERE me.suite_id = s.suite_id AND me.version_id = s.version_id
                         AND me.visit = s.committed_visit AND me.committed_at IS NOT NULL
                       ORDER BY me.attempt DESC LIMIT 1)
           END AS initial_map,
           CASE WHEN s.last_match_id IS NOT NULL THEN s.last_initial_digest
                WHEN s.visit = 0 THEN 'sha256:' || encode(sha256(convert_to(
                     '{"format":"slam-model-map-v1","known_cells":0,"tiles":[]}', 'UTF8')), 'hex')
                ELSE (SELECT me.saved_digest FROM match_evaluations me
                       WHERE me.suite_id = s.suite_id AND me.version_id = s.version_id
                         AND me.visit = s.committed_visit AND me.committed_at IS NOT NULL
                       ORDER BY me.attempt DESC LIMIT 1)
           END AS initial_digest,
           coalesce((s.v ->> 'seed')::bigint, s.seed + s.visit) AS visit_seed,
           coalesce((s.v ->> 'visit')::int, s.visit) AS visit_no,
           coalesce(s.v ->> 'location', 'home') AS location_id,
           sm.id AS season_map_id
      FROM spec s
      JOIN season_maps sm
        ON sm.season_id = s.season_id
       AND sm.map_id = (s.v ->> 'map_id')
       AND sm.enabled
     WHERE s.visit = 0 OR EXISTS (SELECT 1 FROM match_evaluations me
                                   WHERE me.suite_id = s.suite_id
                                     AND me.version_id = s.version_id
                                     AND me.visit = s.committed_visit
                                     AND me.committed_at IS NOT NULL)
), ins AS (
    INSERT INTO matches (game_id, season_id, engine_digest, seed, season_map_id, seat_count, ladders,
                         trial_version_id, pairing_id, strike_ceiling,
                         evaluation_suite_id, evaluation_version_id, evaluation_visit)
    SELECT r.game_id, r.season_id, r.engine_digest, r.visit_seed, r.season_map_id, 1,
           '{}'::ladder[], NULL, NULL,
           coalesce((se.rules -> 'pairing' ->> 'forfeit_strikes')::smallint, 5),
           r.suite_id, r.version_id, r.visit_no
      FROM pinned r
      JOIN seasons se ON se.id = r.season_id
    RETURNING id, evaluation_suite_id, evaluation_version_id, evaluation_visit
), seats AS (
    INSERT INTO match_seats (match_id, seat, version_id, weights_hash, manifest_hash)
    SELECT i.id, 0, i.evaluation_version_id, r.weights_hash, r.manifest_hash
      FROM ins i
      JOIN pinned r ON r.suite_id = i.evaluation_suite_id
                  AND r.version_id = i.evaluation_version_id
                  AND r.visit_no = i.evaluation_visit
    RETURNING match_id
), evals AS (
    INSERT INTO match_evaluations (match_id, suite_id, version_id, visit, attempt, location_id,
                                   initial_map, initial_digest)
    SELECT i.id, i.evaluation_suite_id, i.evaluation_version_id, i.evaluation_visit, r.attempt,
           r.location_id, r.initial_map, r.initial_digest
      FROM ins i
      JOIN pinned r ON r.suite_id = i.evaluation_suite_id
                  AND r.version_id = i.evaluation_version_id
                  AND r.visit_no = i.evaluation_visit
    RETURNING match_id
)
SELECT count(*)::int AS queued,
       coalesce(json_agg(json_build_object('match_id', i.id, 'suite_id', i.evaluation_suite_id,
                                           'visit', i.evaluation_visit) ORDER BY i.id), '[]'::json) AS items
  FROM ins i;
