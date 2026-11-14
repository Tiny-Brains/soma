WITH b AS (
    SELECT ($3)::jsonb AS v ),
h AS (
    SELECT season_map_header(b.v) AS h, 'sha256:' || encode(sha256(convert_to(b.v::text, 'UTF8')),
            'hex') AS digest
    FROM b ),
se AS (
    SELECT s.id, s.closed_at, s.engine_digest, g.manifest -> 'limits' -> 'boards' AS limits,
           (g.manifest ? 'catalogue') AS scenario
    FROM seasons s
    JOIN games g ON g.id = s.game_id
    WHERE g.slug = ($1)::text
    AND s.slug = ($2)::text )
SELECT json_build_object( 'season', EXISTS (SELECT 1
        FROM se), 'closed', (SELECT se.closed_at IS NOT NULL
        FROM se), 'header', h.h, 'scenario', (SELECT se.scenario FROM se),
        'name_problem', CASE WHEN (SELECT se.scenario FROM se) THEN NULL
                             ELSE season_map_name_problem(h.h) END,
        'limits', (SELECT se.limits FROM se),
        -- A scenario cartridge declares a catalogue, not a two-seat board envelope. Its own
        -- worldgen is the authority; this is the shape a season row needs (one robot, a grid the
        -- cartridge's 50 mm cells and 2,560-cell ceiling allow).
        'within', coalesce((SELECT CASE
            WHEN se.scenario THEN (h.h ->> 'players')::int = 1
                 AND (h.h ->> 'rows')::int BETWEEN 8 AND 2560
                 AND (h.h ->> 'cols')::int BETWEEN 8 AND 2560
            ELSE season_map_within(h.h, se.limits)
        END FROM se), false), 'engine', json_build_object('season', (SELECT se.engine_digest
            FROM se), 'node', ($4)::text), 'engine_ok', coalesce((SELECT se.engine_digest = ($4)::text
            FROM se), false), 'existing', (SELECT json_build_object('map_id', sm.map_id, 'enabled',
                sm.enabled, 'same_id', sm.map_id = h.h ->> 'id')
        FROM season_maps sm
        JOIN se ON se.id = sm.season_id
        WHERE sm.map_id = h.h ->> 'id'
        OR sm.digest = h.digest
        ORDER BY (sm.map_id = h.h ->> 'id') DESC
        LIMIT 1)) AS body
FROM h
