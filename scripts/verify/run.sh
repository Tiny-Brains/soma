#!/usr/bin/env bash
# Walk the schema: every statement the two packages run against it, the scenario, the two fence
# races, and the runner gate's role exercised rather than asserted.
#
#   soma/scripts/verify/run.sh            # from anywhere; needs the db container up
#
# Creates a scratch database beside `soma`, applies the shipped migrations, PREPAREs every statement
# in statements.sql, walks scenario.sql, runs the two fence races with concurrent sessions, then
# applies the migrations alone to a second scratch database, checks they seed nothing an admin makes,
# and exercises the `runner_gate` role there. Both databases are dropped at the end. Nothing in
# `soma` or `orion_state` is touched.
#
# check-sql.sh checks that what Soma ships PARSES; this checks what the SCHEMA promises -- the
# runner gate's match statements (Kalam's, served here), the clocks' ladder statements, and the
# grants of `runner_gate`, the role every runner statement runs as.
set -euo pipefail
cd "$(dirname "$0")"
DB_CONTAINER="${DB_CONTAINER:-tinybrains-db-1}"
DB_USER="${DB_USER:-$(docker exec "$DB_CONTAINER" printenv POSTGRES_USER)}"
SHIPPED=$(mktemp)
trap 'rm -f "$SHIPPED"' EXIT
SCRATCH=soma_verify
DEPLOYED=soma_verify_deployed
MIGRATIONS=../../migrations
psql() { docker exec -i "$DB_CONTAINER" psql -U "$DB_USER" "$@"; }
strip() { grep -v '^PREPARE$' | grep -v 'all statements prepared'; }

