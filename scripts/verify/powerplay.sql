-- Run against the empty migrated verification database. No fixture survives.
BEGIN;
SET LOCAL jit = off;
DO $$
DECLARE
    g games;
    s seasons;
    configured jsonb;
    fixed jsonb := '{"powerplay":{"end_turn":1,"end_randomness":0}}';
    bad jsonb;
    cap int;
BEGIN
    INSERT INTO games(slug,name,manifest) VALUES ('ants','Ants','{"limits":{"max_turns":500}}') RETURNING * INTO g;
    FOR i IN 1..5 LOOP
        INSERT INTO seasons(game_id,number,name,slug,visibility,entry,engine_digest,submissions_open_at,submissions_close_at)
        VALUES (g.id,i,'Test '||i,'test-'||i,CASE WHEN i=2 THEN 'private' ELSE 'public' END,
                'restricted','sha256:test',now()+interval '1 day',now()+interval '2 days')
        RETURNING * INTO s;
        ASSERT (s.rules ? 'powerplay') = (i=4), 'Wrong public season';
    END LOOP;
    SELECT * INTO STRICT s FROM seasons WHERE game_id=g.id AND number=4;
    ASSERT s.rules->'powerplay' = '{"enabled":true,"end_turn":0,"end_randomness":499}'::jsonb;
    ASSERT season_powerplay_input(g,4,'public','{}',s.rules) IS NULL;
    ASSERT season_powerplay_input(g,4,'private',fixed) IS NULL;
    ASSERT season_powerplay_input(g,5,'public',fixed) IS NULL;
    FOREACH cap IN ARRAY ARRAY[1,2,99,100,500,1000] LOOP
        UPDATE seasons SET rules=jsonb_build_object('powerplay',jsonb_build_object('end_turn',0,
            'end_randomness',cap-1),'execution',jsonb_build_object('enabled',true,'max_turns',cap))
        WHERE id=s.id RETURNING rules INTO configured;
        ASSERT season_powerplay_input(g,4,'public',configured-'powerplay') = configured;
        ASSERT powerplay_window_ok(configured->'powerplay',cap);
        ASSERT NOT powerplay_window_ok(configured->'powerplay',cap-1);
    END LOOP;
    -- An explicit full-game rule survives create, replacement and a round trip.
    UPDATE seasons SET rules='{"powerplay":{"end_turn":0,"end_randomness":0}}'
        WHERE id=s.id RETURNING rules INTO configured;
    ASSERT configured->'powerplay' = '{"enabled":true,"end_turn":0,"end_randomness":0}'::jsonb;
    ASSERT season_powerplay_input(g,4,'public',configured) = configured;
    ASSERT powerplay_window_ok(configured->'powerplay',1);
    ASSERT season_powerplay_input(g,4,'public','{"powerplay":{"end_turn":0,"end_randomness":1}}') IS NOT NULL;
    ASSERT season_powerplay_input(g,4,'public','{"powerplay":{"end_turn":0,"end_randomness":100}}') IS NOT NULL;
    ASSERT season_powerplay_input(g,4,'public','{"powerplay":{"end_turn":100,"end_randomness":30},
        "execution":{"enabled":true,"max_turns":131}}') IS NOT NULL;
    ASSERT season_powerplay_input(g,4,'public','{"powerplay":{"end_turn":100,"end_randomness":30},
        "execution":{"enabled":true,"max_turns":130}}') IS NULL;
    FOR bad IN SELECT value FROM jsonb_array_elements('[
        {"enabled":false},{"start_turn":1},{"end_turn":null},{"end_turn":501},
        {"end_turn":500},{"end_turn":499,"end_randomness":1},{"end_randomness":-1},
        {"end_randomness":3.5},{"end_turn":-1},{"end_turn":"100"},{"end_variation":5}
    ]') LOOP
        ASSERT season_powerplay_input(g,4,'public',jsonb_build_object('powerplay',
             (fixed->'powerplay')||bad),s.rules) IS NULL, bad::text;
    END LOOP;
    UPDATE seasons SET rules=fixed WHERE id=s.id RETURNING rules INTO configured;
    ASSERT configured #> '{powerplay,enabled}' = 'true'::jsonb;
    UPDATE seasons SET submissions_open_at=now()-interval '1 second' WHERE id=s.id;
    BEGIN
        UPDATE seasons SET rules='{"powerplay":{"end_turn":2,"end_randomness":0}}' WHERE id=s.id;
        RAISE EXCEPTION 'Changed live season';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
END $$;
ROLLBACK;
