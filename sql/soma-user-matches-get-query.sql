SELECT ls.sid AS session_ok, mt.replay_key, CASE
    WHEN mt.id IS NOT NULL THEN match_detail_json(mt) || jsonb_build_object(
        'evaluation', mt.evaluation_suite_id IS NOT NULL,
        'evaluation_visit', mt.evaluation_visit)
    END AS body
FROM live_sessions ls
LEFT JOIN matches mt ON mt.id = ($3)::uuid AND game_enabled(mt.game_id)
AND match_seated(mt.id, ls.user_id)
WHERE ls.sid = ($2)::uuid
AND ls.user_id = ($1)::uuid
