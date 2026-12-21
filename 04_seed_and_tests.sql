-- =============================================================================
-- Exam Attempt & Integrity Analytics Warehouse
-- 04_seed_and_tests.sql -- Synthetic seed data + verification assertions
-- Target dialect: PostgreSQL 15+
-- Idempotent: removes and re-creates only rows of exams coded SEED-*.
-- Needs 01, 02 and 03 first.
--
-- Seed scenarios:
--   SEED-BIO101 (exam 9001, 45 min, 8 questions, 30 completed + 1 VOIDED attempt)
--     * 22 normal students (s = 0..21), ability = s % 11
--         Q01..Q06 fair items, Q07 negative-discrimination item, Q08 easy anchor
--         realistic answer times (baseline + 0..39 s), 0-1 TAB_BLUR events
--     * 8 fast guessers (s = 22..29)
--         4-8 s per answer (< 50% of baseline), 20% accuracy, no TAB_BLUR
--     * 3 tab-blur outliers (s = 3, 7, 15) with 16, 20 and 24 TAB_BLUR events
--     * 1 VOIDED attempt with no answers (excluded from completed cohorts)
--   SEED-MATH204 (exam 9002, 20 min, 4 questions, 5 attempts)
--     * small cohort: fewer than 20 attempts, suppressed by vw_exam_item_stats
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 0. Remove previous seed rows (attempts cascade to answers and proctor events)
-- -----------------------------------------------------------------------------
DELETE FROM core.attempts
WHERE exam_id IN (SELECT exam_id FROM core.exams WHERE exam_code LIKE 'SEED-%');

DELETE FROM core.questions
WHERE exam_id IN (SELECT exam_id FROM core.exams WHERE exam_code LIKE 'SEED-%');

DELETE FROM core.exams
WHERE exam_code LIKE 'SEED-%';

-- -----------------------------------------------------------------------------
-- 1. Exams
-- -----------------------------------------------------------------------------
INSERT INTO core.exams
    (exam_id, exam_code, exam_title, subject, exam_version, duration_minutes,
     max_score, pass_score, status, started_at, closed_at)
VALUES
    (9001, 'SEED-BIO101', 'Biology 101 Midterm (synthetic)', 'Biology', 2, 45,
     8.00, 5.00, 'CLOSED', '2026-03-10 09:00:00+00', '2026-03-12 09:00:00+00'),
    (9002, 'SEED-MATH204', 'Mathematics 204 Quiz (synthetic, small cohort)', 'Mathematics', 1, 20,
     4.00, 2.50, 'CLOSED', '2026-03-11 09:00:00+00', '2026-03-11 12:00:00+00');

-- -----------------------------------------------------------------------------
-- 2. Questions
--    Q07 of SEED-BIO101 is designed as a negative-discrimination item:
--    low scorers answer it correctly, high scorers answer it incorrectly.
-- -----------------------------------------------------------------------------
INSERT INTO core.questions
    (question_id, exam_id, question_code, question_order, question_type, topic,
     max_points, correct_option, expected_correct_pct, baseline_seconds)
VALUES
    (9101, 9001, 'Q01', 1, 'SINGLE_CHOICE', 'Cell structure',           1.00, 'B', 70.00, 50.00),
    (9102, 9001, 'Q02', 2, 'SINGLE_CHOICE', 'Enzymes',                  1.00, 'C', 65.00, 65.00),
    (9103, 9001, 'Q03', 3, 'SINGLE_CHOICE', 'Photosynthesis',           1.00, 'A', 60.00, 40.00),
    (9104, 9001, 'Q04', 4, 'SINGLE_CHOICE', 'Genetics',                 1.00, 'D', 55.00, 80.00),
    (9105, 9001, 'Q05', 5, 'SINGLE_CHOICE', 'Evolution',                1.00, 'B', 50.00, 55.00),
    (9106, 9001, 'Q06', 6, 'SINGLE_CHOICE', 'Homeostasis',              1.00, 'C', 45.00, 95.00),
    (9107, 9001, 'Q07', 7, 'SINGLE_CHOICE', 'Experimental design (flawed item)', 1.00, 'A', 90.00, 60.00),
    (9108, 9001, 'Q08', 8, 'SINGLE_CHOICE', 'Ecology (easy anchor)',    1.00, 'D', 80.00, 35.00),
    (9111, 9002, 'Q01', 1, 'SINGLE_CHOICE', 'Limits',                   1.00, 'B', 60.00, 30.00),
    (9112, 9002, 'Q02', 2, 'SINGLE_CHOICE', 'Derivatives',              1.00, 'C', 55.00, 40.00),
    (9113, 9002, 'Q03', 3, 'SINGLE_CHOICE', 'Integrals',                1.00, 'A', 50.00, 50.00),
    (9114, 9002, 'Q04', 4, 'SINGLE_CHOICE', 'Series',                   1.00, 'D', 45.00, 60.00);