# THE STATEMENTS UNDER TEST ARE READ OUT OF THE WORKFLOWS THAT SHIP THEM, not copied beside them.
# They used to be transcribed into statements.sql and compared, because a copy nobody compares is a
# copy that drifts -- a race "proved" against a stale copy proves a statement that does not exist.
# Since the statements live in `sql/*.sql` (Orion #332) the harness can simply read them, so there
# is no copy and nothing to drift: walking what ships is structural rather than asserted.
#
# statements.sql keeps only what NOTHING SHIPS -- the harness-only variants and reads.
#
# A name may be listed against SEVERAL tasks (n_version ships from three). That is an assertion of
# its own: the three must be the same statement, and one PREPARE is emitted for them.
# The clock tasks live inside TASK GROUPS, which is why the lookup below descends.
echo "===== the statements under test are the statements that ship ====="
python3 - "$SHIPPED" <<'PY'
import json, re, sys, pathlib
PAIRS = [("k_reap", "soma-clock-reap-run", "reap"), ("k_in_flight", "soma-clock-reap-run", "in_flight"),
         ("k_claim", "soma-gate-claim", "claim"),
         ("k_row", "soma-gate-claim", "row"), ("k_start", "soma-gate-start", "start"),
         ("k_release", "soma-gate-release", "release"), ("k_renew", "soma-gate-renew", "renew"),
         ("k_finish", "soma-gate-finish", "finish"),
         ("c_fence", "soma-clock-count-run", "fence"), ("c_batch_doc", "soma-clock-count-run", "batch"),
         ("c_priors", "soma-clock-count-run", "priors"), ("c_fold", "soma-clock-count-run", "fold"),
         ("c_held_why", "soma-clock-count-run", "held_why"),
         ("c_pass", "soma-clock-count-run", "pass"), ("c_reject", "soma-clock-count-run", "reject"),
         ("c_withdraw_pred", "soma-clock-count-run", "withdraw"),
         ("p_demand_doc", "soma-clock-pair-run", "demand"), ("p_trials", "soma-clock-pair-run", "trials"),
         ("p_insert", "soma-clock-pair-run", "insert"), ("w_sweep", "soma-clock-withdraw-run", "sweep"),
         ("n_version", "soma-clock-count-run", "notify_promoted"),
         ("n_version", "soma-clock-count-run", "notify_rejected"),
         ("n_version", "soma-clock-admit-run", "notify"),
         ("n_expired", "soma-clock-admit-run", "notify_expired"),
         ("n_results", "soma-clock-count-run", "notify_result"),
         ("n_ranks", "soma-clock-count-run", "notify_rank"),
         ("n_season", "soma-clock-withdraw-run", "notify_closed"),
         ("w_close", "soma-clock-withdraw-run", "close"),
         ("n_medal", "soma-clock-withdraw-run", "notify_medal"),
         ("w_snapshot", "soma-clock-withdraw-run", "snapshot"),
         ("x_frame", "soma-pub-matches-frame", "query"),
         ("x_events", "soma-pub-events", "record"),
         ("x_podium", "soma-pub-podium", "query"),
         ("x_status", "soma-pub-status", "query"),
         ("se_entry", "soma-admin-seasons-entry", "set"),
         ("sk_keys", "soma-user-season-runner-keys-list", "answer.read"),
         ("cm_thread", "soma-user-comments-create", "thread"),
         ("cm_post", "soma-user-comments-create", "post"),
         ("cm_why", "soma-user-comments-create", "why"),
         ("cm_reply", "soma-user-comments-create", "notify.notify_reply"),
         ("cm_reply", "soma-admin-comments-decide", "notify.notify_reply"),
         ("cm_decide", "soma-admin-comments-decide", "decide"),
         ("cm_lock", "soma-admin-threads-lock", "lock"),
         ("cm_threads", "soma-pub-threads", "query"),
         ("e_story_put", "soma-user-models-story-put", "write"),
         ("e_story_me", "soma-user-models-story", "read"),
         ("e_note_w", "soma-user-versions-update", "write"),
         ("e_note_r", "soma-user-versions-update", "read"),
         ("e_post_c", "soma-admin-posts-create", "write"),
         ("e_post_u", "soma-admin-posts-update", "write"),
         ("e_post_pub", "soma-pub-posts-get", "query"),
         ("e_send", "soma-admin-notify-send", "write"),
         ("e_pick_c", "soma-admin-picks-create", "write"),
         ("v_public", "soma-pub-versions-get", "query"),
         ("u_match", "soma-user-matches-get", "query"),
         ("m_insert", "soma-user-maps-add", "insert"),
         ("m_flip", "soma-user-maps-update", "flip"),
         ("a_verify", "soma-clock-admit-run", "verify"),
         ("a_classify", "soma-clock-admit-run", "classify"),
         ("a_expire", "soma-clock-admit-run", "expire"), ("a_claim", "soma-clock-admit-run", "claim"),
         ("a_batch_doc", "soma-clock-admit-run", "batch"), ("a_queue", "soma-clock-admit-run", "queue"),
         ("a_requeue", "soma-clock-admit-run", "requeue"), ("a_release", "soma-clock-admit-run", "release"),
         ("g_admit_claim", "soma-gate-admissions-claim", "claim"),
         ("g_admit_row", "soma-gate-admissions-claim", "row"),
         ("g_admit_waiting", "soma-gate-admissions-claim", "waiting"),
         ("g_admit_report", "soma-gate-admissions-report", "report"),
         ("g_admit_why", "soma-gate-admissions-report", "why"),
         ("b_insert", "soma-user-baselines-add", "insert"),
         ("b_ctx", "soma-user-baselines-add", "ctx"), ("b_fetch", "soma-user-baselines-add", "fetch"),
         ("s_why", "soma-user-submissions-create", "why"),
         ("u_signin", "soma-pub-auth", "upsert"),
         ("u_promote", "soma-pub-auth", "promote"),
         ("b_flip", "soma-user-baselines-update", "flip"),
         ("c_round", "soma-clock-count-run", "round"),
         ("w_schedule", "soma-clock-withdraw-run", "schedule"),
         ("w_announce", "soma-clock-withdraw-run", "announce"),
         ("n_round", "soma-clock-withdraw-run", "notify_round"),
         ("r_create", "soma-admin-seasons-rounds-create", "write"),
         ("r_create_why", "soma-admin-seasons-rounds-create", "why"),
         ("r_update", "soma-admin-seasons-rounds-update", "write"),
         ("r_update_why", "soma-admin-seasons-rounds-update", "why"),
         ("r_doc", "soma-admin-seasons-rounds", "read"),
         ("f_set", "soma-admin-seasons-fill", "set"),
         ("x_leaderboard", "soma-pub-leaderboard", "query"),
         ("g_register", "soma-gate-token", "register"),
         ("x_match", "soma-pub-matches-get", "query"),
         ("x_seasons", "soma-pub-seasons-list", "query"),
         ("x_playing", "soma-pub-playing", "query"),
         ("a_pin", "soma-pub-auth", "pin"),
         ("s_insert", "soma-user-submissions-create", "insert"),
         ("s_insert", "soma-user-submissions-reenter", "insert"),
         ("r_source", "soma-user-submissions-reenter", "source"),
         ("m_import", "soma-user-maps-import", "insert"),
         ("b_import", "soma-user-baselines-import", "insert"),
         ("n_season_send", "soma-user-season-notify-send", "write"),
         ("n_season_doc", "soma-user-season-notify", "read"),
         ("sa_audit", "soma-user-season-audit-list", "query"),
         ("p_add", "soma-user-participants-add", "insert"),
         ("p_notify", "soma-user-participants-add", "notify")]
