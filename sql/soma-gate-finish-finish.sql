WITH m AS (UPDATE matches
    SET status = 'finished', reason = ($4)::text, turns = ($5)::int, played_ms = GREATEST(0, (EXTRACT(EPOCH
                FROM (now() - ($6)::timestamptz)) * 1000)::int), engine_digest_played = ($7)::text,
        orion_version = ($8)::text, replay_key = ($9)::text, played_at = now(), lease_expires_at =
        NULL, listed = (trial_version_id IS NULL AND evaluation_suite_id IS NULL)
    WHERE id = ($2)::uuid
    AND claim_token = ($1)::uuid
    AND status = 'running'
    AND played_by = ($10)::uuid
    AND EXISTS (SELECT 1
        FROM live_runners lr
        WHERE lr.id = ($10)::uuid)
    AND (SELECT count(DISTINCT v.seat)
        FROM jsonb_to_recordset(($3)::jsonb) AS v (seat smallint)
        WHERE v.seat BETWEEN 0
        AND seat_count - 1) = seat_count
    AND ($7)::text = engine_digest
    AND (SELECT min(v.rank) >= 1
        AND max(v.rank) <= 2 * seat_count
        AND max(v.strikes) <= strike_ceiling
        FROM jsonb_to_recordset(($3)::jsonb) AS v (rank smallint, strikes smallint))
    RETURNING id, turns),
ev AS (
    -- THE SAVED MAP, written only under the same finished row and only once. The scheduler pins
    -- the next visit from it; a duplicate or stale finish changes nothing. A seat that struck is
    -- NOT committed: the local runner refuses the same run, and committing it would advance the
    -- visit past a run that produced no usable map -- and with it the retry that should replace it.
    UPDATE match_evaluations e
       SET saved_map = ($12)::jsonb,
           saved_digest = coalesce(($13)::text,
               'sha256:' || encode(sha256(convert_to(($12)::jsonb::text, 'UTF8')), 'hex')),
           components = (SELECT (v.value ->> 'components')::jsonb
                           FROM jsonb_array_elements(($3)::jsonb) v
                          WHERE (v.value ->> 'seat')::int = 0),
           committed_at = now()
      FROM m
     WHERE e.match_id = m.id
       AND e.committed_at IS NULL
       AND jsonb_typeof(($12)::jsonb) = 'object'
       AND EXISTS (SELECT 1 FROM jsonb_array_elements(($3)::jsonb) v
                    WHERE (v.value ->> 'seat')::int = 0
                      AND coalesce((v.value ->> 'strikes')::int, 0) = 0)
    RETURNING e.match_id),
f AS (INSERT INTO match_frames (match_id, turn, frame)
    SELECT m.id, m.turns, ($11)::jsonb
    FROM m
    WHERE jsonb_typeof(($11)::jsonb) = 'object'
    AND octet_length(($11)::jsonb::text) <= 65536
    AND m.turns >= 0)
UPDATE match_seats s
SET rank = v.rank, score = v.score, strikes = v.strikes, components = v.components,
    infer_us_total = v.infer_us_total, infer_us_max = v.infer_us_max, infer_turns = v.infer_turns
FROM m, jsonb_to_recordset(($3)::jsonb) AS v (seat smallint, rank smallint, score int, strikes smallint,
        components jsonb, infer_us_total bigint, infer_us_max int, infer_turns int)
WHERE s.match_id = m.id
AND s.seat = v.seat
