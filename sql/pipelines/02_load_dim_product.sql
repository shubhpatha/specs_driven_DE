-- ============================================================================
-- Pipeline ID : pl_dim_product_scd2
-- Spec File   : specs/dim_product.spec.md
-- Deliverable : sql/pipelines/02_load_dim_product.sql
-- Dialect     : DuckDB ANSI SQL
-- Description : Atomic, idempotent SCD Type 2 load for dim_product
-- Parameter   : :run_date (DATE, format 'YYYY-MM-DD')
-- ============================================================================

BEGIN TRANSACTION;

-- ----------------------------------------------------------------------------
-- 1. Staging temp table: filter, DQ validate, deduplicate, standardize, hash
-- ----------------------------------------------------------------------------
CREATE OR REPLACE TEMP TABLE stg_dim_product AS
WITH raw_source AS (
    SELECT
        product_id,
        product_name,
        product_description,
        category,
        supplier_name,
        unit_price,
        currency,
        status,
        updated_at,
        batch_date
    FROM read_csv_auto(
        'data/raw/products.csv',
        header = TRUE,
        all_varchar = TRUE
    )
),
filtered_batch AS (
    SELECT
        product_id,
        product_name,
        product_description,
        category,
        supplier_name,
        unit_price,
        currency,
        status,
        updated_at,
        batch_date
    FROM raw_source
    WHERE TRY_CAST(batch_date AS DATE) = CAST(:run_date AS DATE)
),
dq_validated AS (
    SELECT
        product_id,
        product_name,
        product_description,
        category,
        supplier_name,
        unit_price,
        currency,
        status,
        updated_at,
        batch_date
    FROM filtered_batch
    WHERE product_id IS NOT NULL
        AND TRIM(product_id) <> ''
        AND TRY_CAST(unit_price AS DECIMAL(12,2)) IS NOT NULL
        AND TRY_CAST(unit_price AS DECIMAL(12,2)) > 0
        AND status IS NOT NULL
        AND UPPER(TRIM(status)) IN ('ACTIVE', 'INACTIVE', 'DISCONTINUED')
        AND TRY_CAST(updated_at AS TIMESTAMP) IS NOT NULL
),
deduplicated AS (
    SELECT
        product_id,
        product_name,
        product_description,
        category,
        supplier_name,
        unit_price,
        currency,
        status,
        updated_at,
        batch_date,
        ROW_NUMBER() OVER (
            PARTITION BY UPPER(TRIM(product_id))
            ORDER BY
                TRY_CAST(updated_at AS TIMESTAMP) DESC,
                UPPER(TRIM(product_id)) ASC
        ) AS rn
    FROM dq_validated
),
standardized AS (
    SELECT
        UPPER(TRIM(product_id)) AS product_id,
        TRIM(product_name) AS product_name,
        NULLIF(TRIM(category), '') AS category,
        NULLIF(TRIM(supplier_name), '') AS supplier_name,
        CAST(unit_price AS DECIMAL(12,2)) AS unit_price,
        CAST(UPPER(TRIM(currency)) AS CHAR(3)) AS currency,
        UPPER(TRIM(status)) AS status,
        NULLIF(TRIM(product_description), '') AS product_description,
        CAST(batch_date AS DATE) AS effective_from,
        CAST(updated_at AS TIMESTAMP) AS source_updated_at
    FROM deduplicated
    WHERE rn = 1
),
hashed AS (
    SELECT
        MD5(
            product_id || '|' ||
            CAST(effective_from AS VARCHAR)
        ) AS product_sk,
        product_id,
        product_name,
        category,
        supplier_name,
        unit_price,
        currency,
        status,
        product_description,
        MD5(
            COALESCE(CAST(product_name AS VARCHAR), '__NULL__') || '|' ||
            COALESCE(CAST(category AS VARCHAR), '__NULL__') || '|' ||
            COALESCE(CAST(supplier_name AS VARCHAR), '__NULL__') || '|' ||
            COALESCE(CAST(unit_price AS VARCHAR), '__NULL__') || '|' ||
            COALESCE(CAST(currency AS VARCHAR), '__NULL__') || '|' ||
            COALESCE(CAST(status AS VARCHAR), '__NULL__')
        ) AS scd2_hash,
        effective_from,
        source_updated_at
    FROM standardized
)
SELECT
    product_sk,
    product_id,
    product_name,
    category,
    supplier_name,
    unit_price,
    currency,
    status,
    product_description,
    scd2_hash,
    effective_from,
    source_updated_at
FROM hashed;

-- ----------------------------------------------------------------------------
-- 2. SCD2 expire UPDATE
--    Closes active rows from earlier batches whose scd2_hash changed.
--    Status changes (e.g., ACTIVE -> DISCONTINUED) are tracked inside
--    scd2_hash and therefore trigger normal SCD2 expiration + new insert.
-- ----------------------------------------------------------------------------
UPDATE dim_product AS tgt
SET
    effective_to = CAST(:run_date AS DATE) - INTERVAL 1 DAY,
    is_current = FALSE,
    dw_loaded_at = CURRENT_TIMESTAMP
FROM stg_dim_product AS stg
WHERE tgt.product_id = stg.product_id
    AND tgt.is_current = TRUE
    AND tgt.effective_from < CAST(:run_date AS DATE)
    AND tgt.scd2_hash <> stg.scd2_hash;

-- ----------------------------------------------------------------------------
-- 3. SCD1 in-place UPDATE
--    Updates product_description only when scd2_hash matches.
-- ----------------------------------------------------------------------------
UPDATE dim_product AS tgt
SET
    product_description = stg.product_description,
    source_updated_at = stg.source_updated_at,
    dw_loaded_at = CURRENT_TIMESTAMP
FROM stg_dim_product AS stg
WHERE tgt.product_id = stg.product_id
    AND tgt.is_current = TRUE
    AND tgt.scd2_hash = stg.scd2_hash
    AND tgt.product_description IS DISTINCT FROM stg.product_description;

-- ----------------------------------------------------------------------------
-- 4. New & versioned row INSERT
--    Inserts new products and new SCD2 versions (including DISCONTINUED status
--    rows as is_current = TRUE). Guarded by NOT EXISTS on deterministic
--    product_sk for idempotency.
-- ----------------------------------------------------------------------------
INSERT INTO dim_product (
    product_sk,
    product_id,
    product_name,
    category,
    supplier_name,
    unit_price,
    currency,
    status,
    product_description,
    scd2_hash,
    effective_from,
    effective_to,
    is_current,
    source_updated_at,
    dw_loaded_at
)
SELECT
    stg.product_sk,
    stg.product_id,
    stg.product_name,
    stg.category,
    stg.supplier_name,
    stg.unit_price,
    stg.currency,
    stg.status,
    stg.product_description,
    stg.scd2_hash,
    stg.effective_from,
    DATE '9999-12-31' AS effective_to,
    TRUE AS is_current,
    stg.source_updated_at,
    CURRENT_TIMESTAMP AS dw_loaded_at
FROM stg_dim_product AS stg
WHERE NOT EXISTS (
        SELECT 1
        FROM dim_product AS tgt
        WHERE tgt.product_id = stg.product_id
            AND tgt.is_current = TRUE
            AND tgt.scd2_hash = stg.scd2_hash
    )
    AND NOT EXISTS (
        SELECT 1
        FROM dim_product AS tgt
        WHERE tgt.product_sk = stg.product_sk
    );

DROP TABLE IF EXISTS stg_dim_product;

COMMIT;