-- -----------------------------------------------------------------------------
-- 3. Attempts
--    SEED-BIO101: attempt_id 9201 + s, s = 0..29 (submitted), 9231 = VOIDED.
--    SEED-MATH204: attempt_id 9241 + s, s = 0..4 (submitted).
--    submitted_at, duration_seconds and score are filled after the answers.
-- -----------------------------------------------------------------------------
INSERT INTO core.attempts
    (attempt_id, exam_id, student_id, status, started_at, max_score)
SELECT
    9201 + g.i,
    9001,
    format('SEED-STU-%03s', g.i + 1),
    'SUBMITTED',
    TIMESTAMPTZ '2026-03-10 09:00:00+00' + make_interval(mins => 10 + g.i * 45),
    8.00
FROM generate_series(0, 29) AS g(i);

INSERT INTO core.attempts
    (attempt_id, exam_id, student_id, status, started_at, max_score)
VALUES
    (9231, 9001, 'SEED-STU-031', 'VOIDED',
     TIMESTAMPTZ '2026-03-11 08:00:00+00', 8.00);

INSERT INTO core.attempts
    (attempt_id, exam_id, student_id, status, started_at, max_score)
SELECT
    9241 + g.i,
    9002,
    format('SEED-STU-M%02s', g.i + 1),
    'SUBMITTED',
    TIMESTAMPTZ '2026-03-11 09:00:00+00' + make_interval(mins => 5 + g.i * 30),
    4.00
FROM generate_series(0, 4) AS g(i);

-- -----------------------------------------------------------------------------
-- 4. Answers for SEED-BIO101 (s = attempt_id - 9201, k = question_order)
--    Normal students (s <= 21):
--      Q01..Q06: correct chance grows with ability (s % 11) -> positive D
--      Q07     : correct when ability <= 3                -> negative D
--      Q08     : correct when ability >= 2                -> easy anchor
--      time    : baseline + (0..39) seconds
--    Fast guessers (s >= 22):
--      Q01..Q06: about 20% correct, Q07 and Q08 correct (lucky guesses)
--      time    : 4..8 seconds (far below baseline)
-- -----------------------------------------------------------------------------
WITH base AS (
    SELECT
        a.attempt_id,
        a.started_at,
        (a.attempt_id - 9201)::INTEGER AS s,
        q.question_id,
        q.question_order               AS k,
        q.correct_option,
        q.max_points,
        q.baseline_seconds
    FROM core.attempts a
    JOIN core.questions q ON q.exam_id = a.exam_id
    WHERE a.exam_id = 9001
      AND a.status = 'SUBMITTED'
),
calc AS (
    SELECT
        b.*,
        CASE
            WHEN b.s <= 21 AND b.k BETWEEN 1 AND 6 THEN ((b.s * 13 + b.k * 29) % 10) < (b.s % 11)
            WHEN b.s <= 21 AND b.k = 7             THEN (b.s % 11) <= 3
            WHEN b.s <= 21 AND b.k = 8             THEN (b.s % 11) >= 2
            WHEN b.s >= 22 AND b.k BETWEEN 1 AND 6 THEN ((b.s * 13 + b.k * 29) % 10) < 2
            WHEN b.s >= 22 AND b.k = 7             THEN TRUE
            WHEN b.s >= 22 AND b.k = 8             THEN TRUE
            ELSE FALSE
        END AS is_correct,
        CASE
            WHEN b.s <= 21 THEN b.baseline_seconds + ((b.s * 7 + b.k * 11) % 40)
            ELSE 4 + ((b.s + b.k) % 5)
        END::INTEGER AS seconds
    FROM base b
),
timed AS (
    SELECT
        c.*,
        (SUM(c.seconds) OVER (PARTITION BY c.attempt_id ORDER BY c.k
             ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW))::INTEGER AS cumulative_seconds
    FROM calc c
)
INSERT INTO core.attempt_answers
    (attempt_id, question_id, selected_option, response_text, is_correct,
     points_awarded, time_spent_seconds, answered_at, changed_count)
