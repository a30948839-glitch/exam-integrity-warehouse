-- =============================================================================
-- Exam Attempt & Integrity Analytics Warehouse
-- 03_integrity_flags.sql -- Explainable integrity risk flags per attempt
-- Target dialect: PostgreSQL 15+
-- Idempotent: safe to run more than once. Needs 01 and 02 first.
--
-- Output: analytics.vw_attempt_integrity_flags
--   Grain: one row per completed attempt (SUBMITTED or AUTO_SUBMITTED).
--   Privacy: only hashed attempt_key / student_key; no raw IDs or answers.
--
-- Signals (each is explainable and can be read on its own):
--   1. fast_answer_flag
--        An answer is "fast" when time_spent_seconds < 50% of the question
--        baseline. The baseline is questions.baseline_seconds, or the peer
--        median time when baseline_seconds is NULL.
--        Flag = at least 3 fast answers AND >= 30% of the timed answers.
--   2. rapid_submission_flag
--        pace_ratio = duration_seconds / (duration_minutes * 60).
--        Flag = pace_ratio < 0.15 (submitted in under 15% of the time limit).
--   3. tab_switch_flag
--        TAB_BLUR event count per attempt, compared with the same exam's
--        completed attempts. Flag = count >= 3 AND (z-score >= 2 OR count > p95).
--        z = (count - exam mean) / exam stddev (STDDEV_SAMP).
--
-- Severity: weighted sum of the flags
--   fast answers 35, tab-switch spike 40, rapid submission 25  => 0..100
-- Bands: NONE (0), LOW (1-39), MEDIUM (40-69), HIGH (70-100).
-- =============================================================================

CREATE OR REPLACE VIEW analytics.vw_attempt_integrity_flags AS
WITH completed_attempts AS (
    SELECT
        a.attempt_id,
        a.exam_id,
        a.student_id,
        a.started_at,
        a.submitted_at,
        a.duration_seconds,
        a.score,
        a.max_score,
        e.exam_code,
        e.duration_minutes
    FROM core.attempts a
    JOIN core.exams e ON e.exam_id = a.exam_id
    WHERE a.status IN ('SUBMITTED', 'AUTO_SUBMITTED')
),

-- CTE 1a: per-question speed baseline (configured value, else peer median)
question_baselines AS (
    SELECT
        q.question_id,
        q.exam_id,
        COALESCE(q.baseline_seconds, peer.peer_median_seconds) AS baseline_seconds
    FROM core.questions q
    LEFT JOIN (
        SELECT
            aa.question_id,
            PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY aa.time_spent_seconds) AS peer_median_seconds
        FROM core.attempt_answers aa
        JOIN core.attempts a ON a.attempt_id = aa.attempt_id
        WHERE aa.time_spent_seconds IS NOT NULL
          AND a.status IN ('SUBMITTED', 'AUTO_SUBMITTED')
        GROUP BY aa.question_id
    ) peer ON peer.question_id = q.question_id
),

-- CTE 1b: per-attempt answer speed
answer_speed AS (
    SELECT
        aa.attempt_id,
        COUNT(*)                                                              AS timed_answer_count,
        COUNT(*) FILTER (WHERE aa.time_spent_seconds < 0.5 * qb.baseline_seconds) AS fast_answer_count,
        AVG(aa.time_spent_seconds)                                            AS avg_answer_seconds,
        MIN(aa.time_spent_seconds)                                            AS min_answer_seconds
    FROM core.attempt_answers aa
    JOIN question_baselines qb ON qb.question_id = aa.question_id
    WHERE aa.time_spent_seconds IS NOT NULL
      AND qb.baseline_seconds IS NOT NULL
    GROUP BY aa.attempt_id
),

