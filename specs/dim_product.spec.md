# Spec: `dim_product` (SCD Type 2 Pipeline)

## 1. Metadata

| Field | Value |
| :--- | :--- |
| **Pipeline ID** | `pl_dim_product_scd2` |
| **Spec Status** | `APPROVED` |
| **Source** | `data/raw/products.csv` |
| **Target Table** | `dim_product` |
| **SQL Dialect** | DuckDB ANSI SQL |
| **Run Parameter** | `:run_date` (`DATE`, format `YYYY-MM-DD`) |

## 2. Schema & Column Mapping

| Target Column | Source Column | Data Type | Role | Transformation / Expression | Nullable |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `product_sk` | *(derived)* | `VARCHAR` | Surrogate Key (PK) | `MD5(product_id \|\| '\|' \|\| CAST(effective_from AS VARCHAR))` | NO |
| `product_id` | `product_id` | `VARCHAR` | Business Key | `UPPER(TRIM(product_id))` | NO |
| `product_name` | `product_name` | `VARCHAR` | SCD2 Tracked | `TRIM(product_name)` | NO |
| `category` | `category` | `VARCHAR` | SCD2 Tracked | `TRIM(category)` | YES |
| `supplier_name` | `supplier_name` | `VARCHAR` | SCD2 Tracked | `TRIM(supplier_name)` | YES |
| `unit_price` | `unit_price` | `DECIMAL(12,2)` | SCD2 Tracked | `CAST(unit_price AS DECIMAL(12,2))` | NO |
| `currency` | `currency` | `CHAR(3)` | SCD2 Tracked | `CAST(UPPER(TRIM(currency)) AS CHAR(3))` | NO |
| `status` | `status` | `VARCHAR` | SCD2 Tracked | `UPPER(TRIM(status))` — status changes are normal SCD2 transitions | NO |
| `product_description` | `product_description` | `VARCHAR` | SCD1 In-Place | `TRIM(product_description)` — updates active row in place without creating a new version | YES |
| `scd2_hash` | *(derived)* | `VARCHAR` | Hash Diff | `MD5(COALESCE(CAST(product_name AS VARCHAR), '__NULL__') \|\| '\|' \|\| COALESCE(CAST(category AS VARCHAR), '__NULL__') \|\| '\|' \|\| COALESCE(CAST(supplier_name AS VARCHAR), '__NULL__') \|\| '\|' \|\| COALESCE(CAST(unit_price AS VARCHAR), '__NULL__') \|\| '\|' \|\| COALESCE(CAST(currency AS VARCHAR), '__NULL__') \|\| '\|' \|\| COALESCE(CAST(status AS VARCHAR), '__NULL__'))` | NO |
| `effective_from` | `batch_date` | `DATE` | Technical / Metadata | `CAST(batch_date AS DATE)` | NO |
| `effective_to` | *(derived)* | `DATE` | Technical / Metadata | `DATE '9999-12-31'` for active; `:run_date - INTERVAL 1 DAY` when closed | NO |
| `is_current` | *(derived)* | `BOOLEAN` | Technical / Metadata | `TRUE` for active row; `FALSE` when expired | NO |
| `source_updated_at` | `updated_at` | `TIMESTAMP` | Technical / Metadata | `CAST(updated_at AS TIMESTAMP)` | NO |
| `dw_loaded_at` | *(system)* | `TIMESTAMP` | Technical / Metadata | `CURRENT_TIMESTAMP` | NO |

**`scd2_hash` column order (SCD2 tracked columns only)**: `product_name`, `category`, `supplier_name`, `unit_price`, `currency`, `status`.
`product_description` (SCD1), `product_id`, and all technical/metadata columns are **excluded** from `scd2_hash`.

## 3. Deduplication & Staging Rules

1. **Batch Filter**: Keep only rows where `CAST(batch_date AS DATE) = CAST(:run_date AS DATE)`.
2. **Data Quality (DQ) Rejection Rules**:
   - Reject rows where `product_id IS NULL` or `TRIM(product_id) = ''`.
   - Reject rows where `unit_price IS NULL` or `CAST(unit_price AS DECIMAL(12,2)) <= 0`.
   - Reject rows where `UPPER(TRIM(status)) NOT IN ('ACTIVE', 'INACTIVE', 'DISCONTINUED')` or `status IS NULL`.