SELECT
    t.attempt_id,
    t.question_id,
    CASE WHEN t.is_correct THEN t.correct_option
         ELSE CASE t.correct_option WHEN 'A' THEN 'C' WHEN 'B' THEN 'D' ELSE 'A' END
    END,
    CASE WHEN t.is_correct
         THEN 'Synthetic raw answer text (never exposed in analytics)'
         ELSE 'Synthetic raw distractor text (never exposed in analytics)'
    END,
    t.is_correct,
    CASE WHEN t.is_correct THEN t.max_points ELSE 0.00 END,
    t.seconds,
    t.started_at + make_interval(secs => t.cumulative_seconds),
    0
FROM timed t;

-- -----------------------------------------------------------------------------
-- 5. Answers for SEED-MATH204 (small cohort)
-- -----------------------------------------------------------------------------
WITH base AS (
    SELECT
        a.attempt_id,
        a.started_at,
        (a.attempt_id - 9241)::INTEGER AS s,
        q.question_id,
        q.question_order               AS k,
        q.correct_option,
        q.max_points,
        q.baseline_seconds
    FROM core.attempts a
    JOIN core.questions q ON q.exam_id = a.exam_id
    WHERE a.exam_id = 9002
      AND a.status = 'SUBMITTED'
),
calc AS (
    SELECT
        b.*,
        (((b.s * 3 + b.k * 5) % 4) < 2) AS is_correct,
        (b.baseline_seconds + ((b.s * 7 + b.k * 11) % 20))::INTEGER AS seconds
    FROM base b
),
timed AS (
    SELECT
        c.*,
        (SUM(c.seconds) OVER (PARTITION BY c.attempt_id ORDER BY c.k
             ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW))::INTEGER AS cumulative_seconds
    FROM calc c
)
INSERT INTO core.attempt_answers
    (attempt_id, question_id, selected_option, response_text, is_correct,
     points_awarded, time_spent_seconds, answered_at, changed_count)
SELECT
    t.attempt_id,
    t.question_id,
    CASE WHEN t.is_correct THEN t.correct_option
         ELSE CASE t.correct_option WHEN 'A' THEN 'C' WHEN 'B' THEN 'D' ELSE 'A' END
    END,
    CASE WHEN t.is_correct
         THEN 'Synthetic raw answer text (never exposed in analytics)'
         ELSE 'Synthetic raw distractor text (never exposed in analytics)'
    END,
    t.is_correct,
    CASE WHEN t.is_correct THEN t.max_points ELSE 0.00 END,
    t.seconds,
    t.started_at + make_interval(secs => t.cumulative_seconds),
    0
FROM timed t;

-- -----------------------------------------------------------------------------
-- 6. Close out submitted attempts: duration, submission time and score
-- -----------------------------------------------------------------------------
UPDATE core.attempts a
SET duration_seconds = agg.total_seconds,
    submitted_at     = a.started_at + make_interval(secs => agg.total_seconds),
    score            = agg.total_points
FROM (
    SELECT
        aa.attempt_id,
        SUM(aa.time_spent_seconds)::INTEGER AS total_seconds,
        SUM(aa.points_awarded)              AS total_points
    FROM core.attempt_answers aa
    GROUP BY aa.attempt_id
) agg
WHERE agg.attempt_id = a.attempt_id
  AND a.exam_id IN (9001, 9002);

