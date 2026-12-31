#!/usr/bin/env sh
# The Soma node: one image that serves the platform and prepares the database it serves from.
#
#   soma serve        (the default) migrate Orion's state, load this image's package, run orion-server
#   soma bootstrap    one-shot, BEFORE any node starts: orion_state, the schema, the game, the
#                     runner_gate role, the engine digest and the cartridge. Nothing an admin makes:
#                     seasons, their boards and baselines, and runner keys are made on the admin
#                     pages, and no image carries a model
#
# THE PACKAGE IS IN THE IMAGE, AND THE NODE APPLIES IT ITSELF. There is no loader service and no
# loader fork: `serve` compiles the set into an artifact and `[packages] apply` in soma.toml.tmpl
# does the rest, holding /readyz at 503 until the package is serving and stopping the node if it
# cannot be. `apply` is idempotent by content, so a restart with the same image is a no-op and
# every node of a cluster may list it.
#
# BOOTSTRAP IS A SEPARATE COMMAND BECAUSE OF ONE ORDERING FACT: a cluster-mode orion-server cannot
# start until `orion_state` EXISTS -- migrate does not create a database, it migrates into one. So
# the database work runs first, as a one-shot of this same image, and the nodes wait on it.
set -eu

PKG="${SOMA_PKG_DIR:-/pkg/soma}"
CARTRIDGE="${SOMA_CARTRIDGE_DIR:-/pkg/cartridge}"

# THE NUMBERS A DEPLOYMENT SIZES THIS NODE WITH: the two connector pools, Orion's state pool, the
# cron lanes, every rate limit and the two cache TTLs. soma.toml.tmpl holds each default ONCE, as
# ${NAME:-default} -- and that fallback fires only when the name is UNSET. An empty value
# substitutes as empty and stops the line being TOML -- the same trap serve() normalises
# SOMA_ALLOW_PRIVATE_URLS and SOMA_COOKIE_SECURE for. Compose passes every one of these as
# `${NAME:-}`, which is empty far more often than it
# is set, so empty is turned back into unset here; that is what keeps a default in one file
# instead of a second copy in each compose file, free to drift.
#
# Anything but digits is refused BY NAME. Spliced into the template it would surface as a TOML
# parse error naming a line the operator never wrote, on a node that then does not start.
#
# OUT HERE, NOT IN serve(), so EVERY command through this entrypoint sees a normalised environment
# -- `soma serve`, and the `exec "$@"` escape hatch a debugging session uses. Run orion-server
# DIRECTLY in this container (`docker compose exec soma orion-server validate-config -c ...`) and
# you bypass this: the template then substitutes the empty values compose passes and refuses to
# parse. Go through the entrypoint instead: `docker compose exec soma soma orion-server ...`.
for v in \
  SOMA_DB_MAX_CONNECTIONS SOMA_DB_CONNECT_TIMEOUT_MS \
  SOMA_GATE_DB_MAX_CONNECTIONS SOMA_GATE_DB_CONNECT_TIMEOUT_MS \
  SOMA_STATE_DB_MAX_CONNECTIONS SOMA_STATE_DB_MIN_CONNECTIONS SOMA_STATE_DB_ACQUIRE_TIMEOUT_SECS \
  SOMA_CRON_WORKERS \
  SOMA_RATE_PUBLIC_RPS SOMA_RATE_PUBLIC_BURST \
  SOMA_RATE_SESSION_RPS SOMA_RATE_SESSION_BURST \
  SOMA_RATE_PER_USER_READ_RPS SOMA_RATE_PER_USER_READ_BURST \
  SOMA_RATE_PER_USER_WRITE_RPS SOMA_RATE_PER_USER_WRITE_BURST \
  SOMA_RATE_PER_ADMIN_BOARD_RPS SOMA_RATE_PER_ADMIN_BOARD_BURST \
  SOMA_RATE_RUNNER_RPS SOMA_RATE_RUNNER_BURST \
  SOMA_RATE_RUNNER_TOKEN_RPS SOMA_RATE_RUNNER_TOKEN_BURST \
  SOMA_RATE_PER_RUNNER_RPS SOMA_RATE_PER_RUNNER_BURST \
  SOMA_RATE_SIGNIN_RPS SOMA_RATE_SIGNIN_BURST \
  SOMA_HOT_CACHE_TTL_SECS SOMA_SEASON_CACHE_TTL_SECS
