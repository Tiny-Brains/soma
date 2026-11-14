-- 0004_evaluation_retry.sql -- retries for a one-seat evaluation visit.
--
-- A visit is complete only when an attempt commits a saved map. A failed, struck or uncommitted
-- attempt is retried with the SAME pinned initial map, under a new attempt number; it never advances
-- the sequence. The public aggregate reads one row per visit (the committed attempt, else the latest
-- attempt), so a retry can never count twice.

BEGIN;

ALTER TABLE evaluation_suites
    ADD COLUMN retry_max smallint NOT NULL DEFAULT 2
    CONSTRAINT evaluation_suites_retry_max CHECK (retry_max BETWEEN 0 AND 10);

ALTER TABLE match_evaluations
    ADD COLUMN attempt smallint NOT NULL DEFAULT 0
    CONSTRAINT match_evaluations_attempt CHECK (attempt >= 0);

-- Replace the one-row-per-visit key with one row per attempt. Existing rows are attempt 0.
ALTER TABLE match_evaluations
    DROP CONSTRAINT match_evaluations_suite_id_version_id_visit_key;
ALTER TABLE match_evaluations
    ADD CONSTRAINT match_evaluations_suite_version_visit_attempt
    UNIQUE (suite_id, version_id, visit, attempt);

CREATE INDEX match_evaluations_attempt_idx
    ON match_evaluations (suite_id, version_id, visit, attempt DESC);

COMMIT;