-- -----------------------------------------------------------------------------
-- 7. Proctor events
--    TAB_BLUR per attempt:
--      SEED-BIO101 submitted: s % 2, except s = 3 -> 16, s = 7 -> 20, s = 15 -> 24
--      SEED-MATH204 submitted: (s % 2) + 1 when s = 3 (max 2, no spike)
--    Plus one SESSION_START per attempt.
-- -----------------------------------------------------------------------------
INSERT INTO core.proctor_events (attempt_id, event_type, occurred_at, duration_ms)
SELECT
    a.attempt_id,
    'TAB_BLUR',
    a.started_at + make_interval(
        secs => ((a.duration_seconds::NUMERIC * g.n) / (blur.blur_count + 1))::INTEGER
    ),
    800 + ((a.attempt_id + g.n) % 5) * 100
FROM core.attempts a
JOIN LATERAL (
    SELECT CASE
        WHEN a.exam_id = 9001 AND a.status = 'SUBMITTED' THEN
            CASE (a.attempt_id - 9201)
                WHEN 3  THEN 16
                WHEN 7  THEN 20
                WHEN 15 THEN 24
                ELSE ((a.attempt_id - 9201) % 2)::INTEGER
            END
        WHEN a.exam_id = 9002 AND a.status = 'SUBMITTED' THEN
            ((a.attempt_id - 9241) % 2)::INTEGER
            + CASE WHEN (a.attempt_id - 9241) = 3 THEN 1 ELSE 0 END
        ELSE 0
    END AS blur_count
) blur ON TRUE
CROSS JOIN LATERAL generate_series(1, blur.blur_count) AS g(n)
WHERE a.exam_id IN (9001, 9002)
  AND a.status = 'SUBMITTED';

INSERT INTO core.proctor_events (attempt_id, event_type, occurred_at, duration_ms)
SELECT a.attempt_id, 'SESSION_START', a.started_at, 0
FROM core.attempts a
WHERE a.exam_id IN (9001, 9002);

-- Keep identity sequences ahead of the explicit seed IDs.
SELECT setval(pg_get_serial_sequence('core.exams', 'exam_id')::REGCLASS,
              GREATEST((SELECT MAX(exam_id) FROM core.exams), 1));
SELECT setval(pg_get_serial_sequence('core.questions', 'question_id')::REGCLASS,
              GREATEST((SELECT MAX(question_id) FROM core.questions), 1));
SELECT setval(pg_get_serial_sequence('core.attempts', 'attempt_id')::REGCLASS,
              GREATEST((SELECT MAX(attempt_id) FROM core.attempts), 1));

-- =============================================================================
-- VERIFICATION / ASSERTIONS
-- Each block raises an exception on failure, so a failed run stops loudly.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- V1. Row counts
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    v_count BIGINT;
BEGIN
    SELECT COUNT(*) INTO v_count FROM core.exams WHERE exam_code LIKE 'SEED-%';
    IF v_count <> 2 THEN RAISE EXCEPTION 'V1: expected 2 seed exams, got %', v_count; END IF;

    SELECT COUNT(*) INTO v_count
    FROM core.questions q JOIN core.exams e ON e.exam_id = q.exam_id
    WHERE e.exam_code LIKE 'SEED-%';
    IF v_count <> 12 THEN RAISE EXCEPTION 'V1: expected 12 seed questions, got %', v_count; END IF;

    SELECT COUNT(*) INTO v_count FROM core.attempts WHERE exam_id = 9001;
    IF v_count <> 31 THEN RAISE EXCEPTION 'V1: expected 31 attempts in exam 9001, got %', v_count; END IF;

    SELECT COUNT(*) INTO v_count FROM core.attempts WHERE exam_id = 9002;
    IF v_count <> 5 THEN RAISE EXCEPTION 'V1: expected 5 attempts in exam 9002, got %', v_count; END IF;

    SELECT COUNT(*) INTO v_count FROM core.attempts WHERE exam_id = 9001 AND status = 'VOIDED';
    IF v_count <> 1 THEN RAISE EXCEPTION 'V1: expected 1 voided attempt, got %', v_count; END IF;

    -- 30 completed attempts x 8 questions + 5 x 4 questions
    SELECT COUNT(*) INTO v_count
    FROM core.attempt_answers aa JOIN core.attempts a ON a.attempt_id = aa.attempt_id
    WHERE a.exam_id IN (9001, 9002);
    IF v_count <> 260 THEN RAISE EXCEPTION 'V1: expected 260 seed answers, got %', v_count; END IF;

    -- 36 SESSION_START + 72 TAB_BLUR (exam 9001) + 3 TAB_BLUR (exam 9002)
    SELECT COUNT(*) INTO v_count
    FROM core.proctor_events pe JOIN core.attempts a ON a.attempt_id = pe.attempt_id
    WHERE a.exam_id IN (9001, 9002);
    IF v_count <> 111 THEN RAISE EXCEPTION 'V1: expected 111 seed proctor events, got %', v_count; END IF;

    RAISE NOTICE 'V1 PASS: seed row counts are as expected';
