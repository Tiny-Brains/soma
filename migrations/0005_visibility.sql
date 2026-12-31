-- Keep availability separate from historical visibility and admin setup.
CREATE FUNCTION game_enabled(p_game uuid) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM games WHERE id = p_game AND enabled);
$$;

CREATE OR REPLACE FUNCTION thread_host_ok(p_match uuid, p_model uuid, p_viewer uuid DEFAULT NULL)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN p_match IS NOT NULL AND p_model IS NULL
                THEN EXISTS (SELECT 1 FROM matches m WHERE m.id = p_match AND game_enabled(m.game_id) AND match_visible(m, p_viewer))
                WHEN p_model IS NOT NULL AND p_match IS NULL
                THEN EXISTS (SELECT 1 FROM models e WHERE e.id = p_model AND game_enabled(e.game_id))
                ELSE false END;
$$;

-- Moderation and owner actions have their own access checks. Even a known
-- comment ID cannot be used to interact with a disabled game's thread.
CREATE FUNCTION thread_enabled(p_thread uuid) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT 1 FROM threads t
        LEFT JOIN matches m ON m.id = t.match_id
        LEFT JOIN models e ON e.id = t.model_id
        WHERE t.id = p_thread AND game_enabled(coalesce(m.game_id, e.game_id)));
$$;

-- Notifications can refer to an object without carrying a game slug.
CREATE FUNCTION notification_visible(n notifications) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT NOT EXISTS (
        SELECT 1 FROM games g
        WHERE NOT g.enabled AND (
            g.slug = n.game
            OR EXISTS (SELECT 1 FROM models e WHERE e.id = n.model_id AND e.game_id = g.id)
            OR EXISTS (SELECT 1 FROM model_versions v WHERE v.id = n.version_id AND v.game_id = g.id)
            OR EXISTS (SELECT 1 FROM matches m WHERE m.id = n.match_id AND m.game_id = g.id)
            OR EXISTS (SELECT 1 FROM notify_sends ns
                       WHERE ns.id = try_uuid(n.data ->> 'send') AND ns.audience ->> 'game' = g.slug)
            OR (n.game IS NULL AND n.data ->> 'send' IS NULL
                AND EXISTS (SELECT 1 FROM seasons s WHERE s.slug = n.season AND s.game_id = g.id))));
$$;