do
  eval "value=\${$v-}"
  case "$value" in
    "") unset "$v" ;;
    *[!0-9]*)
      echo "$v must be a whole number, not '$value' -- it is spliced into the node's config" >&2
      exit 1 ;;
  esac
done

# ---------------------------------------------------------------------------- serve
serve() {
  # orion-server substitutes ${NAME:-default} from this environment as it reads the file, so nothing
  # is rendered to disk.
  CFG="${ORION_CONFIG_TEMPLATE:-/etc/orion/soma.toml.tmpl}"
  [ -r "$CFG" ] || { echo "instance config not readable at $CFG" >&2; exit 1; }
  : "${ORION_STATE_DB_URL:?ORION_STATE_DB_URL is required -- the Orion state database (orion_state)}"
  : "${ORION_ADMIN_KEY:?ORION_ADMIN_KEY is required -- the package is loaded over the admin API}"

  # [vars] allow_private_urls must substitute to a bare TOML BOOLEAN, and `${X:-false}` falls back
  # only when X is UNSET -- an empty value substitutes as empty and the line stops being TOML. Every
  # connector but soma-cache reads it, so this is normalised here rather than trusted to a caller:
  # a deployment writing `1`, `yes` or nothing at all gets a boolean either way.
  case "${SOMA_ALLOW_PRIVATE_URLS:-}" in
    1|true|yes|on) SOMA_ALLOW_PRIVATE_URLS=true ;;
    *)             SOMA_ALLOW_PRIVATE_URLS=false ;;
  esac
  export SOMA_ALLOW_PRIVATE_URLS

  # [vars] cookie_secure must substitute to a bare TOML boolean. Browsers refuse to store a Secure
  # cookie from an http:// origin, so a plain-http stack sets 0.
  case "${SOMA_COOKIE_SECURE:-1}" in
    0|false|no) SOMA_COOKIE_SECURE=false ;;
    *)          SOMA_COOKIE_SECURE=true ;;
  esac
  export SOMA_COOKIE_SECURE

  # [vars] admin_ids: `provider:subject` pairs, comma-separated (a GitHub id is `github:<id>`). Spaces
  # are dropped; anything without the provider:subject shape is refused, because a bare id or a login
  # here would match nobody and say nothing -- and a login is the wrong key anyway, since a provider
  # frees a renamed one for anyone to register.
  SOMA_ADMIN_IDS=$(printf '%s' "${SOMA_ADMIN_IDS:-}" | tr -d ' \t\r\n')
  if [ -z "$SOMA_ADMIN_IDS" ]; then
    echo "==> SOMA_ADMIN_IDS is empty: sign-in makes nobody an admin"
  elif printf '%s' "$SOMA_ADMIN_IDS" | grep -Eq '^[a-z0-9]+(-[a-z0-9]+)*:[^,]+(,[a-z0-9]+(-[a-z0-9]+)*:[^,]+)*$'; then
    echo "==> $(printf '%s' "$SOMA_ADMIN_IDS" | tr ',' '\n' | grep -c .) account(s) are admins by deployment"
  else
    echo "SOMA_ADMIN_IDS must be provider:subject pairs, comma-separated (e.g. github:1234567), not logins" >&2
    echo "    web's scripts/setup/admin-user.sh <github-login> looks a GitHub id up" >&2
    exit 1
  fi
  export SOMA_ADMIN_IDS

  # [vars] oauth_redirect_uri: a {provider} template. Defaulted HERE, not in soma.toml.tmpl, for the
  # same reason as auth_providers below -- `{provider}` carries a `}` that would close a
  # ${...:-default} early. Compose sets it in the stack; this covers a bare `docker run`.
  if [ -z "${OAUTH_REDIRECT_URI:-}" ]; then
    OAUTH_REDIRECT_URI='http://localhost:5173/v1/auth/{provider}/callback'
  fi
  export OAUTH_REDIRECT_URI

  # [vars] auth_providers: the sign-in buttons GET /v1/auth-providers serves, a JSON array of
  # {slug,label}. Defaulted HERE rather than in soma.toml.tmpl because the default carries `}`, which
  # would close a ${...:-default} substitution early and mangle the value. Empty or unset falls back
  # to GitHub alone; a deployment adding a provider sets the whole array.
  if [ -z "${SOMA_AUTH_PROVIDERS:-}" ]; then
    SOMA_AUTH_PROVIDERS='[{"slug":"github","label":"GitHub"}]'
  fi
  export SOMA_AUTH_PROVIDERS


  # The engine this node loads, which [vars] engine_digest names so a map upload can refuse a season
  # pinned to another one: validating a board on a different engine proves nothing about the one
  # that will play it.
  SOMA_ENGINE_DIGEST=$(cat "$CARTRIDGE/engine-digest" 2>/dev/null || true)
  export SOMA_ENGINE_DIGEST

  # The rating plugin this node loads, which [vars] rating_digest names so a season's record can pin
  # what rated it -- the same sha256 its signature is over.
  SOMA_RATING_DIGEST=$(sha256sum /pkg/soma/plugins/tb-rating/tb-rating.wasm 2>/dev/null | cut -d' ' -f1)
  SOMA_RATING_DIGEST=${SOMA_RATING_DIGEST:+sha256:$SOMA_RATING_DIGEST}
  export SOMA_RATING_DIGEST

  # Doubles as the readiness probe for Postgres. soma.toml.tmpl sets auto_migrate = false, because a
  # cluster may not migrate at boot from every node at once; this is the step that satisfies it.
  #
  # `--wait` retries only what means "not accepting connections yet" -- a refused or reset
  # connection, an unresolvable host, a server starting up -- and stops at once on a wrong password
  # or an unknown database, which is what `has soma bootstrap run?` used to be guessed from. It
  # says what it is waiting for on each retry, so a stuck boot names its own reason.
  echo "==> migrating state"
  orion-server -c "$CFG" migrate --wait 60s

  # THE PACKAGE THIS IMAGE CARRIES, compiled into the artifact `[packages] apply` names. Applying
  # it is the server's own job now (soma.toml.tmpl): it holds /readyz at 503 until the package is
  # serving and stops the node if it cannot be. So there is no fork here, nothing polling /readyz,
  # and no /health assertion -- the failure those existed to catch is an invariant of the boot.
  #
  # `--version content` names the version after the artifact's content hash, so an unchanged image
  # compiles to the version already applied and the apply is a no-op. `--name` is not passed:
  # shared/package.json carries it, with the `requires.orion` range this binary is checked against.
  ARTIFACT="${SOMA_ARTIFACT:-/var/lib/orion/soma.package.json}"
  export SOMA_ARTIFACT="$ARTIFACT"
  echo "==> compiling the soma package"
  orion-server compile "$PKG" --version content -o "$ARTIFACT" > /dev/null

  echo "==> starting orion-server with $CFG"
  exec orion-server -c "$CFG"
}

