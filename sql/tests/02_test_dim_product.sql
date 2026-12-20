-- ============================================================================
-- Pipeline ID : pl_dim_product_scd2
-- Spec File   : specs/dim_product.spec.md
-- Deliverable : sql/tests/02_test_dim_product.sql
-- Dialect     : DuckDB ANSI SQL
-- Description : Read-only 0-row-failure SCD2 & acceptance tests for dim_product
--               (Expected post-2026-12-02 state: Total=8, Active=6, Expired=2)
-- ============================================================================

WITH ordered_windows AS (
    SELECT
        product_sk,
        product_id,
        effective_from,
        effective_to,
        is_current,
        LEAD(effective_from) OVER (
            PARTITION BY product_id
            ORDER BY effective_from ASC, product_sk ASC
        ) AS next_effective_from
    FROM dim_product
),
row_counts AS (
    SELECT
        COUNT(*) AS total_rows,
        COUNT(*) FILTER (WHERE is_current = TRUE) AS active_rows,
        COUNT(*) FILTER (WHERE is_current = FALSE) AS expired_rows
    FROM dim_product
),
all_assertions AS (
    -- 1. Surrogate key uniqueness
    SELECT
        'unique_product_sk' AS test_name,
        product_sk AS failed_key,
        'Duplicate product_sk count=' || CAST(COUNT(*) AS VARCHAR) AS details
    FROM dim_product
    GROUP BY product_sk
    HAVING COUNT(*) > 1

    UNION ALL

    -- 2. Required NOT NULL and non-blank invariants
    SELECT
        'not_null_required_columns' AS test_name,
        COALESCE(product_sk, '__NULL__') AS failed_key,
        'Null or blank required column detected' AS details
    FROM dim_product
    WHERE product_sk IS NULL
        OR product_id IS NULL
        OR TRIM(product_id) = ''
        OR product_name IS NULL
        OR unit_price IS NULL
        OR currency IS NULL
        OR status IS NULL
        OR scd2_hash IS NULL
        OR effective_from IS NULL
        OR effective_to IS NULL
        OR is_current IS NULL
        OR source_updated_at IS NULL
        OR dw_loaded_at IS NULL

    UNION ALL

    -- 3. Single active version per business key (at most one active row)
    SELECT
        'single_active_per_product' AS test_name,
        product_id AS failed_key,
        'Active row count=' || CAST(COUNT(*) AS VARCHAR) AS details
    FROM dim_product
    WHERE is_current = TRUE
    GROUP BY product_id
    HAVING COUNT(*) > 1

    UNION ALL

    -- 4. Non-overlapping and valid effective date windows
    SELECT
        'non_overlapping_date_windows' AS test_name,
        product_id AS failed_key,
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
        product_sk AS failed_key,
        'Mismatch is_current='
            || CAST(is_current AS VARCHAR)
            || ', effective_to='
            || CAST(effective_to AS VARCHAR) AS details
    FROM dim_product
    WHERE (is_current = TRUE AND effective_to <> DATE '9999-12-31')
        OR (is_current = FALSE AND effective_to >= DATE '9999-12-31')

    UNION ALL

    -- 6. Deterministic surrogate key parity
    SELECT
        'product_sk_formula_parity' AS test_name,
        product_sk AS failed_key,
        'Stored product_sk does not match MD5(product_id|effective_from)' AS details
    FROM dim_product
    WHERE product_sk <> MD5(
        product_id || '|' ||
        CAST(effective_from AS VARCHAR)
    )

    UNION ALL

    -- 7. Null-safe deterministic scd2_hash recomputation parity
    SELECT
        'scd2_hash_formula_parity' AS test_name,
        product_sk AS failed_key,
        'Stored scd2_hash does not match recomputed SCD2 column hash' AS details
    FROM dim_product
    WHERE scd2_hash <> MD5(
        COALESCE(CAST(product_name AS VARCHAR), '__NULL__') || '|' ||
        COALESCE(CAST(category AS VARCHAR), '__NULL__') || '|' ||
        COALESCE(CAST(supplier_name AS VARCHAR), '__NULL__') || '|' ||
        COALESCE(CAST(unit_price AS VARCHAR), '__NULL__') || '|' ||
        COALESCE(CAST(currency AS VARCHAR), '__NULL__') || '|' ||
        COALESCE(CAST(status AS VARCHAR), '__NULL__')
    )

    UNION ALL

    -- 8. DQ positive unit_price check
    SELECT
        'dq_positive_unit_price' AS test_name,
        product_id AS failed_key,
        'Non-positive unit_price=' || CAST(unit_price AS VARCHAR) AS details
    FROM dim_product
    WHERE unit_price <= 0

    UNION ALL

    -- 9. DQ allowed status domain check
    SELECT
        'dq_valid_status_domain' AS test_name,
        product_id AS failed_key,
        'Invalid status=' || status AS details
    FROM dim_product
    WHERE status NOT IN ('ACTIVE', 'INACTIVE', 'DISCONTINUED')

    UNION ALL

    -- 10. Acceptance criteria counts after 2026-12-02 (Total=8, Active=6, Expired=2)
    SELECT
        'acceptance_counts_2026_12_02' AS test_name,
        'dim_product' AS failed_key,
        'total=' || CAST(total_rows AS VARCHAR)
            || ', active=' || CAST(active_rows AS VARCHAR)
            || ', expired=' || CAST(expired_rows AS VARCHAR) AS details
    FROM row_counts
    WHERE total_rows <> 8
        OR active_rows <> 6
        OR expired_rows <> 2

    UNION ALL

    -- 11. P101 SCD2 versioning for price change (2499.00 -> 2799.00)
    SELECT
        'acceptance_p101_price_scd2' AS test_name,
        'P101' AS failed_key,
        'Expected 2 rows: v1 expired (2499.00, 2026-12-01..2026-12-01), v2 active (2799.00, 2026-12-02..9999-12-31)' AS details
    FROM (
        SELECT
            COUNT(*) AS cnt,
            COUNT(*) FILTER (
                WHERE effective_from = DATE '2026-12-01'
                    AND effective_to = DATE '2026-12-01'
                    AND is_current = FALSE
                    AND unit_price = CAST(2499.00 AS DECIMAL(12,2))
            ) AS v1_ok,
            COUNT(*) FILTER (
                WHERE effective_from = DATE '2026-12-02'
                    AND effective_to = DATE '9999-12-31'
                    AND is_current = TRUE
                    AND unit_price = CAST(2799.00 AS DECIMAL(12,2))
            ) AS v2_ok
        FROM dim_product
        WHERE product_id = 'P101'
    ) AS p101_check
    WHERE cnt <> 2 OR v1_ok <> 1 OR v2_ok <> 1

    UNION ALL

    -- 12. P102 SCD1 in-place description update (1 active row, effective_from unchanged)
    SELECT
        'acceptance_p102_scd1_description' AS test_name,
        'P102' AS failed_key,
        'Expected 1 active row with updated RGB description and effective_from=2026-12-01' AS details
    FROM (
        SELECT
            COUNT(*) AS cnt,
            COUNT(*) FILTER (
                WHERE effective_from = DATE '2026-12-01'
                    AND effective_to = DATE '9999-12-31'
                    AND is_current = TRUE
                    AND product_description = 'Hot-swappable RGB tactile switches'
            ) AS match_ok
        FROM dim_product
        WHERE product_id = 'P102'
    ) AS p102_check
    WHERE cnt <> 1 OR match_ok <> 1

    UNION ALL

    -- 13. P103 status & supplier SCD2 transition (v2 active as DISCONTINUED & PortLink Global)
    SELECT
        'acceptance_p103_status_scd2' AS test_name,
        'P103' AS failed_key,
        'Expected 2 rows: v1 expired (PortLink Tech/ACTIVE), v2 active (PortLink Global/DISCONTINUED)' AS details
    FROM (
        SELECT
            COUNT(*) AS cnt,
            COUNT(*) FILTER (
                WHERE effective_from = DATE '2026-12-01'
                    AND effective_to = DATE '2026-12-01'
                    AND is_current = FALSE
                    AND supplier_name = 'PortLink Tech'
                    AND status = 'ACTIVE'
            ) AS v1_ok,
            COUNT(*) FILTER (
                WHERE effective_from = DATE '2026-12-02'
                    AND effective_to = DATE '9999-12-31'
                    AND is_current = TRUE
                    AND supplier_name = 'PortLink Global'
                    AND status = 'DISCONTINUED'
            ) AS v2_ok
        FROM dim_product
        WHERE product_id = 'P103'
    ) AS p103_check
    WHERE cnt <> 2 OR v1_ok <> 1 OR v2_ok <> 1

    UNION ALL

    -- 14. P104 & P105 untouched active rows from 2026-12-01
    SELECT
        'acceptance_p104_p105_untouched' AS test_name,
        'P104,P105' AS failed_key,
        'Expected 2 untouched active rows from 2026-12-01' AS details
    FROM (
        SELECT
            COUNT(*) AS cnt,
            COUNT(*) FILTER (
                WHERE effective_from = DATE '2026-12-01'
                    AND effective_to = DATE '9999-12-31'
                    AND is_current = TRUE
            ) AS match_ok
        FROM dim_product
        WHERE product_id IN ('P104', 'P105')
    ) AS p104_p105_check
    WHERE cnt <> 2 OR match_ok <> 2

    UNION ALL

    -- 15. P106 newly inserted active on 2026-12-02
    SELECT
        'acceptance_p106_inserted' AS test_name,
        'P106' AS failed_key,
        'Expected 1 active row inserted with effective_from=2026-12-02' AS details
    FROM (
        SELECT
            COUNT(*) AS cnt,
            COUNT(*) FILTER (
                WHERE effective_from = DATE '2026-12-02'
                    AND effective_to = DATE '9999-12-31'
                    AND is_current = TRUE
            ) AS match_ok
        FROM dim_product
        WHERE product_id = 'P106'
    ) AS p106_check
    WHERE cnt <> 1 OR match_ok <> 1
)
SELECT
    test_name,
    failed_key,
    details
FROM all_assertions;