-- CTE 1c: fast-answer flag (abnormally fast answers relative to baseline)
answer_signals AS (
    SELECT
        s.attempt_id,
        s.timed_answer_count,
        s.fast_answer_count,
        ROUND(s.avg_answer_seconds::NUMERIC, 2)                              AS avg_answer_seconds,
        s.min_answer_seconds,
        ROUND(s.fast_answer_count::NUMERIC / NULLIF(s.timed_answer_count, 0), 4) AS fast_answer_ratio,
        (
            s.fast_answer_count >= 3
            AND s.fast_answer_count::NUMERIC / NULLIF(s.timed_answer_count, 0) >= 0.30
        )                                                                    AS fast_answer_flag
    FROM answer_speed s
),

-- CTE 2a: TAB_BLUR counts per completed attempt
tab_blur_counts AS (
    SELECT
        a.attempt_id,
        a.exam_id,
        COUNT(pe.event_id) FILTER (WHERE pe.event_type = 'TAB_BLUR') AS tab_blur_count
    FROM core.attempts a
    LEFT JOIN core.proctor_events pe ON pe.attempt_id = a.attempt_id
    WHERE a.status IN ('SUBMITTED', 'AUTO_SUBMITTED')
    GROUP BY a.attempt_id, a.exam_id
),

-- CTE 2b: per-exam distribution of TAB_BLUR counts
tab_blur_exam_stats AS (
    SELECT
        exam_id,
        AVG(tab_blur_count)                                              AS mean_tab_blur,
        STDDEV_SAMP(tab_blur_count)                                      AS sd_tab_blur,
        PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY tab_blur_count)     AS p95_tab_blur
    FROM tab_blur_counts
    GROUP BY exam_id
),

-- CTE 2c: tab-switch spike flag
tab_switch_signals AS (
    SELECT
        tbc.attempt_id,
        tbc.tab_blur_count,
        ROUND(tbs.mean_tab_blur::NUMERIC, 3)                             AS exam_mean_tab_blur,
        ROUND(tbs.sd_tab_blur::NUMERIC, 3)                               AS exam_sd_tab_blur,
        ROUND(tbs.p95_tab_blur::NUMERIC, 2)                              AS exam_p95_tab_blur,
        ROUND(
            ((tbc.tab_blur_count - tbs.mean_tab_blur) / NULLIF(tbs.sd_tab_blur, 0))::NUMERIC,
            2
        )                                                                AS tab_blur_zscore,
        (
            tbc.tab_blur_count >= 3
            AND (
                COALESCE((tbc.tab_blur_count - tbs.mean_tab_blur) / NULLIF(tbs.sd_tab_blur, 0) >= 2, FALSE)
                OR tbc.tab_blur_count > COALESCE(tbs.p95_tab_blur, tbc.tab_blur_count)
            )
        )                                                                AS tab_switch_flag
    FROM tab_blur_counts tbc
    JOIN tab_blur_exam_stats tbs ON tbs.exam_id = tbc.exam_id
),

-- CTE 3a: combine the signals and the pace ratio
combined AS (
    SELECT
        ca.attempt_id,
        ca.exam_id,
        ca.exam_code,
        ca.student_id,
        ca.started_at,
        ca.submitted_at,
        ca.duration_seconds,
        ca.score,
        CASE
            WHEN ca.duration_seconds IS NULL OR ca.duration_minutes IS NULL THEN NULL
            ELSE ROUND(ca.duration_seconds::NUMERIC / (ca.duration_minutes::NUMERIC * 60), 4)
        END                                                    AS pace_ratio,
        COALESCE(ans.timed_answer_count, 0)                    AS timed_answer_count,
        COALESCE(ans.fast_answer_count, 0)                     AS fast_answer_count,
        ans.avg_answer_seconds,
        ans.min_answer_seconds,
        COALESCE(ans.fast_answer_ratio, 0)                     AS fast_answer_ratio,
        COALESCE(ans.fast_answer_flag, FALSE)                  AS fast_answer_flag,
        tss.tab_blur_count,
        tss.exam_mean_tab_blur,
        tss.exam_sd_tab_blur,
        tss.exam_p95_tab_blur,
        tss.tab_blur_zscore,
        COALESCE(tss.tab_switch_flag, FALSE)                   AS tab_switch_flag
    FROM completed_attempts ca
    LEFT JOIN answer_signals ans ON ans.attempt_id = ca.attempt_id
    JOIN tab_switch_signals tss ON tss.attempt_id = ca.attempt_id
),

