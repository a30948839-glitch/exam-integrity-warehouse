-- =============================================================================
-- Exam Attempt & Integrity Analytics Warehouse
-- 02_warehouse_views.sql -- Star / snowflake reporting views
-- Target dialect: PostgreSQL 15+
-- Idempotent: safe to run more than once.
--
-- Privacy model:
--   * analytics views never expose selected_option, response_text, ip_hash,
--     device_fingerprint, proctor metadata or the raw answer key.
--   * student_id and attempt_id are never exposed. They are replaced by
--     deterministic SHA-256 pseudonyms (student_key, attempt_key).
--   * vw_exam_item_stats suppresses small cohorts (attempt_count < 20).
--
-- Run as the schema owner (the views read core with the owner's rights, so
-- BI roles do not need any privilege on the core schema).
-- =============================================================================

-- -----------------------------------------------------------------------------
-- Pseudonymization helper
-- Hash = SHA-256( salt || ':' || namespace || ':' || value ), hex encoded.
-- The salt comes from the GUC "warehouse.pseudonym_salt" when set; otherwise a
-- local development default is used. Changing the salt rotates ALL keys.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION analytics.pseudonymize(p_value TEXT, p_namespace TEXT DEFAULT 'default')
RETURNS TEXT
LANGUAGE sql
STABLE
STRICT
SET search_path = pg_catalog
AS $$
    SELECT encode(
        sha256(
            convert_to(
                COALESCE(NULLIF(current_setting('warehouse.pseudonym_salt', true), ''), 'exam-warehouse-local-salt')
                || ':' || p_namespace || ':' || p_value,
                'UTF8'
            )
        ),
        'hex'
    );
$$;

COMMENT ON FUNCTION analytics.pseudonymize(TEXT, TEXT) IS
'Returns a keyed-looking SHA-256 pseudonym. Set warehouse.pseudonym_salt in the server config; never expose the raw value.';

-- -----------------------------------------------------------------------------
-- dim_exam: one row per exam version
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW analytics.dim_exam AS
SELECT
    e.exam_id                                   AS exam_key,
    e.exam_code,
    e.exam_title,
    e.subject,
    e.exam_version,
    e.duration_minutes,
    e.max_score,
    e.pass_score,
    ROUND(100.0 * e.pass_score / NULLIF(e.max_score, 0), 2) AS pass_pct,
    e.status                                    AS exam_status,
    e.started_at,
    e.closed_at
FROM core.exams e;

COMMENT ON VIEW analytics.dim_exam IS 'Grain: one row per exam version (exam_key). Descriptive attributes only.';

-- -----------------------------------------------------------------------------
-- dim_question: one row per question
-- The answer key (correct_option) is intentionally NOT exposed.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW analytics.dim_question AS
SELECT
    q.question_id      AS question_key,
    q.exam_id          AS exam_key,
    q.question_code,
    q.question_order,
    q.question_type,
    q.topic,
    q.max_points,
    q.expected_correct_pct,
    q.baseline_seconds
FROM core.questions q;

COMMENT ON VIEW analytics.dim_question IS 'Grain: one row per question (question_key), snowflaked to dim_exam. Answer keys are excluded.';

-- -----------------------------------------------------------------------------
-- dim_student: one row per distinct pseudo student
-- Only the SHA-256 student_key is exposed; student_id is never selected.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW analytics.dim_student AS
SELECT DISTINCT
    analytics.pseudonymize(a.student_id, 'student') AS student_key,
    'sha256'::TEXT                                  AS hash_algorithm,
    'v1'::TEXT                                      AS pseudonym_version
FROM core.attempts a;

COMMENT ON VIEW analytics.dim_student IS 'Grain: one row per distinct pseudonymous student (student_key = SHA-256 hash). No raw student_id.';

-- -----------------------------------------------------------------------------
-- fact_attempts: one row per attempt (all statuses, so VOIDED stays visible)
-- attempt_id is replaced by the hashed attempt_key.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW analytics.fact_attempts AS
SELECT
    analytics.pseudonymize(a.attempt_id::TEXT, 'attempt') AS attempt_key,
    a.exam_id                                             AS exam_key,
    analytics.pseudonymize(a.student_id, 'student')       AS student_key,
    a.status                                              AS attempt_status,
    a.started_at,
    a.submitted_at,
    a.duration_seconds,
    a.score,
    a.max_score,
    CASE
        WHEN a.score IS NULL OR a.max_score = 0 THEN NULL
        ELSE ROUND(100.0 * a.score / a.max_score, 2)
    END                                                   AS score_pct,
    CASE
        WHEN a.score IS NULL THEN NULL
        ELSE a.score >= e.pass_score
    END                                                   AS is_passed