prepared = pathlib.Path("statements.sql").read_text()
FRAGMENTS = (json.load(open("../../shared/soma.json")).get("fragments") or {})
def tasks(ts, prefix=""):
    """Every step, descending into groups and EXPANDING `use` steps from the shared fragments the way
    compile does: a fragment's ids are prefixed by the call site (`notify.notify_reply`), so a
    statement a fragment ships is read out of the workflow that uses it, as any other."""
    for t in ts:
        if "use" in t:
            frag = FRAGMENTS.get(t["use"]) or {}
            for f in tasks(frag.get("tasks") or [], prefix + t["id"] + "."):
                yield f
            continue
        t = dict(t, id=prefix + t["id"]) if prefix else t
        yield t
        yield from tasks(t.get("tasks", []), prefix)
def flat(sql):
    """Orion's `$sql` normal form: comments and runs of whitespace become one space.

    Both sides go through it, so a statement compares equal whether it is written inline, laid out
    over lines in a `.sql` file, or carries comments there -- which is exactly what `compile` does
    when it inlines the file, and why a comment edit moves no hash.
    """
    out, i, n = [], 0, len(sql)
    while i < n:
        c = sql[i]
        if c in "'\"":                                  # a literal or a quoted identifier
            j = i + 1
            while j < n:
                if sql[j] == c:
                    if j + 1 < n and sql[j + 1] == c:
                        j += 2
                        continue
                    j += 1
                    break
                j += 1
            out.append(sql[i:j]); i = j
        elif sql.startswith("--", i):
            j = sql.find("\n", i)
            out.append(" "); i = n if j == -1 else j
        elif sql.startswith("/*", i) and not sql.startswith(("/*+", "/*!"), i):
            j = sql.find("*/", i + 2)
            out.append(" "); i = n if j == -1 else j + 2
        else:
            out.append(c); i += 1
    return re.sub(r"\s+", " ", "".join(out)).strip().rstrip(";").strip()


def statement(query, wf):
    """The statement a task ships, whether it is written inline or in a `.sql` file.

    A long statement is `{"$sql": "../sql/<name>.sql"}`, resolved relative to the workflow that
    names it. Collapsing the file the way `flat()` collapses an inline string is the same normal
    form Orion's compile applies, so the comparison below is unaffected by which form is used.
    """
    if isinstance(query, dict):
        ref = query["$sql"]
        return (pathlib.Path("../../workflows") / wf).parent.joinpath(ref).resolve().read_text()
    return query

bad, out, seen = [], [], {}
for name, wf, task in PAIRS:
    doc = json.load(open(f"../../workflows/{wf}.json"))
    # A looping clock keeps its once-per-run statements (the fence, the batch, the claim) in
    # loop.setup, which a walk of `tasks` alone would never see.
    found = [t for t in tasks(doc.get("loop", {}).get("setup", []) + doc["tasks"]) if t["id"] == task]
    if not found:
        bad.append(f"{name}: workflows/{wf}.json ships no task '{task}'")
        continue
    shipped = statement(found[0]["function"]["input"]["query"], wf)
    if name in seen:
        # The same name from a second task: they must be the same statement.
        if flat(seen[name][0]) != flat(shipped):
            bad.append(f"{name}: workflows/{wf}.json / {task} differs from "
                       f"workflows/{seen[name][1]}.json / {seen[name][2]}")
        continue
    seen[name] = (shipped, wf, task)
    out.append(f"-- workflows/{wf}.json / {task}\nPREPARE {name} AS\n{shipped.strip()};\n")
    if re.search(r"^PREPARE %s\b" % re.escape(name), prepared, re.M):
        bad.append(f"{name}: statements.sql also PREPAREs it — it ships, so it is read, not copied")

for b in bad:
    print(f"  FAIL {b}")
if bad:
    sys.exit(1)
pathlib.Path(sys.argv[1]).write_text("\n".join(out))
print(f"  {len(out)} shipped statement(s) read from the workflows that ship them: OK")
PY

