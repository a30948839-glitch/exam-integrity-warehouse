# Exam Attempt & Integrity Analytics Warehouse

SQL analytics warehouse for exam attempts, item statistics and integrity signals. Target dialect: PostgreSQL 15+ (ANSI-compatible where practical).

## Files and run order

| File | Purpose |
| --- | --- |
| `sql/01_schema.sql` | Schemas `core` and `analytics`, five normalized tables, constraints, indexes |
| `sql/02_warehouse_views.sql` | Pseudonymization function, star-schema views, `vw_exam_item_stats`, RBAC |
| `sql/03_integrity_flags.sql` | CTE-based integrity flags and severity score per attempt, RBAC |
| `sql/04_seed_and_tests.sql` | Synthetic seed data and assertion blocks (V1-V5) |

Run as the schema owner (a role that can create schemas, views and roles):

```bash
psql -v ON_ERROR_STOP=1 -f sql/01_schema.sql
psql -v ON_ERROR_STOP=1 -f sql/02_warehouse_views.sql
psql -v ON_ERROR_STOP=1 -f sql/03_integrity_flags.sql
psql -v ON_ERROR_STOP=1 -f sql/04_seed_and_tests.sql
```

Every file is idempotent. The seed file deletes and re-creates only rows of exams coded `SEED-*`. Assertions raise an exception on failure, so use `ON_ERROR_STOP=1`.

Set the hash salt on the server before production use:

```sql
ALTER DATABASE <db> SET warehouse.pseudonym_salt = '<secret>';
```

Then reload the views (or restart sessions). Changing the salt changes every key.

## Source tables (`core`)

Raw, restricted layer. Contains answer content, source student keys and answer keys.

| Table | Grain | Notes |
| --- | --- | --- |
| `core.exams` | one row per exam version | duration, max score, pass score, status, window |
| `core.questions` | one row per question | order, type, topic, baseline solve time, answer key |
| `core.attempts` | one row per student attempt | raw `student_id`, status, timing, score |
| `core.attempt_answers` | one row per (attempt, question) answer | raw `selected_option`, `response_text`, `is_correct`, time |
| `core.proctor_events` | one row per proctor event | `TAB_BLUR`, `TAB_FOCUS`, and others; raw `metadata` |

Main constraints: non-negative durations and points, `score <= max_score`, `submitted_at >= started_at`, valid status and event type values, one answer per attempt and question, one question code/order per exam.

## Published views (`analytics`)

| View | Grain | Measures / notes |
| --- | --- | --- |
| `dim_exam` | one row per exam version (`exam_key`) | descriptive attributes, `pass_pct` |
| `dim_question` | one row per question (`question_key`) | snowflaked to `dim_exam`; answer key excluded |
| `dim_student` | one row per distinct pseudo student (`student_key`) | SHA-256 hash only; no `student_id` |
| `fact_attempts` | one row per attempt (`attempt_key`) | all statuses; duration, score, `score_pct`, `is_passed` |
| `fact_attempt_answers` | one row per answer (`answer_key`) | `is_correct`, points, time, `changed_count`; no raw answer content |
| `fact_proctor_events` | one row per proctor event (`event_key`) | event type, time, duration; no raw metadata |
| `vw_exam_item_stats` | one row per (`exam_key`, `question_key`) | item metrics, read-only, small cohorts suppressed |
| `vw_attempt_integrity_flags` | one row per completed attempt | flags, severity score, band, explanation |

`student_id`, `attempt_id` and all raw answer columns exist only in `core`. Analytics views use `analytics.pseudonymize(value, namespace)`: SHA-256 hex over `salt:namespace:value`. Joins between facts work on the hashed `attempt_key` / `student_key`.

### `vw_exam_item_stats`

Cohort: answers from completed attempts (`SUBMITTED`, `AUTO_SUBMITTED`).

- `attempt_count`: distinct completed attempts that answered the item.
- `difficulty_pct`: p-value in percent, `100 * mean(is_correct)`.
- `discrimination_index`: `P(correct | top quartile) - P(correct | bottom quartile)` (range -1 to 1). Quartiles use `NTILE(4)` over each attempt's total score, partitioned by exam, ordered by `score ASC, attempt_id ASC` (quartile 4 = top, quartile 1 = bottom).
- `avg_seconds`: `AVG(time_spent_seconds)`.
- `p50_seconds`, `p90_seconds`: `PERCENTILE_CONT(0.5 / 0.9) WITHIN GROUP (ORDER BY time_spent_seconds)`.
- Suppression: `HAVING COUNT(DISTINCT attempt_id) >= 20`. Items with fewer than 20 completed attempts do not appear. Change the constant in one place in `02_warehouse_views.sql` if policy changes.

### `vw_attempt_integrity_flags`

Only completed attempts (`SUBMITTED`, `AUTO_SUBMITTED`).

| Signal | Rule |
| --- | --- |
| `fast_answer_flag` | answer time < 50% of the question baseline (configured `baseline_seconds`, else peer median). Flag when at least 3 fast answers and at least 30% of timed answers are fast |
| `rapid_submission_flag` | `duration_seconds / (duration_minutes * 60) < 0.15` |
| `tab_switch_flag` | `TAB_BLUR` count >= 3 and (z-score >= 2 vs. the exam mean/stddev, or count above the exam 95th percentile) |
| `severity_score` | 0-100 weighted sum: fast answers 35, tab-blur spike 40, rapid submission 25 |
| `severity_band` | `NONE` 0, `LOW` 1-39, `MEDIUM` 40-69, `HIGH` 70-100 |
| `explanation` | plain-language reason list; NULL when no flag fired |

## RBAC

Roles are created as `NOLOGIN`; map them to login users outside the scripts. Roles are cluster-wide, so create them once per cluster.

| Role | Grants | Revokes |
| --- | --- | --- |
| `app_ingest` | `USAGE` on `core`; `SELECT, INSERT, UPDATE, DELETE` on all `core` tables; `USAGE, SELECT` on `core` sequences | all on `analytics` schema |
| `bi_reader` | `USAGE` on `analytics`; `SELECT` on `dim_exam`, `dim_question`, `dim_student`, `fact_attempts`, `fact_attempt_answers`, `fact_proctor_events`, `vw_exam_item_stats` | all on `core`; all on `vw_attempt_integrity_flags` |
| `integrity_analyst` | same `SELECT` grants as `bi_reader`, plus `vw_attempt_integrity_flags` | all on `core` |

All privileges are revoked from `PUBLIC` on both schemas, all tables in them, and the `pseudonymize` function. Views run with owner rights, so BI roles read `analytics` without any privilege on `core`.

## Seed data and checks (`04_seed_and_tests.sql`)

- `SEED-BIO101`: 30 completed attempts and 1 `VOIDED` attempt, 8 questions. Holds 22 normal students, 8 fast guessers, 3 tab-blur outliers (16, 20, 24 events) and question Q07 with negative discrimination.
- `SEED-MATH204`: 5 attempts, 4 questions. Suppressed by `vw_exam_item_stats` because it is below the cohort threshold.
- V1 row counts, V2 range/NULL/hash checks, V3 item-stat ranges plus suppression and negative discrimination, V4 integrity flags, V5 `INFORMATION_SCHEMA` check that no forbidden column appears in `vw_exam_item_stats` or any analytics view.
- R1-R5 return readable reports: item stats, severity summary, flagged attempts with reasons, privacy audit count (must be 0), row counts.
