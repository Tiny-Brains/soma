SELECT json_build_object( 'checked_at', now(), 'arena', json_build_object( 'matches_last_hour', (SELECT
                count(*)
            FROM matches
            WHERE game_id IN (SELECT id FROM games WHERE enabled) AND played_at > now() - interval '1 hour'), 'queue', (SELECT count(*)
            FROM matches
            WHERE game_id IN (SELECT id FROM games WHERE enabled) AND status = 'pending'), 'in_flight', (SELECT count(*)
            FROM matches
            WHERE game_id IN (SELECT id FROM games WHERE enabled) AND status IN ('claimed', 'running')), 'awaiting_rating', (SELECT count(*)
            FROM matches
            WHERE game_id IN (SELECT id FROM games WHERE enabled) AND status = 'finished'), 'median_played_ms', (SELECT percentile_cont(0.5) WITHIN GROUP
                (ORDER BY played_ms)
            FROM matches
            WHERE game_id IN (SELECT id FROM games WHERE enabled) AND played_at > now() - interval '1 hour'
            AND played_ms IS NOT NULL), 'last_played_at', (SELECT max(played_at)
            FROM matches WHERE game_id IN (SELECT id FROM games WHERE enabled)), 'last_rated_at', (SELECT max(rated_at)
            FROM matches WHERE game_id IN (SELECT id FROM games WHERE enabled)), 'admission_queue', (SELECT count(*)
            FROM model_versions
            WHERE game_id IN (SELECT id FROM games WHERE enabled) AND status = 'testing'),
            -- HOW MANY MACHINES COULD SERVE THAT QUEUE. A queue with no admitter is the one state
            -- that looks like nothing being wrong: the rows spend no attempt and the submissions
            -- sit in `testing` until they expire, so the number has to be beside the queue rather
            -- than inferred from it. Platform-wide, over every live season's fleet policy.
            'admitters', (SELECT count(DISTINCT lr.id)::integer
      FROM live_runners lr
      JOIN runners r  ON r.id = lr.id
      JOIN seasons se ON se.closed_at IS NULL AND se.game_id IN (SELECT id FROM games WHERE enabled)
     WHERE r.admits
       AND r.last_seen_at > now() - runner_live_window()
       AND CASE WHEN lr.season_id IS NOT NULL
                THEN lr.season_id = se.id AND (se.fleet ->> 'admissions') IN ('own', 'both')
                ELSE (se.fleet ->> 'admissions') IN ('platform', 'both') END), 'awaiting_trial', (SELECT count(*)
            FROM model_versions
            WHERE game_id IN (SELECT id FROM games WHERE enabled) AND status = 'verified'))) AS body
