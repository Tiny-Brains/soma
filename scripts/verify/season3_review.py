"""Offline integration checks. Run with python scripts/verify/season3_review.py.

Requires local postgres:16-alpine and SOMA_IMAGE with both cartridges.
All writes use a private, temporary database. No published ports or persistent database volumes.
"""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import uuid

ROOT = Path(__file__).resolve().parents[2]
NAME = "s3-review-" + uuid.uuid4().hex[:12]
IMAGE = os.environ.get("SOMA_IMAGE", "tinybrains/soma:s3-local")


def docker(*args, stdin=None, check=True):
    return subprocess.run(["docker", *args], input=stdin, text=True, check=check,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT)


def sql(statement):
    return docker("exec", "-i", NAME, "psql", "-XqAt", "-U", "postgres", "-d", "review",
                  "-v", "ON_ERROR_STOP=1", stdin=statement).stdout.strip()


def bootstrap(release=True):
    return docker("run", "--rm", "--pull=never", "--network", NAME,
                  "-v", f"{ROOT}:/review:ro", "-e", "SOMA_PKG_DIR=/review",
                  "-e", f"ENGINE_RELEASE={int(release)}",
                  "-e", f"SOMA_DB_URL=postgres://postgres@{NAME}/review",
                  "-e", f"SOMA_ADMIN_DB_URL=postgres://postgres@{NAME}/postgres",
                  "-e", "RUNNER_GATE_DB_PASSWORD=disposable-test",
                  "--entrypoint", "sh", IMAGE, "/review/docker/entrypoint.sh", "bootstrap",
                  check=False)


def verify():
    result = bootstrap()
    assert result.returncode == 0, result.stdout
    # Only in this disposable database, simulate the previous 0006 file ending.
    migrations = b"".join(f.read_bytes() for f in sorted((ROOT / "migrations").glob("*.sql")))
    digest = hashlib.sha256(migrations).hexdigest()
    previous = hashlib.sha256(migrations + b"\n").hexdigest()
    unknown = hashlib.sha256(migrations + b"unrelated").hexdigest()
    for stored, accepted in [(unknown, False), (previous, True)]:
        sql(f"UPDATE soma_schema SET digest='{stored}'")
        checked = bootstrap()
        assert (checked.returncode == 0) == accepted, checked.stdout
        if not accepted:
            assert "REFUSED" in checked.stdout, checked.stdout
        assert sql("SELECT digest FROM soma_schema") == (digest if accepted else stored)
    print("Prior 0006 checksum accepted and unrelated checksum refused")
    snapshot = """SELECT slug, active_engine_digest, md5(manifest::text),
                  md5(reference_observations::text) FROM games ORDER BY slug"""
    initial = sql(snapshot)
    assert len(initial.splitlines()) == 2, initial
    sql("""
        UPDATE games SET active_engine_digest='sha256:previous', manifest='{}' WHERE slug='ants';
        INSERT INTO seasons(game_id,number,name,slug,engine_digest,submissions_open_at,submissions_close_at)
        SELECT id,1,'Block release','block-release',active_engine_digest,now(),now()+interval '1 day'
        FROM games WHERE slug='slam';
    """)
    # Unchanged SLAM with an unclosed season must not block releasing Ants.
    unchanged_ok = bootstrap()
    assert unchanged_ok.returncode == 0 and sql(snapshot) == initial, unchanged_ok.stdout
    # When SLAM also changes while unclosed, the whole release is refused and Ants rolls back.
    sql("""
        UPDATE games SET active_engine_digest='sha256:previous', manifest='{}'
         WHERE slug IN ('ants', 'slam');
    """)
    before = sql(snapshot)
    refused = bootstrap()
    assert refused.returncode and "unclosed seasons for slam" in refused.stdout, refused.stdout
    assert sql(snapshot) == before, "partial cartridge release"
    result = bootstrap(release=False)
    assert result.returncode == 0 and sql(snapshot) == initial, result.stdout
    print("Release, unchanged-game bypass, blocked SLAM rollback and patch mode passed")

    create = json.loads((ROOT / "workflows/soma-admin-seasons-create.json").read_text())
    refusal = next(t for t in create["tasks"] if t["id"] == "invalid_rules")["with"]
    message = refusal["body"]["detail"]
    assert refusal["status"] == 422 and "both to zero" in message and "below the match limit" in message
    edit = (ROOT / "sql/soma-user-seasons-update-edit.sql").read_text()
    # Simulate two tabs. The second loaded a 150-turn cap before the first changed it.
    sql("""
        INSERT INTO users(id,handle,role) VALUES ('00000000-0000-0000-0000-000000000001','tester','admin');
        INSERT INTO seasons(game_id,number,name,slug,engine_digest,submissions_open_at,submissions_close_at)
        SELECT id,1,'One','one',active_engine_digest,now(),now()+interval '1 day' FROM games WHERE slug='ants';
        INSERT INTO seasons(game_id,number,name,slug,engine_digest,submissions_open_at,submissions_close_at)
        SELECT id,2,'Two','two',active_engine_digest,now(),now()+interval '1 day' FROM games WHERE slug='ants';
        INSERT INTO seasons(game_id,number,name,slug,engine_digest,submissions_open_at,submissions_close_at,rules)
        SELECT id,3,'Three','three',active_engine_digest,now()+interval '1 day',now()+interval '2 days',
          '{"execution":{"enabled":true,"max_turns":150}}' FROM games WHERE slug='ants';
    """)
    def patch(rules, powerplay):
        def arg(value):
            return "NULL" if value is None else "'" + json.dumps(value) + "'"
        sql(f"""PREPARE edit AS {edit};
            EXECUTE edit('ants','three',NULL,NULL,{arg(rules)},NULL,
                         '00000000-0000-0000-0000-000000000001',{arg(powerplay)});""")

    def current():
        return json.loads(sql("SELECT rules FROM seasons WHERE slug='three'"))

    newer = current()
    newer["execution"]["max_turns"] = 200
    patch(newer, None)
    assert current() == newer
    auto = {"automatic": True}
    patch(None, auto)
    newer["powerplay"]["end_randomness"] = 199
    assert current() == newer, "automatic used the stale 150-turn cap"
    full = dict(enabled=True, end_turn=0, end_randomness=0)
    patch(None, full)
    expected = dict(newer, powerplay=full)
    assert current() == expected, "powerplay overwrote a concurrent edit"
    patch(None, dict(full, end_randomness=200))
    patch(newer, full)
    patch(newer, auto)
    patch(None, dict(auto, end_turn=0))
    patch(None, {"automatic": False})
    assert current() == expected
    assert sql("SELECT count(*) FROM audit_log WHERE action='season.update'") == "3"
    print("Full rules, automatic cap refresh, partial edit, zero pair, invalid and mixed payloads passed")


if __name__ == "__main__":
    docker("network", "create", "--internal", NAME)
    try:
        db = docker("run", "-d", "--pull=never", "--name", NAME, "--network", NAME,
                    "--tmpfs", "/var/lib/postgresql/data", "-e", "POSTGRES_DB=review",
                    "-e", "POSTGRES_HOST_AUTH_METHOD=trust", "postgres:16-alpine").stdout.strip()
        try:
            verify()
        finally:
            docker("rm", "-f", db)
    except subprocess.CalledProcessError as exc:
        print(exc.stdout)
        raise
    finally:
        docker("network", "rm", NAME)
