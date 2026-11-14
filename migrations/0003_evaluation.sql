-- 0003_evaluation.sql -- the one-seat evaluation path and its saved maps.
--
-- Phase 6 reuses `matches` for a single-seat evaluation run so the lease, claim token, start and
-- finish fences stay one implementation. A match with `evaluation_suite_id` set is not a rated
-- game: it has no ladders, it is never listed, and count/ratings must ignore it. This file adds the
-- identity and the result components; the scheduler and the public report are statements over it.
--
-- The pre-release schema is rebuilt rather than migrated, so this is a fresh migration as well as
-- the upgrade path for a database created by 0001.

BEGIN;

-- A board now has one or more seats. A season's rated games still require an opponent; that rule
-- lives in pair and in matches.ladders, not in the board's own shape, because a SLAM evaluation is
-- one robot on a one-player scenario.
ALTER TABLE season_maps DROP CONSTRAINT season_maps_players;
ALTER TABLE season_maps ADD CONSTRAINT season_maps_players CHECK (players >= 1);

ALTER TABLE matches DROP CONSTRAINT matches_seat_count;
ALTER TABLE matches ADD CONSTRAINT matches_seat_count CHECK (seat_count >= 1);

-- The calibrated components, per seat. Null for a game that only reports a total, which is every
-- game before SLAM's calibrated scoring. The total stays in `score`; this is the explanation.
ALTER TABLE match_seats ADD COLUMN components jsonb;
ALTER TABLE match_seats ADD CONSTRAINT match_seats_components
    CHECK (components IS NULL OR jsonb_typeof(components) = 'object');

-- ---------------------------------------------------------------- evaluation suites
--
-- A suite is the comparable set: one game, one engine, one scoring version, one seed root, and an
-- ordered list of visits. `visits` is the season data, whole:
--
--   [{"map_id":"simple-room","location":"home-a","seed":11,"visit":0}, ...]
--
-- `map_id` names a season_maps row; the scheduler pins the board it resolves to. A suite is closed
-- when a replacement suite for the same season starts, so results never mix across a scoring or
-- scenario change.
CREATE TABLE evaluation_suites (
    id             uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
    season_id      uuid        NOT NULL REFERENCES seasons (id) ON DELETE CASCADE,
    game_id        uuid        NOT NULL REFERENCES games (id),
    engine_digest  text        NOT NULL,
    slug           text        NOT NULL,
    scoring        text        NOT NULL,
    seed           bigint      NOT NULL,
    visits         jsonb       NOT NULL,
    created_at     timestamptz NOT NULL DEFAULT now(),
    closed_at      timestamptz,

    UNIQUE (season_id, slug),
    CONSTRAINT evaluation_suites_slug CHECK (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$' AND char_length(slug) <= 64),
    CONSTRAINT evaluation_suites_visits CHECK (jsonb_typeof(visits) = 'array'
                                                AND jsonb_array_length(visits) > 0)
);

-- One row for one model version's one visit in one suite. The match row already carries the board,
-- seed, engine and seat; this carries the ordered-visit identity and the map handed forward.
CREATE TABLE match_evaluations (
    match_id       uuid        PRIMARY KEY REFERENCES matches (id) ON DELETE CASCADE,
    suite_id       uuid        NOT NULL REFERENCES evaluation_suites (id) ON DELETE CASCADE,
    version_id     uuid        NOT NULL REFERENCES model_versions (id),
    visit          int         NOT NULL,
    location_id    text        NOT NULL,
    -- The snapshot this visit was queued with, and its digest. Null for a fresh visit.
    initial_map    jsonb,
    initial_digest text,
    -- What the accepted finish submitted for the next visit. Written under the claim token.
    saved_map      jsonb,
    saved_digest   text,
    components     jsonb,
    committed_at   timestamptz,

    UNIQUE (suite_id, version_id, visit),
    CONSTRAINT match_evaluations_visit CHECK (visit >= 0),
    CONSTRAINT match_evaluations_initial CHECK ((initial_map IS NULL) = (initial_digest IS NULL)),
    CONSTRAINT match_evaluations_saved   CHECK ((saved_map IS NULL) = (saved_digest IS NULL)),
    CONSTRAINT match_evaluations_map     CHECK ((initial_map IS NULL OR jsonb_typeof(initial_map) = 'object')
                                                 AND (saved_map IS NULL OR jsonb_typeof(saved_map) = 'object')),
    CONSTRAINT match_evaluations_components CHECK (components IS NULL OR jsonb_typeof(components) = 'object')
);

-- A match carries its suite so count can leave evaluation rows out of the ladder with one predicate.
-- The visit and version are copied onto the row so the scheduler can insert the match, its seat and
-- its evaluation identity in one statement and read the source columns back from RETURNING.
ALTER TABLE matches ADD COLUMN evaluation_suite_id uuid REFERENCES evaluation_suites (id);
ALTER TABLE matches ADD COLUMN evaluation_version_id uuid REFERENCES model_versions (id);
ALTER TABLE matches ADD COLUMN evaluation_visit int;

CREATE INDEX match_evaluations_suite_version_idx
    ON match_evaluations (suite_id, version_id, visit);
CREATE INDEX matches_evaluation_idx
    ON matches (evaluation_suite_id)
    WHERE evaluation_suite_id IS NOT NULL;

-- The runner gate reads the suite/visit identity and writes the map and components on finish.
-- It never writes suite identity, visits or the board: those are the scheduler's.
GRANT USAGE ON SCHEMA public TO runner_gate;
GRANT SELECT ON evaluation_suites, match_evaluations TO runner_gate;
GRANT UPDATE (saved_map, saved_digest, components, committed_at) ON match_evaluations TO runner_gate;
GRANT UPDATE (components) ON match_seats TO runner_gate;

COMMIT;