END
$$;

-- -----------------------------------------------------------------------------
-- V2. NULL and range checks on the core tables
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    v_bad BIGINT;
BEGIN
    SELECT COUNT(*) INTO v_bad FROM core.attempts
    WHERE duration_seconds < 0
       OR (score IS NOT NULL AND score < 0)
       OR score > max_score
       OR (submitted_at IS NOT NULL AND submitted_at < started_at)
       OR status NOT IN ('IN_PROGRESS', 'SUBMITTED', 'AUTO_SUBMITTED', 'VOIDED', 'EXPIRED');
    IF v_bad > 0 THEN RAISE EXCEPTION 'V2: % attempts violate range/status rules', v_bad; END IF;

    -- every submitted seed attempt must have a duration, a score and a valid window
    SELECT COUNT(*) INTO v_bad FROM core.attempts
    WHERE exam_id IN (9001, 9002)
      AND status = 'SUBMITTED'
      AND (duration_seconds IS NULL OR score IS NULL OR submitted_at IS NULL
           OR duration_seconds = 0 OR score > max_score);
    IF v_bad > 0 THEN RAISE EXCEPTION 'V2: % submitted attempts have NULL or out-of-range measures', v_bad; END IF;

    SELECT COUNT(*) INTO v_bad FROM core.attempt_answers
    WHERE time_spent_seconds < 0
       OR points_awarded < 0
       OR is_correct IS NULL
       OR (is_correct AND selected_option IS NULL);
    IF v_bad > 0 THEN RAISE EXCEPTION 'V2: % answers violate range/NULL rules', v_bad; END IF;

    SELECT COUNT(*) INTO v_bad FROM core.questions
    WHERE baseline_seconds <= 0 OR question_order <= 0 OR max_points <= 0;
    IF v_bad > 0 THEN RAISE EXCEPTION 'V2: % questions violate range rules', v_bad; END IF;

    SELECT COUNT(*) INTO v_bad FROM core.proctor_events
    WHERE occurred_at IS NULL OR (duration_ms IS NOT NULL AND duration_ms < 0);
    IF v_bad > 0 THEN RAISE EXCEPTION 'V2: % proctor events violate range/NULL rules', v_bad; END IF;

    -- score must equal the sum of awarded points per attempt
    SELECT COUNT(*) INTO v_bad
    FROM core.attempts a
    JOIN (
        SELECT attempt_id, SUM(points_awarded) AS pts
        FROM core.attempt_answers
        GROUP BY attempt_id
    ) s ON s.attempt_id = a.attempt_id
    WHERE a.exam_id IN (9001, 9002) AND a.status = 'SUBMITTED'
      AND a.score IS DISTINCT FROM s.pts;
    IF v_bad > 0 THEN RAISE EXCEPTION 'V2: % attempts have a score that differs from the answer sum', v_bad; END IF;

    -- pseudonymized keys must be present in the published views
    SELECT COUNT(*) INTO v_bad FROM analytics.fact_attempts
    WHERE attempt_key IS NULL OR student_key IS NULL OR length(student_key) <> 64;
    IF v_bad > 0 THEN RAISE EXCEPTION 'V2: % fact_attempts rows have an invalid pseudo key', v_bad; END IF;

    SELECT COUNT(*) INTO v_bad FROM analytics.dim_student
    WHERE student_key IS NULL OR length(student_key) <> 64;
    IF v_bad > 0 THEN RAISE EXCEPTION 'V2: % dim_student rows have an invalid pseudo key', v_bad; END IF;

    RAISE NOTICE 'V2 PASS: core range, NULL and hash checks';
