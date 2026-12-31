-- Keep the existing rule vocabulary and validator. Leave opened competitions unchanged.
ALTER FUNCTION season_rule_spec() RENAME TO season_rule_spec_before_powerplay;
CREATE FUNCTION season_rule_spec()
RETURNS TABLE (block text, key text, kind text, lo float8, hi float8, allowed text[])
LANGUAGE sql IMMUTABLE ROWS 90 AS $$
    SELECT * FROM season_rule_spec_before_powerplay()
    UNION ALL VALUES
      ('powerplay','enabled','bool',NULL::float8,NULL::float8,NULL::text[]),
      ('powerplay','end_turn','int',0,1000,NULL),
      ('powerplay','end_randomness','int',0,1000,NULL);
$$;

-- Only public seasons count. number is the ordering key, not the public ordinal.
CREATE FUNCTION season_powerplay_required(g games, ordinal int, audience text)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT g.slug = 'ants' AND audience = 'public' AND
        (SELECT count(*) FROM seasons s WHERE s.game_id = g.id
          AND s.visibility = 'public' AND s.number < ordinal) = 2
$$;

-- Match the execution precedence. The deployment fallback is 1000 in soma.toml.
CREATE FUNCTION powerplay_limit(r jsonb, manifest jsonb)
RETURNS int LANGUAGE sql IMMUTABLE AS $$
    SELECT coalesce(CASE WHEN r #> '{execution,enabled}' = 'true'::jsonb
                          THEN (r #>> '{execution,max_turns}')::int END,
                    (manifest #>> '{limits,max_turns}')::int, 1000)
$$;

-- Turns are zero-based. The last food turn is drawn inclusively from base
-- through base + spread. Two configured zeros preserve normal spawning.
CREATE FUNCTION powerplay_window_ok(p jsonb, cap int)
RETURNS boolean LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    base int;
    spread int;
BEGIN
    IF p->'enabled' IS DISTINCT FROM 'true'::jsonb
       OR jsonb_typeof(p->'end_turn') IS DISTINCT FROM 'number'
       OR jsonb_typeof(p->'end_randomness') IS DISTINCT FROM 'number'
       OR (p->>'end_turn') !~ '^[0-9]{1,4}$'
       OR (p->>'end_randomness') !~ '^[0-9]{1,4}$' THEN RETURN false; END IF;
    base := (p->>'end_turn')::int;
    spread := (p->>'end_randomness')::int;
    RETURN cap BETWEEN 1 AND 1000 AND base + spread < cap;
END $$;

-- Default to every playable last food turn. A one-turn game is always full-game.
-- Replacement rules must retain the block. NULL means an invalid request.
CREATE FUNCTION season_powerplay_input(g games, ordinal int, audience text, r jsonb,
                                      previous jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    p jsonb := r->'powerplay';
    cap int;
BEGIN
    IF jsonb_typeof(r) IS DISTINCT FROM 'object' THEN RETURN NULL; END IF;
    IF NOT season_powerplay_required(g,ordinal,audience) THEN
        IF p IS NULL AND season_rules_ok(r) THEN RETURN r; END IF;
        RETURN NULL;
    END IF;
    cap := powerplay_limit(r,g.manifest);
    IF cap NOT BETWEEN 1 AND 1000 THEN RETURN NULL; END IF;
    IF p IS NULL THEN
        IF previous IS NOT NULL THEN RETURN NULL; END IF;
        p := jsonb_build_object('end_turn',0,'end_randomness',cap-1);
    END IF;
    IF jsonb_typeof(p) <> 'object' THEN RETURN NULL; END IF;
    p := '{"enabled":true}'::jsonb || p;
    r := jsonb_set(r,'{powerplay}',p);
    IF powerplay_window_ok(p,cap) AND season_rules_ok(r) THEN RETURN r; END IF;
    RETURN NULL;
EXCEPTION WHEN data_exception THEN RETURN NULL;
END $$;

CREATE FUNCTION apply_season_powerplay() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    g games;
BEGIN
    IF TG_OP = 'UPDATE' AND NEW.rules IS NOT DISTINCT FROM OLD.rules THEN RETURN NEW; END IF;
    SELECT * INTO STRICT g FROM games WHERE id = NEW.game_id;
    IF TG_OP = 'UPDATE' AND OLD.rules ? 'powerplay' AND now() >= OLD.submissions_open_at
       AND (OLD.rules->'powerplay' IS DISTINCT FROM NEW.rules->'powerplay'
            OR powerplay_limit(OLD.rules,g.manifest) IS DISTINCT FROM powerplay_limit(NEW.rules,g.manifest)) THEN
        RAISE EXCEPTION 'Powerplay rules are frozen' USING ERRCODE = '23514';
    END IF;
    IF NOT (NEW.rules ? 'powerplay') AND NOT season_powerplay_required(g,NEW.number,NEW.visibility) THEN
        RETURN NEW;
    END IF;
    NEW.rules := season_powerplay_input(g,NEW.number,NEW.visibility,NEW.rules,
        CASE WHEN TG_OP = 'UPDATE' THEN OLD.rules END);
    IF NEW.rules IS NULL THEN
        RAISE EXCEPTION 'Invalid season rules or powerplay window' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER season_powerplay BEFORE INSERT OR UPDATE OF rules ON seasons
FOR EACH ROW EXECUTE FUNCTION apply_season_powerplay();

-- A scheduled S3 may have been created before this release. Leave any
-- competition that already opened untouched, just like the admin edit route.
UPDATE seasons s
   SET rules = s.rules || jsonb_build_object('powerplay',jsonb_build_object(
       'end_turn',0,'end_randomness',powerplay_limit(s.rules,g.manifest)-1))
  FROM games g
 WHERE g.id = s.game_id AND s.closed_at IS NULL AND s.submissions_open_at > now()
   AND season_powerplay_required(g,s.number,s.visibility)
   AND NOT (s.rules ? 'powerplay');

-- The claim requires both an opted-in runner and a matching capable release.
GRANT SELECT (active_engine_digest) ON games TO runner_gate;