3. **Deduplication**: Partition by standardized `product_id` (`UPPER(TRIM(product_id))`), order by `CAST(updated_at AS TIMESTAMP) DESC`, keep `ROW_NUMBER() = 1` (latest `updated_at`).
4. **Standardization Order**: Apply `TRIM`, `UPPER`, and type casts (`DECIMAL(12,2)`, `CHAR(3)`) **before** computing `scd2_hash` and `product_sk`.

## 4. SCD Type 2 State Transition Rules

Execute all state transitions inside a single atomic transaction (`BEGIN TRANSACTION;` ... `COMMIT;`):

| Scenario | Match Condition | Action on Existing Active Row | Action on Incoming Staged Row |
| :--- | :--- | :--- | :--- |
| **New Product** | No active row for `product_id` | None | `INSERT` with `effective_from = CAST(:run_date AS DATE)`, `effective_to = DATE '9999-12-31'`, `is_current = TRUE` |
| **Unchanged** | Active row exists; `scd2_hash` matches; `product_description` matches | No-op | No-op |
| **SCD1-Only Change (`product_description`)** | Active row exists; `scd2_hash` matches; `product_description IS DISTINCT FROM target.product_description` | `UPDATE` `product_description` (and `source_updated_at`, `dw_loaded_at`) in place without changing `product_sk`, `effective_from`, `effective_to`, or `is_current` | Do **NOT** insert a new version |
| **SCD2 Change** | Active row exists with `effective_from < CAST(:run_date AS DATE)`; `scd2_hash` differs | `UPDATE`: `effective_to = CAST(:run_date AS DATE) - INTERVAL 1 DAY`, `is_current = FALSE` | `INSERT` new version (`effective_from = CAST(:run_date AS DATE)`, `effective_to = DATE '9999-12-31'`, `is_current = TRUE`) carrying new SCD2 + SCD1 values |
| **Status Change (e.g., `ACTIVE -> DISCONTINUED`)** | `status` is an SCD2-tracked column (no soft-delete flag on `dim_product`) | Normal SCD2 expire: `effective_to = CAST(:run_date AS DATE) - INTERVAL 1 DAY`, `is_current = FALSE` | Normal SCD2 insert: new `DISCONTINUED` row becomes `is_current = TRUE` (`effective_to = DATE '9999-12-31'`) |
| **Absent from Batch** | Active row exists; `product_id` absent in `:run_date` batch | Untouched (remains `is_current = TRUE`) | None |
| **Idempotent Re-run** | Re-running same `:run_date` | Guard expiration with `effective_from < CAST(:run_date AS DATE)` | Guard insert with `NOT EXISTS` on deterministic `product_sk` |

## 5. Generated Deliverables Required

1. `sql/ddl/02_create_dim_product.sql`
2. `sql/pipelines/02_load_dim_product.sql`
3. `sql/tests/02_test_dim_product.sql`

## 6. Acceptance Criteria

- **After `2026-12-01`**:
  - `Total = 5`, `Active = 5`, `Expired = 0`.
  - Products `P101`–`P105` are each present once with `effective_from = 2026-12-01`, `effective_to = 9999-12-31`, `is_current = TRUE`.
- **After `2026-12-02`**:
  - `Total = 8`, `Active = 6`, `Expired = 2`.
  - `P101`: 2 rows for price change — `v1` expired (`2499.00`, `2026-12-01` to `2026-12-01`, `is_current = FALSE`) & `v2` active (`2799.00`, `2026-12-02` to `9999-12-31`, `is_current = TRUE`).
  - `P102`: 1 active row — `product_description` updated in place to `Hot-swappable RGB tactile switches` (still `effective_from = 2026-12-01`, `is_current = TRUE`).
  - `P103`: 2 rows — `v1` expired (`PortLink Tech`, `ACTIVE`, `2026-12-01` to `2026-12-01`, `is_current = FALSE`) & `v2` active (`PortLink Global`, `DISCONTINUED`, `2026-12-02` to `9999-12-31`, `is_current = TRUE`).
  - `P104` & `P105`: untouched active (`effective_from = 2026-12-01`, `is_current = TRUE`).
  - `P106`: inserted active (`effective_from = 2026-12-02`, `effective_to = 9999-12-31`, `is_current = TRUE`).
- **After re-running `2026-12-02`**:
  - Idempotent: `Total = 8`, `Active = 6`, `Expired = 2`; surrogate keys, hashes, flags, and date windows unchanged.
- **SQL Test Suite**:
  - Every assertion in `sql/tests/02_test_dim_product.sql` returns **0 rows**.