FROM core.attempts a
JOIN core.exams e ON e.exam_id = a.exam_id;

COMMENT ON VIEW analytics.fact_attempts IS
'Grain: one row per attempt (attempt_key), for every status. Measures: duration_seconds, score, max_score, score_pct, is_passed.';

-- -----------------------------------------------------------------------------
-- fact_attempt_answers: one row per (attempt, question) answer
-- Excludes selected_option, response_text and the answer key.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW analytics.fact_attempt_answers AS
SELECT
    analytics.pseudonymize(aa.attempt_answer_id::TEXT, 'attempt_answer') AS answer_key,
    analytics.pseudonymize(aa.attempt_id::TEXT, 'attempt')               AS attempt_key,
    q.question_id                                                        AS question_key,
    q.exam_id                                                            AS exam_key,
    analytics.pseudonymize(a.student_id, 'student')                      AS student_key,
    aa.is_correct,
    aa.points_awarded,
    aa.time_spent_seconds,
    aa.changed_count,
    aa.answered_at
FROM core.attempt_answers aa
JOIN core.questions q ON q.question_id = aa.question_id
JOIN core.attempts a ON a.attempt_id = aa.attempt_id;

COMMENT ON VIEW analytics.fact_attempt_answers IS
'Grain: one row per answer. Outcome and timing only; raw answer text, selected option and answer key are never exposed.';

-- -----------------------------------------------------------------------------
-- fact_proctor_events: one row per proctoring event
-- Excludes the raw metadata payload.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW analytics.fact_proctor_events AS
SELECT
    analytics.pseudonymize(pe.event_id::TEXT, 'proctor_event') AS event_key,
    analytics.pseudonymize(pe.attempt_id::TEXT, 'attempt')     AS attempt_key,
    a.exam_id                                                  AS exam_key,
    analytics.pseudonymize(a.student_id, 'student')            AS student_key,
    pe.event_type,
    pe.occurred_at,
    pe.duration_ms
FROM core.proctor_events pe
JOIN core.attempts a ON a.attempt_id = pe.attempt_id;

COMMENT ON VIEW analytics.fact_proctor_events IS
'Grain: one row per proctor event. Event type and timing only; raw metadata is excluded.';

-- -----------------------------------------------------------------------------
-- vw_exam_item_stats: read-only item (question) statistics per exam
--
-- Grain: one row per (exam_key, question_key).
-- Cohort: answers from completed attempts only (SUBMITTED, AUTO_SUBMITTED).
--
-- Metrics:
--   attempt_count        = number of completed attempts that answered the item
--   difficulty_pct       = p-value in percent = 100 * mean(is_correct)
--   discrimination_index = P(correct | top score quartile)
--                          - P(correct | bottom score quartile)
--                          Quartiles come from NTILE(4) over the attempt's
--                          TOTAL SCORE inside the same exam (order: score ASC,
--                          attempt_id ASC, so quartile 4 = top, 1 = bottom).
--   avg_seconds          = average time_spent_seconds
--   p50_seconds          = median time_spent_seconds (PERCENTILE_CONT 0.5)
--   p90_seconds          = 90th percentile time_spent_seconds (PERCENTILE_CONT 0.9)
--
-- Small-cohort suppression: HAVING COUNT(DISTINCT attempt_id) >= 20.
-- Items with fewer than 20 completed attempts are removed from the view.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW analytics.vw_exam_item_stats AS
WITH completed_attempts AS (
    SELECT
        a.attempt_id,
        a.exam_id,
        COALESCE(a.score, 0) AS score
    FROM core.attempts a
    WHERE a.status IN ('SUBMITTED', 'AUTO_SUBMITTED')
),
quartile_split AS (
    SELECT
        ca.attempt_id,
        ca.exam_id,
        ca.score,
        NTILE(4) OVER (PARTITION BY ca.exam_id ORDER BY ca.score ASC, ca.attempt_id ASC) AS score_quartile
    FROM completed_attempts ca
),
item_responses AS (
    SELECT
        q.exam_id,
        q.question_id,
        aa.attempt_id,
        qs.score_quartile,
        aa.is_correct,
        aa.time_spent_seconds
    FROM core.attempt_answers aa
    JOIN core.questions q ON q.question_id = aa.question_id
    JOIN quartile_split qs ON qs.attempt_id = aa.attempt_id
)
SELECT
    ir.exam_id                                                               AS exam_key,
    ir.question_id                                                           AS question_key,
    COUNT(DISTINCT ir.attempt_id)                                            AS attempt_count,
    ROUND(100.0 * AVG(ir.is_correct::INTEGER), 2)                            AS difficulty_pct,
    ROUND(
        (
            AVG(ir.is_correct::INTEGER) FILTER (WHERE ir.score_quartile = 4)
            - AVG(ir.is_correct::INTEGER) FILTER (WHERE ir.score_quartile = 1)
        ),
        4
    )                                                                        AS discrimination_index,
    ROUND(AVG(ir.time_spent_seconds), 2)                                     AS avg_seconds,
    ROUND(
        (PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY ir.time_spent_seconds))::NUMERIC,
        2
    )                                                                        AS p50_seconds,
    ROUND(
        (PERCENTILE_CONT(0.9) WITHIN GROUP (ORDER BY ir.time_spent_seconds))::NUMERIC,
        2
    )                                                                        AS p90_seconds
