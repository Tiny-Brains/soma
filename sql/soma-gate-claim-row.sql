SELECT json_build_object('id', m.id, 'seed', m.seed, 'map_id', sm.map_id, 'map', sm.board, 'seat_count',
        m.seat_count, 'trial_model_id', m.trial_version_id, 'strike_ceiling', m.strike_ceiling,
        'evaluation_suite_id', m.evaluation_suite_id,
        'initial_model_map', me.initial_map, 'saved_sequence', es.slug,
        'saved_location', me.location_id, 'saved_visit', me.visit,
        'saved_map_digest', me.initial_digest, 'seats',
        (SELECT json_agg(json_build_object('m', 0, 'seat', s.seat, 'version_id', s.version_id, 'model',
                    ($2)::text || s.version_id::text, 'strike_ceiling', m.strike_ceiling, 'weights_hash',
                    s.weights_hash, 'manifest_hash', s.manifest_hash)
            ORDER BY s.seat)
        FROM match_seats s
        WHERE s.match_id = m.id)) AS row, m.engine_digest AS engine_digest, m.lease_expires_at AS
    lease_expires_at, jsonb_build_object('turn_ms', e.turn_ms, 'max_turns', e.max_turns, 'model_prefix',
        ($2)::text, 'engine_digest', m.engine_digest, 'replay_prefix', ($3)::text, 'renew_every_n_turns',
        GREATEST(1, LEAST(($4)::int, (($5)::int * 1000) / ((m.seat_count + 1) * e.turn_ms))), 'lease_seconds',
        l.secs, 'renew_after_ms', l.secs * 1000 / 3, 'retry_after_ms', l.secs * 1000 / 15, 'refusal_ceiling',
        e.refusal_ceiling) || CASE WHEN se.rules ? 'powerplay'
            THEN jsonb_build_object('powerplay', se.rules->'powerplay')
            ELSE '{}'::jsonb END AS contract
FROM matches m
JOIN season_maps sm ON sm.id = m.season_map_id
LEFT JOIN match_evaluations me ON me.match_id = m.id
LEFT JOIN evaluation_suites es ON es.id = me.suite_id
JOIN seasons se ON se.id = m.season_id
JOIN games g ON g.id = m.game_id
CROSS JOIN LATERAL match_execution(m, ($6)::int, ($7)::int, ($8)::int) e
CROSS JOIN LATERAL (SELECT GREATEST(($5)::int, CEIL(1.5 * (m.seat_count + 1) * e.turn_ms / 1000.0)::int) AS secs) l
WHERE m.claim_token = ($1)::uuid
AND m.status = 'claimed'
