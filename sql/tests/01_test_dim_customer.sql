-- ============================================================================
-- Pipeline ID : pl_dim_customer_scd2
-- Spec File   : specs/dim_customer.spec.md
-- Deliverable : sql/tests/01_test_dim_customer.sql
-- Dialect     : DuckDB ANSI SQL
-- Description : Read-only 0-row-failure SCD2 & acceptance tests for dim_customer
--               (Expected post-2026-12-02 state: Total=7, Active=5, Expired=2)
-- ============================================================================

WITH ordered_windows AS (
    SELECT
        customer_sk,
        customer_id,
        effective_from,
        effective_to,
        is_current,
        is_deleted,
        LEAD(effective_from) OVER (
            PARTITION BY customer_id
            ORDER BY effective_from ASC, customer_sk ASC
        ) AS next_effective_from
    FROM dim_customer
),
row_counts AS (
    SELECT
        COUNT(*) AS total_rows,
        COUNT(*) FILTER (WHERE is_current = TRUE) AS active_rows,
        COUNT(*) FILTER (WHERE is_current = FALSE) AS expired_rows
    FROM dim_customer
),
all_assertions AS (
    -- 1. Surrogate key uniqueness
    SELECT
        'unique_customer_sk' AS test_name,
        customer_sk AS failed_key,
        'Duplicate customer_sk count=' || CAST(COUNT(*) AS VARCHAR) AS details
    FROM dim_customer
    GROUP BY customer_sk
    HAVING COUNT(*) > 1

    UNION ALL

    -- 2. Required NOT NULL and non-blank invariants
    SELECT
        'not_null_required_columns' AS test_name,
        COALESCE(customer_sk, '__NULL__') AS failed_key,
        'Null or blank required column detected' AS details
    FROM dim_customer
    WHERE customer_sk IS NULL
        OR customer_id IS NULL
        OR TRIM(customer_id) = ''
        OR full_name IS NULL
        OR email IS NULL
        OR is_deleted IS NULL
        OR scd2_hash IS NULL
        OR effective_from IS NULL
        OR effective_to IS NULL
        OR is_current IS NULL
        OR source_updated_at IS NULL
        OR dw_loaded_at IS NULL

    UNION ALL

    -- 3. Single active version per business key (at most one active row)
    SELECT
        'single_active_per_customer' AS test_name,
        customer_id AS failed_key,
        'Active row count=' || CAST(COUNT(*) AS VARCHAR) AS details
    FROM dim_customer
    WHERE is_current = TRUE
    GROUP BY customer_id
    HAVING COUNT(*) > 1

    UNION ALL

    -- 4. Non-overlapping and valid effective date windows
    SELECT
        'non_overlapping_date_windows' AS test_name,
        customer_id AS failed_key,
        'Invalid or overlapping window effective_from='
            || CAST(effective_from AS VARCHAR)
            || ', effective_to='
            || CAST(effective_to AS VARCHAR)
            || ', next_effective_from='
            || COALESCE(CAST(next_effective_from AS VARCHAR), '__NONE__') AS details
    FROM ordered_windows
    WHERE effective_from > effective_to
        OR (
            next_effective_from IS NOT NULL
            AND next_effective_from <= effective_to
        )

    UNION ALL

    -- 5. Active/expired sentinel consistency
    SELECT
        'effective_to_sentinel_consistency' AS test_name,
        customer_sk AS failed_key,
        'Mismatch is_current='
            || CAST(is_current AS VARCHAR)
            || ', effective_to='
            || CAST(effective_to AS VARCHAR) AS details
    FROM dim_customer
    WHERE (is_current = TRUE AND effective_to <> DATE '9999-12-31')
        OR (is_current = FALSE AND effective_to >= DATE '9999-12-31')

    UNION ALL

    -- 6. Soft-deleted rows must never be active
    SELECT
        'soft_deleted_not_active' AS test_name,
        customer_id AS failed_key,
        'Soft-deleted row has is_current=TRUE' AS details
    FROM dim_customer
    WHERE is_deleted = TRUE
        AND is_current = TRUE

    UNION ALL

    -- 7. Deterministic surrogate key parity
    SELECT
        'customer_sk_formula_parity' AS test_name,
        customer_sk AS failed_key,
        'Stored customer_sk does not match MD5(customer_id|effective_from)' AS details
    FROM dim_customer
    WHERE customer_sk <> MD5(
        customer_id || '|' ||
        CAST(effective_from AS VARCHAR)
    )

    UNION ALL

    -- 8. Null-safe deterministic scd2_hash recomputation parity
    SELECT
        'scd2_hash_formula_parity' AS test_name,
        customer_sk AS failed_key,
        'Stored scd2_hash does not match recomputed SCD2 column hash' AS details
    FROM dim_customer
    WHERE scd2_hash <> MD5(
        COALESCE(CAST(full_name AS VARCHAR), '__NULL__') || '|' ||
        COALESCE(CAST(email AS VARCHAR), '__NULL__') || '|' ||
        COALESCE(CAST(city AS VARCHAR), '__NULL__') || '|' ||
        COALESCE(CAST(loyalty_tier AS VARCHAR), '__NULL__')
    )

    UNION ALL

    -- 9. DQ email format check
    SELECT
        'dq_email_contains_at' AS test_name,
        customer_id AS failed_key,
        'Email missing @: ' || email AS details
    FROM dim_customer
    WHERE POSITION('@' IN email) = 0

    UNION ALL

    -- 10. Acceptance criteria counts after 2026-12-02 (Total=7, Active=5, Expired=2)
    SELECT
        'acceptance_counts_2026_12_02' AS test_name,
        'dim_customer' AS failed_key,
        'total=' || CAST(total_rows AS VARCHAR)
            || ', active=' || CAST(active_rows AS VARCHAR)
            || ', expired=' || CAST(expired_rows AS VARCHAR) AS details
    FROM row_counts
    WHERE total_rows <> 7
        OR active_rows <> 5
        OR expired_rows <> 2

    UNION ALL

    -- 11. C001 SCD2 versioning (v1 expired Pune/SILVER, v2 active Bengaluru/GOLD)
    SELECT
        'acceptance_c001_scd2_versions' AS test_name,
        'C001' AS failed_key,
        'Expected 2 rows: v1 expired (Pune/SILVER, 2026-12-01..2026-12-01), v2 active (Bengaluru/GOLD, 2026-12-02..9999-12-31)' AS details
    FROM (
        SELECT
            COUNT(*) AS cnt,
            COUNT(*) FILTER (
                WHERE effective_from = DATE '2026-12-01'
                    AND effective_to = DATE '2026-12-01'
                    AND is_current = FALSE
                    AND is_deleted = FALSE
                    AND city = 'Pune'
                    AND loyalty_tier = 'SILVER'
            ) AS v1_ok,
            COUNT(*) FILTER (
                WHERE effective_from = DATE '2026-12-02'
                    AND effective_to = DATE '9999-12-31'
                    AND is_current = TRUE
                    AND is_deleted = FALSE
                    AND city = 'Bengaluru'
                    AND loyalty_tier = 'GOLD'
            ) AS v2_ok
        FROM dim_customer
        WHERE customer_id = 'C001'
    ) AS c001_check
    WHERE cnt <> 2 OR v1_ok <> 1 OR v2_ok <> 1

    UNION ALL

    -- 12. C002 SCD1 in-place phone update (1 active row, effective_from unchanged)
    SELECT
        'acceptance_c002_scd1_phone' AS test_name,
        'C002' AS failed_key,
        'Expected 1 active row with phone=9999911111 and effective_from=2026-12-01' AS details
    FROM (
        SELECT
            COUNT(*) AS cnt,
            COUNT(*) FILTER (
                WHERE effective_from = DATE '2026-12-01'
                    AND effective_to = DATE '9999-12-31'
                    AND is_current = TRUE
                    AND is_deleted = FALSE
                    AND phone = '9999911111'
            ) AS match_ok
        FROM dim_customer
        WHERE customer_id = 'C002'
    ) AS c002_check
    WHERE cnt <> 1 OR match_ok <> 1

    UNION ALL

    -- 13. C003 unchanged (1 active row from 2026-12-01)
    SELECT
        'acceptance_c003_unchanged' AS test_name,
        'C003' AS failed_key,
        'Expected 1 active row unchanged from 2026-12-01' AS details
    FROM (
        SELECT
            COUNT(*) AS cnt,
            COUNT(*) FILTER (
                WHERE effective_from = DATE '2026-12-01'
                    AND effective_to = DATE '9999-12-31'
                    AND is_current = TRUE
                    AND is_deleted = FALSE
            ) AS match_ok
        FROM dim_customer
        WHERE customer_id = 'C003'
    ) AS c003_check
    WHERE cnt <> 1 OR match_ok <> 1

    UNION ALL

    -- 14. C004 soft-deleted (1 expired row, is_deleted=TRUE, 0 active rows)
    SELECT
        'acceptance_c004_soft_delete' AS test_name,
        'C004' AS failed_key,
        'Expected 1 expired soft-deleted row (2026-12-01..2026-12-01) and 0 active rows' AS details
    FROM (
        SELECT
            COUNT(*) AS cnt,
            COUNT(*) FILTER (
                WHERE effective_from = DATE '2026-12-01'
                    AND effective_to = DATE '2026-12-01'
                    AND is_current = FALSE
                    AND is_deleted = TRUE
            ) AS deleted_ok,
            COUNT(*) FILTER (WHERE is_current = TRUE) AS active_cnt
        FROM dim_customer
        WHERE customer_id = 'C004'
    ) AS c004_check
    WHERE cnt <> 1 OR deleted_ok <> 1 OR active_cnt <> 0

    UNION ALL

    -- 15. C005 absent from day 2 batch remains active
    SELECT
        'acceptance_c005_untouched' AS test_name,
        'C005' AS failed_key,
        'Expected 1 untouched active row from 2026-12-01' AS details
    FROM (
        SELECT
            COUNT(*) AS cnt,
            COUNT(*) FILTER (
                WHERE effective_from = DATE '2026-12-01'
                    AND effective_to = DATE '9999-12-31'
                    AND is_current = TRUE
                    AND is_deleted = FALSE
            ) AS match_ok
        FROM dim_customer
        WHERE customer_id = 'C005'
    ) AS c005_check
    WHERE cnt <> 1 OR match_ok <> 1

    UNION ALL

    -- 16. C006 newly inserted active on 2026-12-02
    SELECT
        'acceptance_c006_inserted' AS test_name,
        'C006' AS failed_key,
        'Expected 1 active row inserted with effective_from=2026-12-02' AS details
    FROM (
        SELECT
            COUNT(*) AS cnt,
            COUNT(*) FILTER (
                WHERE effective_from = DATE '2026-12-02'
                    AND effective_to = DATE '9999-12-31'
                    AND is_current = TRUE
                    AND is_deleted = FALSE
            ) AS match_ok
        FROM dim_customer
        WHERE customer_id = 'C006'
    ) AS c006_check
    WHERE cnt <> 1 OR match_ok <> 1
)
SELECT
    test_name,
    failed_key,
    details
FROM all_assertions;