END
$$;

-- -----------------------------------------------------------------------------
-- V3. vw_exam_item_stats checks (ranges, suppression, negative discrimination)
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    v_count BIGINT;
    v_bad   BIGINT;
    v_d     NUMERIC;
BEGIN
    -- only the 8 items of the large exam (9001) pass HAVING COUNT(*) >= 20
    SELECT COUNT(*) INTO v_count FROM analytics.vw_exam_item_stats;
    IF v_count <> 8 THEN RAISE EXCEPTION 'V3: expected 8 rows in vw_exam_item_stats, got %', v_count; END IF;

    -- small cohort exam 9002 must be suppressed
    SELECT COUNT(*) INTO v_count FROM analytics.vw_exam_item_stats WHERE exam_key = 9002;
    IF v_count <> 0 THEN RAISE EXCEPTION 'V3: small-cohort exam 9002 leaked % rows', v_count; END IF;

    -- every visible cohort must meet the threshold
    SELECT COUNT(*) INTO v_bad FROM analytics.vw_exam_item_stats WHERE attempt_count < 20;
    IF v_bad > 0 THEN RAISE EXCEPTION 'V3: % rows below the cohort threshold of 20', v_bad; END IF;

    SELECT COUNT(*) INTO v_bad FROM analytics.vw_exam_item_stats
    WHERE attempt_count IS NULL
       OR difficulty_pct IS NULL OR difficulty_pct NOT BETWEEN 0 AND 100
       OR discrimination_index IS NULL OR discrimination_index NOT BETWEEN -1 AND 1
       OR avg_seconds IS NULL OR avg_seconds < 0
       OR p50_seconds IS NULL OR p50_seconds < 0
       OR p90_seconds IS NULL OR p90_seconds < 0
       OR p50_seconds > p90_seconds;
    IF v_bad > 0 THEN RAISE EXCEPTION 'V3: % item stat rows violate NULL/range rules', v_bad; END IF;

    -- expected attempt_count for the large exam is 30 completed attempts
    SELECT COUNT(*) INTO v_bad FROM analytics.vw_exam_item_stats WHERE attempt_count <> 30;
    IF v_bad > 0 THEN RAISE EXCEPTION 'V3: % item stat rows have an unexpected attempt_count', v_bad; END IF;

    -- Q07 must show negative discrimination
    SELECT discrimination_index INTO v_d
    FROM analytics.vw_exam_item_stats
    WHERE exam_key = 9001 AND question_key = 9107;
    IF v_d IS NULL OR v_d >= 0 THEN
        RAISE EXCEPTION 'V3: Q07 must have negative discrimination, got %', v_d;
    END IF;

    -- at least one item must show negative discrimination
    SELECT COUNT(*) INTO v_count
    FROM analytics.vw_exam_item_stats WHERE discrimination_index < 0;
    IF v_count < 1 THEN RAISE EXCEPTION 'V3: no negative-discrimination item found'; END IF;

    RAISE NOTICE 'V3 PASS: item stats ranges, suppression and negative discrimination (Q07 D = %)', v_d;
END
$$;

-- -----------------------------------------------------------------------------
-- V4. Integrity flag checks
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    v_count BIGINT;
    v_bad   BIGINT;