# ---------------------------------------------------------------------------- bootstrap
# The database as a precondition, not as a fixture. Each step is convergent, so this runs on every
# bring-up:
#
#   orion_state   Orion's own state is not Soma's data: same server, separate database, so Soma's
#                 schema can be rebuilt without losing the loaded package.
#   the schema    migrations/, applied when the database is EMPTY. Not applied over an existing one:
#                 0001_init.sql is pre-release and rewritten in place, so re-applying it is an error
#                 and not an upgrade. The digest of what was applied is kept as a per-database
#                 setting, and a rewrite that has not reached this database is REFUSED by name
#                 rather than surfacing as a missing relation on a clock tick hours later.
#   the roles     runner_gate, created by the migration with LOGIN
#                 and no password, so the committed schema ships no secret; and a statement timeout
#                 on both roles that connect to this database for the node (below)
#   the engine    the digest of the cartridge component this image was built with, declared as a
#                 patch (the live season takes it) or, with ENGINE_RELEASE=1, a release (refused
#                 while a season is live). A runner whose digest differs claims nothing, for ever.
#   the cartridge games.manifest and games.reference_observations, what admission validates against
#
# No step here writes a model, a map or a bucket object: a season's baselines and boards are uploaded
# into it by an admin, and baselines are admitted like any submission.
DB="${SOMA_DB_URL:-}"
ADMIN_DB="${SOMA_ADMIN_DB_URL:-}"
MIGRATIONS="$PKG/migrations"
GAME="${GAME:-ants}"

psql_db() { psql "$DB" -q -v ON_ERROR_STOP=1 "$@"; }