FROM item_responses ir
GROUP BY ir.exam_id, ir.question_id
HAVING COUNT(DISTINCT ir.attempt_id) >= 20;

COMMENT ON VIEW analytics.vw_exam_item_stats IS
'Read-only item statistics. Grain: one row per (exam_key, question_key). Suppresses cohorts under 20 attempts. No raw answer columns.';

-- -----------------------------------------------------------------------------
-- RBAC: roles, grants and revokes
-- Roles are cluster-wide and NOLOGIN here; map them to real login users
-- outside this script. CREATE ROLE is skipped when the role already exists.
--   app_ingest        : writes core (exam platform ingestion)
--   bi_reader         : reads the published analytics views only
--   integrity_analyst : reads analytics views plus integrity flags (03)
-- -----------------------------------------------------------------------------
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_ingest') THEN
        CREATE ROLE app_ingest NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'bi_reader') THEN
        CREATE ROLE bi_reader NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'integrity_analyst') THEN
        CREATE ROLE integrity_analyst NOLOGIN;
    END IF;
END
$$;

-- Nothing is open to PUBLIC.
REVOKE ALL ON SCHEMA core FROM PUBLIC;
REVOKE ALL ON SCHEMA analytics FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA core FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA analytics FROM PUBLIC;
REVOKE ALL ON FUNCTION analytics.pseudonymize(TEXT, TEXT) FROM PUBLIC;

-- app_ingest: full DML on the source tables, no analytics access.
REVOKE ALL ON SCHEMA analytics FROM app_ingest;
GRANT USAGE ON SCHEMA core TO app_ingest;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA core TO app_ingest;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA core TO app_ingest;

-- bi_reader: read published views only, no direct core access.
REVOKE ALL ON SCHEMA core FROM bi_reader;
REVOKE ALL ON ALL TABLES IN SCHEMA core FROM bi_reader;
GRANT USAGE ON SCHEMA analytics TO bi_reader;
GRANT SELECT ON
    analytics.dim_exam,
    analytics.dim_question,
    analytics.dim_student,
    analytics.fact_attempts,
    analytics.fact_attempt_answers,
    analytics.fact_proctor_events,
    analytics.vw_exam_item_stats
TO bi_reader;

-- integrity_analyst: same read access as BI plus the integrity view (granted in 03).
REVOKE ALL ON SCHEMA core FROM integrity_analyst;
REVOKE ALL ON ALL TABLES IN SCHEMA core FROM integrity_analyst;
GRANT USAGE ON SCHEMA analytics TO integrity_analyst;
GRANT SELECT ON
    analytics.dim_exam,
    analytics.dim_question,
    analytics.dim_student,
    analytics.fact_attempts,
    analytics.fact_attempt_answers,
    analytics.fact_proctor_events,
    analytics.vw_exam_item_stats
TO integrity_analyst;