BEGIN
    -- 30 completed attempts in exam 9001 + 5 in exam 9002
    SELECT COUNT(*) INTO v_count FROM analytics.vw_attempt_integrity_flags;
    IF v_count <> 35 THEN RAISE EXCEPTION 'V4: expected 35 integrity rows, got %', v_count; END IF;

    -- fast guessers: 8 attempts with fast answers and rapid submission
    SELECT COUNT(*) INTO v_count FROM analytics.vw_attempt_integrity_flags
    WHERE exam_key = 9001 AND fast_answer_flag;
    IF v_count <> 8 THEN RAISE EXCEPTION 'V4: expected 8 fast-answer attempts, got %', v_count; END IF;

    SELECT COUNT(*) INTO v_count FROM analytics.vw_attempt_integrity_flags
    WHERE exam_key = 9001 AND rapid_submission_flag;
    IF v_count <> 8 THEN RAISE EXCEPTION 'V4: expected 8 rapid-submission attempts, got %', v_count; END IF;

    SELECT COUNT(*) INTO v_count FROM analytics.vw_attempt_integrity_flags
    WHERE exam_key = 9001 AND fast_answer_flag AND rapid_submission_flag
      AND NOT tab_switch_flag AND severity_score = 60 AND severity_band = 'MEDIUM';
    IF v_count <> 8 THEN RAISE EXCEPTION 'V4: fast guessers must score 60/MEDIUM, got % rows', v_count; END IF;

    -- tab-blur outliers: 3 attempts, 16/20/24 events
    SELECT COUNT(*) INTO v_count FROM analytics.vw_attempt_integrity_flags
    WHERE exam_key = 9001 AND tab_switch_flag;
    IF v_count <> 3 THEN RAISE EXCEPTION 'V4: expected 3 tab-switch attempts, got %', v_count; END IF;

    SELECT COUNT(*) INTO v_count FROM analytics.vw_attempt_integrity_flags
    WHERE exam_key = 9001 AND tab_switch_flag
      AND tab_blur_count IN (16, 20, 24)
      AND NOT fast_answer_flag AND NOT rapid_submission_flag
      AND severity_score = 40 AND severity_band = 'MEDIUM';
    IF v_count <> 3 THEN RAISE EXCEPTION 'V4: tab-blur outliers must score 40/MEDIUM, got % rows', v_count; END IF;

    -- remaining attempts are clean: 19 normal (22 minus 3 tab-blur outliers)
    -- plus 5 small-cohort students
    SELECT COUNT(*) INTO v_count FROM analytics.vw_attempt_integrity_flags
    WHERE risk_flag_count = 0 AND severity_score = 0 AND severity_band = 'NONE'
      AND explanation IS NULL;
    IF v_count <> 24 THEN RAISE EXCEPTION 'V4: expected 24 clean attempts, got %', v_count; END IF;

    -- every flagged attempt must carry an explanation
    SELECT COUNT(*) INTO v_bad FROM analytics.vw_attempt_integrity_flags
    WHERE risk_flag_count > 0 AND (explanation IS NULL OR length(explanation) = 0);
    IF v_bad > 0 THEN RAISE EXCEPTION 'V4: % flagged attempts lack an explanation', v_bad; END IF;

    -- severity and flag count must stay consistent
    SELECT COUNT(*) INTO v_bad FROM analytics.vw_attempt_integrity_flags
    WHERE severity_score NOT BETWEEN 0 AND 100
       OR risk_flag_count NOT BETWEEN 0 AND 3;
    IF v_bad > 0 THEN RAISE EXCEPTION 'V4: % rows have an invalid severity or flag count', v_bad; END IF;

    RAISE NOTICE 'V4 PASS: integrity flags are as expected';
END
$$;