-- CTE 3b: rapid submission flag
pace_signals AS (
    SELECT
        c.*,
        (
            c.duration_seconds IS NOT NULL
            AND c.pace_ratio IS NOT NULL
            AND c.pace_ratio < 0.15
        ) AS rapid_submission_flag
    FROM combined c
),

-- CTE 3c: explainable count and severity score
risk_scored AS (
    SELECT
        p.*,
        (
            p.rapid_submission_flag::INTEGER
            + p.fast_answer_flag::INTEGER
            + p.tab_switch_flag::INTEGER
        ) AS risk_flag_count,
        (
            CASE WHEN p.rapid_submission_flag THEN 25 ELSE 0 END
            + CASE WHEN p.fast_answer_flag THEN 35 ELSE 0 END
            + CASE WHEN p.tab_switch_flag THEN 40 ELSE 0 END
        ) AS severity_score
    FROM pace_signals p
)
SELECT
    analytics.pseudonymize(r.attempt_id::TEXT, 'attempt') AS attempt_key,
    r.exam_id                                             AS exam_key,
    r.exam_code,
    analytics.pseudonymize(r.student_id, 'student')       AS student_key,
    r.started_at,
    r.submitted_at,
    r.duration_seconds,
    r.pace_ratio,
    r.timed_answer_count,
    r.fast_answer_count,
    r.fast_answer_ratio,
    r.avg_answer_seconds,
    r.min_answer_seconds,
    r.tab_blur_count,
    r.exam_mean_tab_blur,
    r.exam_sd_tab_blur,
    r.exam_p95_tab_blur,
    r.tab_blur_zscore,
    r.rapid_submission_flag,
    r.fast_answer_flag,
    r.tab_switch_flag,
    r.risk_flag_count,
    r.severity_score,
    CASE
        WHEN r.severity_score = 0  THEN 'NONE'
        WHEN r.severity_score < 40 THEN 'LOW'
        WHEN r.severity_score < 70 THEN 'MEDIUM'
        ELSE 'HIGH'
    END                                                   AS severity_band,
    -- Plain-language reason list for reviewers; empty when no flag fired.
    NULLIF(
        concat_ws('; ',
            CASE WHEN r.rapid_submission_flag THEN
                format('rapid submission: %s%% of the exam time limit used', ROUND(r.pace_ratio * 100, 1))
            END,
            CASE WHEN r.fast_answer_flag THEN
                format('fast answers: %s of %s timed answers under 50%% of the question baseline',
                       r.fast_answer_count, r.timed_answer_count)
            END,
            CASE WHEN r.tab_switch_flag THEN
                format('tab-blur spike: %s events (exam mean %s, z %s, p95 %s)',
                       r.tab_blur_count, r.exam_mean_tab_blur,
                       COALESCE(r.tab_blur_zscore::TEXT, 'n/a'), r.exam_p95_tab_blur)
            END
        ),
        ''
    )                                                     AS explanation
FROM risk_scored r;

COMMENT ON VIEW analytics.vw_attempt_integrity_flags IS
'Grain: one row per completed attempt. Explainable integrity flags (fast answers, tab-blur spike, rapid submission), severity score (0-100) and reason text. Hashed keys only.';

-- -----------------------------------------------------------------------------
-- RBAC: the integrity view is for integrity_analyst only, not for bi_reader.
-- -----------------------------------------------------------------------------
REVOKE ALL ON analytics.vw_attempt_integrity_flags FROM PUBLIC;
REVOKE ALL ON analytics.vw_attempt_integrity_flags FROM bi_reader;
GRANT SELECT ON analytics.vw_attempt_integrity_flags TO integrity_analyst;