migration_files() { ls -1 "$MIGRATIONS"/*.sql 2>/dev/null || true; }

# Over the CONTENT, concatenated in filename order. Not over the names: a rename that changes
# nothing should not read as a schema change.
schema_digest() {
  files=$(migration_files)
  [ -n "$files" ] || { echo "no migrations at $MIGRATIONS" >&2; exit 1; }
  # shellcheck disable=SC2086
  cat $files | sha256sum | cut -d' ' -f1
}

# WHERE THE APPLIED DIGEST LIVES: a table of bootstrap's own, not
# `ALTER DATABASE ... SET tinybrains.schema_digest`.
#
# A customized GUC -- one with a dot and no registered definition -- can only be set at database
# level by a REAL superuser, because PostgreSQL has no definition to read a privilege level from. No
# managed provider grants that: Cloud SQL's `cloudsqlsuperuser` is not one, and neither is RDS's
# `rds_superuser`. The old form died there with `permission denied to set parameter`, having already
# applied the schema -- so the database was left built but unrecorded. The local stack hid it
# completely, because its `soma` role owns the container's postgres outright.
#
# The table is created HERE rather than in a migration, deliberately: migration bookkeeping is not
# part of the schema it tracks (Orion's own state database does the same), and keeping it out means
# adding it does not move the digest the migrations hash -- every database already built from them
# stays current instead of being refused.
ensure_schema_meta() {
  psql_db <<'SQL'
-- One row, enforced by the primary key and the CHECK together. `singleton` and not `only`:
-- ONLY is reserved (SELECT ... FROM ONLY t) and does not parse as a column name unquoted.
CREATE TABLE IF NOT EXISTS public.soma_schema (
  singleton  boolean     PRIMARY KEY DEFAULT true CHECK (singleton),
  digest     text        NOT NULL,
  applied_at timestamptz NOT NULL DEFAULT now()
);
SQL
}

# The table first, then the old GUC, so a database recorded before this change is still CHECKED
# rather than silently adopted. `record_schema_digest` then moves it into the table.
read_schema_digest() {
  psql -X "$DB" -At -c "SELECT coalesce((SELECT digest FROM public.soma_schema), nullif(current_setting('tinybrains.schema_digest', true), ''), '')"
}

record_schema_digest() {
  psql_db -v d="$1" <<'SQL'
INSERT INTO public.soma_schema (singleton, digest) VALUES (true, :'d')
ON CONFLICT (singleton) DO UPDATE SET digest = EXCLUDED.digest, applied_at = now();
SQL
}

# Stage every installed cartridge before touching the games table. Keep the
# season check and both registrations in one transaction, including metadata.
release_engines() (
  batch=$(mktemp)
  trap 'rm -f "$batch"' EXIT
  for cart in "$@"; do
    game=${cart%%:*}; dir=${cart#*:}
    [ -r "$dir/engine-digest" ] || continue
    digest=$(cat "$dir/engine-digest")
    [ -n "$digest" ] || exit 1
    jq -ce --arg slug "$game" --arg digest "$digest" \
      --slurpfile ref "$dir/reference/observations.json" '
      select(.budgets.adapter_ops_max and ($ref[0].observations | type == "array"))
      | {slug:$slug, digest:$digest, manifest:., observations:$ref[0].observations}
    ' "$dir/cartridge.json" >> "$batch" || {
      echo "REFUSED: invalid cartridge for $game" >&2
      exit 1
    }
  done
  [ -s "$batch" ] || { echo "REFUSED: no cartridges to release" >&2; exit 1; }

  # Read large observations from a file so they never hit the argv size limit.
  psql_db -X -1 -f - -v batch="$batch" <<'SQL'
\set carts `jq -cs . :'batch'`
CREATE TEMP TABLE release_games ON COMMIT DROP AS
SELECT * FROM jsonb_to_recordset(:'carts'::jsonb)
  AS c(slug text, digest text, manifest jsonb, observations jsonb);
LOCK TABLE seasons IN SHARE MODE;
DO $$
DECLARE blocked text;
BEGIN
  SELECT string_agg(DISTINCT g.slug, ', ') INTO blocked
    FROM release_games c JOIN games g USING (slug)
    JOIN seasons s ON s.game_id = g.id
   WHERE s.closed_at IS NULL
     AND (g.active_engine_digest, g.manifest, g.reference_observations)
         IS DISTINCT FROM (c.digest, c.manifest, c.observations);
  IF blocked IS NOT NULL THEN
    RAISE EXCEPTION 'REFUSED: unclosed seasons for %. Close them before releasing engines.', blocked;
  END IF;
END $$;
INSERT INTO games (slug, name, active_engine_digest, manifest, reference_observations, enabled)
SELECT slug, initcap(slug), digest, manifest, observations, slug <> 'slam' FROM release_games
ON CONFLICT (slug) DO UPDATE SET active_engine_digest = EXCLUDED.active_engine_digest,
  manifest = EXCLUDED.manifest, reference_observations = EXCLUDED.reference_observations;
SQL
  psql -X "$DB" -At -c "SELECT '    ' || slug || ': engine ' || left(active_engine_digest, 19) || '..., adapter_ops_max=' || (manifest -> 'budgets' ->> 'adapter_ops_max') || ', ' || jsonb_array_length(reference_observations) || ' observation(s)' FROM games ORDER BY slug"
)

bootstrap() {
  [ -n "$DB" ] || { echo "SOMA_DB_URL is required -- the platform database, as its owner" >&2; exit 1; }
  [ -n "$ADMIN_DB" ] || { echo "SOMA_ADMIN_DB_URL is required -- the maintenance database (.../postgres), for CREATE DATABASE" >&2; exit 1; }
  # This is maintenance, not the node: the statement timeout set on the roles below is not ours.
  export PGOPTIONS="${PGOPTIONS:-} -c statement_timeout=0"

  echo "==> waiting for postgres"
  i=0
  until psql -X "$ADMIN_DB" -At -c 'SELECT 1' > /dev/null 2>&1; do
    i=$((i + 1))
    [ "$i" -lt 60 ] || { echo "postgres did not become reachable in time" >&2; psql -X "$ADMIN_DB" -c 'SELECT 1'; exit 1; }
    sleep 2
  done

  echo "==> orion_state"
  # CREATE DATABASE cannot run inside a transaction block, so it is built as text and run by \gexec
  # -- which is also what makes it a no-op when the database is already there.
  psql -X "$ADMIN_DB" -q -v ON_ERROR_STOP=1 <<'SQL'
SELECT format('CREATE DATABASE orion_state OWNER %I', current_user)
 WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'orion_state')\gexec
SQL

  want=$(schema_digest)
  ensure_schema_meta
  have=$(read_schema_digest)
  present=$(psql -X "$DB" -At -c "SELECT CASE WHEN to_regclass('public.games') IS NULL THEN 'no' ELSE 'yes' END")
  if [ "$present" = "no" ]; then
    echo "==> applying the schema"
    for f in $(migration_files); do
      psql_db -f "$f"
      echo "    $(basename "$f")"
    done
    record_schema_digest "$want"
  elif [ "$want" = "$(cat "$MIGRATIONS"/000[1-6]_*.sql | sha256sum | cut -d' ' -f1)" ] &&
       [ -n "$have" ] && [ "$have" != "$want" ]; then
    # Only recognized base and local draft layouts can upgrade.
    availability="$MIGRATIONS/0005_game_availability.sql"
    visibility="$MIGRATIONS/0005_visibility.sql"
    powerplay="$MIGRATIONS/0006_powerplay.sql"
    case "$have" in
      "$(cat "$MIGRATIONS"/000[1-4]_*.sql | sha256sum | cut -d' ' -f1)") set -- -f "$availability" -f "$visibility" -f "$powerplay" ;;
      "$(cat "$MIGRATIONS"/000[1-4]_*.sql "$availability" | sha256sum | cut -d' ' -f1)") set -- -f "$visibility" -f "$powerplay" ;;
      "$(cat "$MIGRATIONS"/000[1-4]_*.sql "$availability" "$visibility" | sha256sum | cut -d' ' -f1)") set -- -f "$powerplay" ;;
      "$( { cat "$MIGRATIONS"/000[1-6]_*.sql; printf '\n'; } | sha256sum | cut -d' ' -f1)") set -- ;;
      "$(cat "$MIGRATIONS"/000[1-4]_*.sql "$availability" "$powerplay" | sha256sum | cut -d' ' -f1)") set -- -f "$visibility" ;;
      "$(cat "$MIGRATIONS"/000[1-4]_*.sql "$powerplay" | sha256sum | cut -d' ' -f1)") set -- -f "$availability" -f "$visibility" ;;
      # Earlier local Season 3 draft digests (prior 0006_powerplay.sql with/without 0005_game_availability.sql).
      2bf22071110ac9e16eb7f9e19aed799fc34b737d4a5ab695fe93e96098b5ad24) set -- -f "$visibility" ;;
      49ebba44e76f8b03dff1a18e5e57cf90ef4beeed7aaca1d3b963609b44a767ec) set -- -f "$availability" -f "$visibility" ;;
      *) echo "REFUSED: unknown schema digest $have. Verify migrations before upgrading." >&2; exit 1 ;;
    esac
    echo "==> upgrading game availability, visibility and season powerplay"
    psql -X "$DB" -v ON_ERROR_STOP=1 -v d="$want" --single-transaction "$@" -f - <<'SQL'
INSERT INTO public.soma_schema (singleton, digest) VALUES (true, :'d')
ON CONFLICT (singleton) DO UPDATE SET digest = EXCLUDED.digest, applied_at = now();
SQL
  elif [ -z "$have" ]; then
    if [ "$(psql -X "$DB" -At -c "SELECT count(*) FROM pg_trigger WHERE tgrelid='public.seasons'::regclass AND tgname='season_powerplay'")" != 1 ]; then
      echo "REFUSED: unversioned schema lacks the powerplay migration" >&2
      exit 1
    fi
    if [ "$(psql -X "$DB" -At -c "SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='games' AND column_name='enabled' AND to_regprocedure('notification_visible(notifications)') IS NOT NULL")" != 1 ]; then
      echo "REFUSED: unversioned database lacks game availability or visibility functions. Verify the schema before upgrading." >&2
      exit 1
    fi
    # A database from before digests were recorded: the schema cannot be checked after the fact, so
    # it is ADOPTED -- once, loudly -- rather than refused.
    echo "==> the schema is present but carries no digest; adopting ${want%${want#????????}}... as applied"
    record_schema_digest "$want"
  elif [ "$have" != "$want" ]; then
    echo "REFUSED: the schema in this database is not the one this image's migrations describe." >&2
    echo "    applied  sha256:$have" >&2
    echo "    in image sha256:$want" >&2
    echo "The schema is pre-release -- 0001_init.sql is rewritten in place, not extended -- so this is a" >&2
    echo "rewrite that has not reached this database. Rebuild it, or throw the volume away." >&2
    exit 1
  else
    echo "==> the schema is current (sha256:${want%${want#????????}}...)"
    # Idempotent, and it is what carries a GUC-era database into the table.
    record_schema_digest "$want"
  fi

  echo "==> role passwords"
  # Through stdin rather than -c: psql expands :'var' in a script, not in a -c string.
  psql_db -v pw="${RUNNER_GATE_DB_PASSWORD:?RUNNER_GATE_DB_PASSWORD is required -- the role the runner gate runs as}" <<'SQL'
ALTER ROLE runner_gate WITH LOGIN PASSWORD :'pw';
SQL

  # A STATEMENT THE NODE HAS ABANDONED MUST NOT KEEP RUNNING. Every db connector gives up on a
  # query at its `query_timeout_ms` and drops the connection, but PostgreSQL does not notice a
  # client that has gone until it tries to answer it, so the statement runs on. A clock that fires
  # faster than that -- pair, every 15 s -- then starts a new copy beside the old one on every tick,
  # and on a small instance the copies are what take the database down: each one slows the next, and
  # none of them is ever cancelled. So both roles that serve the node carry a server-side
  # statement_timeout a little longer than the longest connector timeout: the node always gives up
  # first and sees its own error, and the database then frees the work nobody is waiting for. It is
  # read from the connectors in this image, so the two cannot drift apart, and set per role IN this
  # database only: orion_state and the maintenance database are Orion's and the operator's.
  #
  # A maintenance session -- this one, a cutover, a backfill -- connects as the same owner and must
  # opt out with `PGOPTIONS='-c statement_timeout=0'`, as bootstrap does at its top.
  query_ms=$(jq -s '[.[] | select(.config.type == "db") | .config.query_timeout_ms | numbers] | max // empty' \
    "$PKG"/connectors/*.json)
  [ -n "$query_ms" ] || { echo "no db connector in $PKG/connectors declares a numeric query_timeout_ms" >&2; exit 1; }
  timeout_ms=$((query_ms + ${SOMA_STATEMENT_TIMEOUT_GRACE_MS:-5000}))
  echo "==> statement timeout ${timeout_ms} ms (the connectors give up at ${query_ms})"
  psql_db -v t="${timeout_ms}ms" <<'SQL'
SELECT format('ALTER ROLE %I IN DATABASE %I SET statement_timeout = %L', r, current_database(), :'t')
  FROM unnest(ARRAY[current_user::text, 'runner_gate']) AS r
\gexec
SQL

  # BOTH GAMES, ONE NODE. Soma serves every game its image carries; each cartridge registers its
  # own game row, manifest, reference observations and engine digest. A missing second cartridge is
  # an older image and is skipped rather than failing a single-game deployment.
  set -- ants:/pkg/cartridge slam:/pkg/cartridge-slam
  if [ "${ENGINE_RELEASE:-0}" = "1" ]; then
    release_engines "$@"
    echo "==> done"
    return
  fi
  for cart in "$@"; do
  GAME=${cart%%:*}; CARTRIDGE=${cart#*:}
  [ -r "$CARTRIDGE/engine-digest" ] || continue
  digest=$(cat "$CARTRIDGE/engine-digest")
  manifest="$CARTRIDGE/cartridge.json"
  observations="$CARTRIDGE/reference/observations.json"
  echo "==> the cartridge: $GAME $(cat "$CARTRIDGE/release"), engine $digest"

  # The game row, when this database has none. The digest is declared below either way.
  psql_db -v g="$GAME" -v d="$digest" <<'SQL'
INSERT INTO games (slug, name, active_engine_digest, enabled)
VALUES (:'g', initcap(:'g'), :'d', :'g' <> 'slam')
ON CONFLICT (slug) DO NOTHING;
SQL

  echo "==> declaring the engine (a patch: EVERY live season takes it too)"
  # Seasons overlap (N30), so the patch re-stamps every live season of the game and their pending
  # matches, not one -- and the release above is refused while ANY season is live. Only `pending`
  # rows are re-stamped: a claimed, running or finished row records the engine it was ACTUALLY
  # played on, and that record is what makes a skew visible. The roster epoch bumps so a pair run
  # mid-plan halts and re-reads.
  psql_db -v d="$digest" -v g="$GAME" <<'SQL'
UPDATE games SET active_engine_digest = :'d' WHERE slug = :'g' AND active_engine_digest IS DISTINCT FROM :'d';
WITH s AS (
    UPDATE seasons s SET engine_digest = :'d'
      FROM games g
     WHERE g.id = s.game_id AND g.slug = :'g'
       AND s.closed_at IS NULL AND s.engine_digest <> :'d'
 RETURNING s.id)
UPDATE clocks c SET epoch = c.epoch + 1, updated_at = now() FROM s WHERE c.key = 'roster';
UPDATE matches m SET engine_digest = :'d'
  FROM seasons s JOIN games g ON g.id = s.game_id
 WHERE s.id = m.season_id AND g.slug = :'g' AND s.closed_at IS NULL
   AND m.status = 'pending' AND m.engine_digest IS DISTINCT FROM :'d';
SQL

  echo "==> registering the cartridge"
  jq -e '.budgets.adapter_ops_max' "$manifest" > /dev/null \
    || { echo "$manifest declares no budgets.adapter_ops_max" >&2; exit 1; }
  # The file is an OBJECT and the column is an ARRAY, so the array is taken out. THE DOCUMENTS GO IN
  # THROUGH psql's OWN BACKTICKS, NOT `-v m="$(...)"`: an argument is capped at 128 KiB by the kernel
  # and the reference set is 355 KB, so a backtick's pipe is the only way in that has no ceiling.
  obs_file=$(mktemp)
  jq -ce '.observations | select(type == "array")' "$observations" > "$obs_file" \
    || { echo "$observations has no 'observations' array" >&2; exit 1; }
  psql_db -v mfile="$manifest" -v ofile="$obs_file" -v g="$GAME" <<'SQL'
\set m `jq -c . :'mfile'`
\set o `cat :'ofile'`
UPDATE games SET manifest = :'m'::jsonb, reference_observations = :'o'::jsonb WHERE slug = :'g';
SQL
  rm -f "$obs_file"
  psql -X "$DB" -At -c "SELECT '    ' || slug || ': engine ' || left(active_engine_digest, 19) || '..., adapter_ops_max=' || (manifest -> 'budgets' ->> 'adapter_ops_max') || ', ' || jsonb_array_length(reference_observations) || ' observation(s)' FROM games"
  done
  echo "==> done"
}

case "${1:-serve}" in
  serve)     serve ;;
  bootstrap) bootstrap ;;
  *) exec "$@" ;;
esac
