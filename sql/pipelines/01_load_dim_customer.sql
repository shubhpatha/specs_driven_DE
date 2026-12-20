-- ============================================================================
-- Pipeline ID : pl_dim_customer_scd2
-- Spec File   : specs/dim_customer.spec.md
-- Deliverable : sql/pipelines/01_load_dim_customer.sql
-- Dialect     : DuckDB ANSI SQL
-- Description : Atomic, idempotent SCD Type 2 load for dim_customer
-- Parameter   : :run_date (DATE, format 'YYYY-MM-DD')
-- ============================================================================

BEGIN TRANSACTION;

-- ----------------------------------------------------------------------------
-- 1. Staging temp table: filter, DQ validate, deduplicate, standardize, hash
-- ----------------------------------------------------------------------------
CREATE OR REPLACE TEMP TABLE stg_dim_customer AS
WITH raw_source AS (
    SELECT
        customer_id,
        full_name,
        email,
        phone,
        city,
        loyalty_tier,
        is_deleted,
        updated_at,
        batch_date
    FROM read_csv_auto(
        'data/raw/customers.csv',
        header = TRUE,
        all_varchar = TRUE
    )
),
filtered_batch AS (
    SELECT
        customer_id,
        full_name,
        email,
        phone,
        city,
        loyalty_tier,
        is_deleted,
        updated_at,
        batch_date
    FROM raw_source
    WHERE TRY_CAST(batch_date AS DATE) = CAST(:run_date AS DATE)
),
dq_validated AS (
    SELECT
        customer_id,
        full_name,
        email,
        phone,
        city,
        loyalty_tier,
        is_deleted,
        updated_at,
        batch_date
    FROM filtered_batch
    WHERE customer_id IS NOT NULL
        AND TRIM(customer_id) <> ''
        AND email IS NOT NULL
        AND POSITION('@' IN TRIM(email)) > 0
        AND TRY_CAST(updated_at AS TIMESTAMP) IS NOT NULL
        AND TRY_CAST(is_deleted AS BOOLEAN) IS NOT NULL
),
deduplicated AS (
    SELECT
        customer_id,
        full_name,
        email,
        phone,
        city,
        loyalty_tier,
        is_deleted,
        updated_at,
        batch_date,
        ROW_NUMBER() OVER (
            PARTITION BY UPPER(TRIM(customer_id))
            ORDER BY
                TRY_CAST(updated_at AS TIMESTAMP) DESC,
                UPPER(TRIM(customer_id)) ASC
        ) AS rn
    FROM dq_validated
),
standardized AS (
    SELECT
        UPPER(TRIM(customer_id)) AS customer_id,
        TRIM(full_name) AS full_name,
        LOWER(TRIM(email)) AS email,
        NULLIF(TRIM(city), '') AS city,
        NULLIF(UPPER(TRIM(loyalty_tier)), '') AS loyalty_tier,
        NULLIF(TRIM(phone), '') AS phone,
        CAST(is_deleted AS BOOLEAN) AS is_deleted,
        CAST(batch_date AS DATE) AS effective_from,
        CAST(updated_at AS TIMESTAMP) AS source_updated_at
    FROM deduplicated
    WHERE rn = 1
),
hashed AS (
    SELECT
        MD5(
            customer_id || '|' ||
            CAST(effective_from AS VARCHAR)
        ) AS customer_sk,
        customer_id,
        full_name,
        email,
        city,
        loyalty_tier,
        phone,
        is_deleted,
        MD5(
            COALESCE(CAST(full_name AS VARCHAR), '__NULL__') || '|' ||
            COALESCE(CAST(email AS VARCHAR), '__NULL__') || '|' ||
            COALESCE(CAST(city AS VARCHAR), '__NULL__') || '|' ||
            COALESCE(CAST(loyalty_tier AS VARCHAR), '__NULL__')
        ) AS scd2_hash,
        effective_from,
        source_updated_at
    FROM standardized
)
SELECT
    customer_sk,
    customer_id,
    full_name,
    email,
    city,
    loyalty_tier,
    phone,
    is_deleted,
    scd2_hash,
    effective_from,
    source_updated_at
FROM hashed;

-- ----------------------------------------------------------------------------
-- 2. SCD2 expire & soft-delete UPDATE
--    Closes active rows from earlier batches whose SCD2 hash changed OR that
--    are soft-deleted in the incoming batch.
-- ----------------------------------------------------------------------------
UPDATE dim_customer AS tgt
SET
    effective_to = CAST(:run_date AS DATE) - INTERVAL 1 DAY,
    is_current = FALSE,
    is_deleted = CASE
        WHEN stg.is_deleted = TRUE THEN TRUE
        ELSE tgt.is_deleted
    END,
    source_updated_at = CASE
        WHEN stg.is_deleted = TRUE THEN stg.source_updated_at
        ELSE tgt.source_updated_at
    END,
    dw_loaded_at = CURRENT_TIMESTAMP
FROM stg_dim_customer AS stg
WHERE tgt.customer_id = stg.customer_id
    AND tgt.is_current = TRUE
    AND tgt.effective_from < CAST(:run_date AS DATE)
    AND (
        stg.is_deleted = TRUE
        OR tgt.scd2_hash <> stg.scd2_hash
    );

-- ----------------------------------------------------------------------------
-- 3. SCD1 in-place UPDATE
--    Updates phone only when scd2_hash matches and entity is not soft-deleted.
-- ----------------------------------------------------------------------------
UPDATE dim_customer AS tgt
SET
    phone = stg.phone,
    source_updated_at = stg.source_updated_at,
    dw_loaded_at = CURRENT_TIMESTAMP
FROM stg_dim_customer AS stg
WHERE tgt.customer_id = stg.customer_id
    AND tgt.is_current = TRUE
    AND stg.is_deleted = FALSE
    AND tgt.scd2_hash = stg.scd2_hash
    AND tgt.phone IS DISTINCT FROM stg.phone;

-- ----------------------------------------------------------------------------
-- 4. New & versioned row INSERT
--    Inserts new customers and new SCD2 versions only (never soft-deleted rows).
--    Guarded by NOT EXISTS on deterministic customer_sk for idempotency.
-- ----------------------------------------------------------------------------
INSERT INTO dim_customer (
    customer_sk,
    customer_id,
    full_name,
    email,
    city,
    loyalty_tier,
    phone,
    is_deleted,
    scd2_hash,
    effective_from,
    effective_to,
    is_current,
    source_updated_at,
    dw_loaded_at
)
SELECT
    stg.customer_sk,
    stg.customer_id,
    stg.full_name,
    stg.email,
    stg.city,
    stg.loyalty_tier,
    stg.phone,
    FALSE AS is_deleted,
    stg.scd2_hash,
    stg.effective_from,
    DATE '9999-12-31' AS effective_to,
    TRUE AS is_current,
    stg.source_updated_at,
    CURRENT_TIMESTAMP AS dw_loaded_at
FROM stg_dim_customer AS stg
WHERE stg.is_deleted = FALSE
    AND NOT EXISTS (
        SELECT 1
        FROM dim_customer AS tgt
        WHERE tgt.customer_id = stg.customer_id
            AND tgt.is_current = TRUE
            AND tgt.scd2_hash = stg.scd2_hash
    )
    AND NOT EXISTS (
        SELECT 1
        FROM dim_customer AS tgt
        WHERE tgt.customer_sk = stg.customer_sk
    );

DROP TABLE IF EXISTS stg_dim_customer;

COMMIT;