-- -----------------------------------------------------------------------------
-- V5. INFORMATION_SCHEMA privacy check on vw_exam_item_stats
--     Confirms the view exists and exposes no raw answer / identity columns.
-- -----------------------------------------------------------------------------
DO $$
DECLARE
    v_bad     TEXT;
    v_missing TEXT;
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.views
        WHERE table_schema = 'analytics' AND table_name = 'vw_exam_item_stats'
    ) THEN
        RAISE EXCEPTION 'V5: analytics.vw_exam_item_stats does not exist';
    END IF;

    SELECT string_agg(column_name, ', ' ORDER BY column_name)
    INTO v_bad
    FROM information_schema.columns
    WHERE table_schema = 'analytics'
      AND table_name = 'vw_exam_item_stats'
      AND lower(column_name) IN (
          'selected_option', 'response_text', 'student_id', 'attempt_id',
          'answer_text', 'raw_answer', 'correct_option', 'ip_hash',
          'device_fingerprint', 'metadata'
      );
    IF v_bad IS NOT NULL THEN
        RAISE EXCEPTION 'V5: vw_exam_item_stats exposes forbidden column(s): %', v_bad;
    END IF;

    SELECT string_agg(required_col, ', ' ORDER BY required_col)
    INTO v_missing
    FROM (
        SELECT expected AS required_col
        FROM unnest(ARRAY[
            'exam_key', 'question_key', 'attempt_count', 'difficulty_pct',
            'discrimination_index', 'avg_seconds', 'p50_seconds', 'p90_seconds'
        ]) AS expected
    ) req
    WHERE NOT EXISTS (
        SELECT 1 FROM information_schema.columns c
        WHERE c.table_schema = 'analytics'
          AND c.table_name = 'vw_exam_item_stats'
          AND c.column_name = req.required_col
    );
    IF v_missing IS NOT NULL THEN
        RAISE EXCEPTION 'V5: vw_exam_item_stats is missing column(s): %', v_missing;
    END IF;

    -- no published analytics view may expose raw answer or identity columns
    SELECT string_agg(table_name || '.' || column_name, ', ' ORDER BY table_name, column_name)
    INTO v_bad
    FROM information_schema.columns
    WHERE table_schema = 'analytics'
      AND lower(column_name) IN (
          'selected_option', 'response_text', 'student_id', 'attempt_id',
          'answer_text', 'raw_answer', 'correct_option', 'ip_hash',
          'device_fingerprint', 'metadata'
      );
    IF v_bad IS NOT NULL THEN
        RAISE EXCEPTION 'V5: analytics view(s) expose forbidden column(s): %', v_bad;
    END IF;

    RAISE NOTICE 'V5 PASS: INFORMATION_SCHEMA privacy check on vw_exam_item_stats and all analytics views';
END
$$;

-- =============================================================================
-- REPORTING OUTPUT (read-only SELECTs for a human reviewer)
-- =============================================================================

-- R1. Item statistics (large exam only; small cohort is suppressed)
SELECT exam_key, question_key, attempt_count, difficulty_pct,
       discrimination_index, avg_seconds, p50_seconds, p90_seconds
FROM analytics.vw_exam_item_stats
ORDER BY exam_key, question_key;

-- R2. Integrity flags summary per exam and severity band
SELECT exam_key, exam_code, severity_band, COUNT(*) AS attempts,
       ROUND(AVG(severity_score), 1) AS avg_severity
FROM analytics.vw_attempt_integrity_flags
GROUP BY exam_key, exam_code, severity_band
ORDER BY exam_key, severity_band;

-- R3. Flagged attempts with their explanation
SELECT exam_code, attempt_key, tab_blur_count, fast_answer_count, fast_answer_ratio,
       pace_ratio, risk_flag_count, severity_score, severity_band, explanation
FROM analytics.vw_attempt_integrity_flags
WHERE risk_flag_count > 0
ORDER BY severity_score DESC, exam_code, attempt_key;

-- R4. Privacy audit from INFORMATION_SCHEMA (must return 0)
SELECT COUNT(*) AS forbidden_columns_in_analytics
FROM information_schema.columns
WHERE table_schema = 'analytics'
  AND lower(column_name) IN (
      'selected_option', 'response_text', 'student_id', 'attempt_id',
      'answer_text', 'raw_answer', 'correct_option', 'ip_hash',
      'device_fingerprint', 'metadata'
  );

-- R5. Seed row counts
SELECT 'exams' AS object, COUNT(*) AS rows FROM core.exams
UNION ALL SELECT 'questions', COUNT(*) FROM core.questions
UNION ALL SELECT 'attempts', COUNT(*) FROM core.attempts
UNION ALL SELECT 'attempt_answers', COUNT(*) FROM core.attempt_answers
UNION ALL SELECT 'proctor_events', COUNT(*) FROM core.proctor_events;