psql -d postgres -q -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS $SCRATCH" -c "CREATE DATABASE $SCRATCH"
cat "$MIGRATIONS"/*.sql \
  | psql -d "$SCRATCH" -q -v ON_ERROR_STOP=1
echo "all migrations: OK"
psql -d "$SCRATCH" -q -v ON_ERROR_STOP=1 < powerplay.sql
echo "powerplay: OK"

echo "===== the walk ====="
cat "$SHIPPED" statements.sql scenario.sql | psql -d "$SCRATCH" 2>&1 | strip

echo "===== race 1: a newer claim holds the fence row; the stale fold must block, then write nothing ====="
( cat "$SHIPPED" statements.sql race1_hold.sql | psql -d "$SCRATCH" -q > race1_hold.log 2>&1 ) &
sleep 2
cat "$SHIPPED" statements.sql race1_probe.sql | psql -d "$SCRATCH" -q 2>&1 | strip
wait; strip < race1_hold.log

echo "===== race 2: the live fold holds FOR SHARE; the newer claim must block, then succeed ====="
( cat "$SHIPPED" statements.sql race2_hold.sql | psql -d "$SCRATCH" -q > race2_hold.log 2>&1 ) &
sleep 2
cat "$SHIPPED" statements.sql race2_probe.sql | psql -d "$SCRATCH" -q 2>&1 | strip
wait; strip < race2_hold.log

rm -f race1_hold.log race2_hold.log

# The deployed shape: the migrations alone, which is all a fresh platform database holds before its
# first bootstrap. Checks they seed nothing an admin makes -- seasons, their boards and baselines,
# runner keys and accounts are made on the admin pages -- and that the Kalam role's grants are
# exactly its execution columns, run rather than asserted.
echo "===== the deployed schema: migrations alone ====="
psql -d postgres -q -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS $DEPLOYED" -c "CREATE DATABASE $DEPLOYED"
cat "$MIGRATIONS"/*.sql \
  | psql -d "$DEPLOYED" -q -v ON_ERROR_STOP=1
psql -d "$DEPLOYED" -q -v ON_ERROR_STOP=1 <<'SQL'
\pset footer off
DO $$
DECLARE n int;
BEGIN
    -- NOTHING AN ADMIN MAKES IS SEEDED. The clock rows are the only data the migrations write; the
    -- game is bootstrap's, and everything else is made through the routes an admin page calls.
    SELECT count(*) INTO n FROM games;          ASSERT n = 0, format('the migrations wrote %s games', n);
    SELECT count(*) INTO n FROM seasons;        ASSERT n = 0, format('the migrations wrote %s seasons', n);
    SELECT count(*) INTO n FROM season_maps;    ASSERT n = 0, format('the migrations wrote %s season maps', n);
    SELECT count(*) INTO n FROM users;          ASSERT n = 0, format('the migrations made %s accounts', n);
    SELECT count(*) INTO n FROM models;         ASSERT n = 0, format('the migrations wrote %s models', n);
    SELECT count(*) INTO n FROM model_versions; ASSERT n = 0, format('the migrations wrote %s versions', n);
    SELECT count(*) INTO n FROM ratings;        ASSERT n = 0, format('the migrations wrote %s ratings', n);
    SELECT count(*) INTO n FROM runner_keys;    ASSERT n = 0, format('the migrations wrote %s runner keys', n);

    -- The runner gate reads the tables a match and an admission are played from, holds runner
    -- identity, and writes only the columns a runner reports. The two table-wide writes are INSERT
    -- on `runners` (a runner self-registers) and on `match_frames` (finish's last frame).
    SELECT count(*) INTO n FROM information_schema.table_privileges
      WHERE grantee = 'runner_gate' AND privilege_type <> 'SELECT'
        AND (table_name, privilege_type) NOT IN (('runners', 'INSERT'), ('match_frames', 'INSERT'));
    ASSERT n = 0, format('runner_gate holds %s table-wide writes beyond INSERT on runners and match_frames', n);

    SELECT count(*) INTO n FROM information_schema.table_privileges
      WHERE grantee = 'runner_gate' AND privilege_type = 'SELECT'
        AND table_name NOT IN ('matches', 'match_seats', 'runners', 'live_runners',
                               'live_runner_keys', 'admissions', 'evaluation_suites', 'match_evaluations');
    ASSERT n = 0, format('runner_gate can read %s tables whole that it must not', n);

    -- What an account was told and how it wants to be told are Soma's, like its sessions: the role
    -- that plays matches may not read or write either table, and 0002 grants nothing so it cannot.
    SELECT count(*) INTO n
      FROM (VALUES ('notifications'), ('notification_settings')) AS t (tbl),
           (VALUES ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE')) AS p (priv)
     WHERE has_table_privilege('runner_gate', t.tbl, p.priv);
    ASSERT n = 0, format('runner_gate holds %s privileges on the notification tables', n);

    SELECT count(*) INTO n FROM information_schema.column_privileges
      WHERE grantee = 'runner_gate' AND privilege_type = 'UPDATE'
        AND (table_name, column_name) NOT IN (
            ('matches','status'), ('matches','claim_token'), ('matches','lease_expires_at'),
            ('matches','lapses'), ('matches','refusals'), ('matches','first_refused_at'),
            ('matches','reason'),
            ('matches','turns'), ('matches','played_ms'), ('matches','engine_digest_played'),
            ('matches','orion_version'), ('matches','replay_key'), ('matches','played_at'),
            ('matches','fault_reason'), ('matches','closed_at'), ('matches','played_by'),
            ('matches','listed'),
            ('match_seats','rank'), ('match_seats','score'), ('match_seats','strikes'),
            ('match_seats','infer_us_total'), ('match_seats','infer_us_max'),
            ('match_seats','infer_turns'), ('match_seats','components'),
            ('match_evaluations','saved_map'), ('match_evaluations','saved_digest'),
            ('match_evaluations','components'), ('match_evaluations','committed_at'),
            ('runner_keys','last_used_at'),
            ('runners','label'), ('runners','engine_digest'), ('runners','node_version'),
            ('runners','orion_version'), ('runners','ops_budget'), ('runners','arch'),
            ('runners','last_seen_at'),
            ('admissions','runner_id'), ('admissions','claim_token'),
            ('admissions','lease_expires_at'), ('admissions','attempts'), ('admissions','report'),
            ('admissions','reported_at'));
    ASSERT n = 0, format('runner_gate can write %s columns outside its grant', n);

    RAISE NOTICE 'nothing seeded, grants: OK';
END $$;
SQL

# What the runner gate's role can and cannot do, run rather than read off information_schema. The
# grants above say the right words; this proves they bite. `SET ROLE` rather than a login, because
# the migration deliberately sets no password -- the credential is deployment configuration.
echo "===== the runner_gate role, exercised ====="
psql -d "$DEPLOYED" -q -v ON_ERROR_STOP=1 <<'SQL'
\pset footer off
-- The game as bootstrap registers it and a live season as an admin creates it; two baselines in play
-- and one board, as an upload, an admission and two enables leave them; then one claimable match,
-- written as Soma (pair) would write it.
INSERT INTO games (slug, name, active_engine_digest) VALUES ('ants', 'Ants', 'sha256:fixture');
INSERT INTO seasons (game_id, number, name, slug, engine_digest, submissions_open_at, submissions_close_at)
SELECT g.id, 1, 'Fixture', 'fixture', g.active_engine_digest, now(), now() + interval '1 day'
  FROM games g WHERE g.slug = 'ants';
INSERT INTO users (handle, role) VALUES ('baseline.fixture-a', 'baseline'), ('baseline.fixture-b', 'baseline');
INSERT INTO models (owner_id, game_id, name)
SELECT u.id, g.id, substr(u.handle, 10) FROM users u, games g WHERE u.role = 'baseline' AND g.slug = 'ants';
INSERT INTO model_versions (model_id, game_id, season_id, version, status, weight_class,
                            weights_hash, manifest_hash, orion_version)
SELECT e.id, e.game_id, s.id, 1, 'active', 'nano', 'sha256:w-' || e.name, 'sha256:m-' || e.name, '1.9.0'
  FROM models e JOIN seasons s ON s.game_id = e.game_id AND s.closed_at IS NULL;
INSERT INTO season_maps (season_id, map_id, players, rows, cols, digest, board, enabled, added_by)
SELECT s.id, 'fixture', 2, 24, 24, 'sha256:fixture', '{"id": "fixture"}', true,
       (SELECT id FROM users WHERE handle = 'baseline.fixture-a')
  FROM seasons s WHERE s.closed_at IS NULL;
INSERT INTO matches (id, game_id, season_id, engine_digest, seed, season_map_id, seat_count, ladders)
SELECT '11111111-1111-1111-1111-111111111111', g.id, s.id, s.engine_digest, 1, sm.id, 2,
       ARRAY['open']::ladder[]
  FROM games g JOIN seasons s ON s.game_id = g.id AND s.closed_at IS NULL
  JOIN season_maps sm ON sm.season_id = s.id WHERE g.slug = 'ants';
INSERT INTO match_seats (match_id, seat, version_id, weights_hash, manifest_hash)
SELECT '11111111-1111-1111-1111-111111111111', row_number() OVER (ORDER BY m.id) - 1,
       m.id, m.weights_hash, m.manifest_hash
  FROM model_versions m LIMIT 2;

DO $$
DECLARE denied text;
BEGIN
    SET LOCAL ROLE runner_gate;

    -- What it MUST be able to do: claim, start, and finish its own rows.
    UPDATE matches SET status = 'claimed', claim_token = gen_random_uuid(),
                       lease_expires_at = now() + interval '60 s'
     WHERE id = '11111111-1111-1111-1111-111111111111';
    UPDATE match_seats SET rank = 1, score = 10, strikes = 0
     WHERE match_id = '11111111-1111-1111-1111-111111111111' AND seat = 0;
    RAISE NOTICE 'runner_gate can claim a match and report a seat: OK';

    -- What it MUST NOT be able to do. Each of these is a way a runner could reach into
    -- the ladder if the grant were wrong, and each must be refused by Postgres, not by convention.
    BEGIN  UPDATE ratings SET mu = 99;                    denied := NULL;
    EXCEPTION WHEN insufficient_privilege THEN denied := 'ratings'; END;
    ASSERT denied = 'ratings', 'runner_gate must not be able to write a rating';

    BEGIN  UPDATE model_versions SET status = 'active';   denied := NULL;
    EXCEPTION WHEN insufficient_privilege THEN denied := 'model_versions'; END;
    ASSERT denied = 'model_versions', 'runner_gate must not be able to promote a version';
    -- and it cannot reach the entry either, which is Soma's alone
    BEGIN  PERFORM count(*) FROM models;                  denied := NULL;
    EXCEPTION WHEN insufficient_privilege THEN denied := 'models'; END;
    ASSERT denied = 'models', 'runner_gate must not be able to read the entries';

    BEGIN  UPDATE clocks SET epoch = 99;                  denied := NULL;
    EXCEPTION WHEN insufficient_privilege THEN denied := 'clocks'; END;
    ASSERT denied = 'clocks', 'runner_gate must not be able to move a fence';

    BEGIN  INSERT INTO rating_events (version_id, ladder, seq, mu_after, sigma_after)
           SELECT id, 'open', 9, 1, 1 FROM model_versions LIMIT 1;  denied := NULL;
    EXCEPTION WHEN insufficient_privilege THEN denied := 'rating_events'; END;
    ASSERT denied = 'rating_events', 'runner_gate must not be able to write a rating event';

    BEGIN  SELECT count(*) INTO denied FROM users;        denied := NULL;
    EXCEPTION WHEN insufficient_privilege THEN denied := 'users'; END;
    ASSERT denied = 'users', 'runner_gate must not be able to read users';

    BEGIN  SELECT count(*) INTO denied FROM notifications; denied := NULL;
    EXCEPTION WHEN insufficient_privilege THEN denied := 'notifications'; END;
    ASSERT denied = 'notifications', 'runner_gate must not be able to read notifications';

    -- And the column grant, not just the table one: it may write its own columns of `matches` and
    -- no others. Marking a match rated is count's, and the status-shape constraint plus this grant
    -- are together why "a runner writes no rating" is a fact rather than a promise.
    BEGIN  UPDATE matches SET rated_at = now();           denied := NULL;
    EXCEPTION WHEN insufficient_privilege THEN denied := 'matches.rated_at'; END;
    ASSERT denied = 'matches.rated_at', 'runner_gate must not be able to mark a match rated';

    BEGIN  UPDATE matches SET withdrawn_reason = 'nope';  denied := NULL;
    EXCEPTION WHEN insufficient_privilege THEN denied := 'matches.withdrawn_reason'; END;
    ASSERT denied = 'matches.withdrawn_reason', 'runner_gate must not be able to cancel a match';

    RAISE NOTICE 'runner_gate is refused ratings, models, model_versions, clocks, rating_events, users, notifications, and the columns that are not its own: OK';
END $$;
SQL

psql -d postgres -q -v ON_ERROR_STOP=1 -c "DROP DATABASE $SCRATCH" -c "DROP DATABASE $DEPLOYED"
echo "scratch databases dropped"
