# Spec: `dim_customer` (SCD Type 2 Pipeline)

## 1. Metadata

| Field | Value |
| :--- | :--- |
| **Pipeline ID** | `pl_dim_customer_scd2` |
| **Spec Status** | `APPROVED` |
| **Source** | `data/raw/customers.csv` |
| **Target Table** | `dim_customer` |
| **SQL Dialect** | DuckDB ANSI SQL |
| **Run Parameter** | `:run_date` (`DATE`, format `YYYY-MM-DD`) |

## 2. Schema & Column Mapping

| Target Column | Source Column | Data Type | Role | Transformation / Expression | Nullable |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `customer_sk` | *(derived)* | `VARCHAR` | Surrogate Key (PK) | `MD5(customer_id \|\| '\|' \|\| CAST(effective_from AS VARCHAR))` | NO |
| `customer_id` | `customer_id` | `VARCHAR` | Business Key | `UPPER(TRIM(customer_id))` | NO |
| `full_name` | `full_name` | `VARCHAR` | SCD2 Tracked | `TRIM(full_name)` | NO |
| `email` | `email` | `VARCHAR` | SCD2 Tracked | `LOWER(TRIM(email))` | NO |
| `city` | `city` | `VARCHAR` | SCD2 Tracked | `TRIM(city)` | YES |
| `loyalty_tier` | `loyalty_tier` | `VARCHAR` | SCD2 Tracked | `UPPER(TRIM(loyalty_tier))` | YES |
| `phone` | `phone` | `VARCHAR` | SCD1 In-Place | `TRIM(phone)` — updates active row in place without creating a new version | YES |
| `is_deleted` | `is_deleted` | `BOOLEAN` | Soft Delete | `CAST(is_deleted AS BOOLEAN)` | NO |
| `scd2_hash` | *(derived)* | `VARCHAR` | Hash Diff | `MD5(COALESCE(CAST(full_name AS VARCHAR), '__NULL__') \|\| '\|' \|\| COALESCE(CAST(email AS VARCHAR), '__NULL__') \|\| '\|' \|\| COALESCE(CAST(city AS VARCHAR), '__NULL__') \|\| '\|' \|\| COALESCE(CAST(loyalty_tier AS VARCHAR), '__NULL__'))` | NO |
| `effective_from` | `batch_date` | `DATE` | Technical / Metadata | `CAST(batch_date AS DATE)` | NO |
| `effective_to` | *(derived)* | `DATE` | Technical / Metadata | `DATE '9999-12-31'` for active; `:run_date - INTERVAL 1 DAY` when closed | NO |
| `is_current` | *(derived)* | `BOOLEAN` | Technical / Metadata | `TRUE` for active row; `FALSE` when expired | NO |
| `source_updated_at` | `updated_at` | `TIMESTAMP` | Technical / Metadata | `CAST(updated_at AS TIMESTAMP)` | NO |
| `dw_loaded_at` | *(system)* | `TIMESTAMP` | Technical / Metadata | `CURRENT_TIMESTAMP` | NO |

**`scd2_hash` column order (SCD2 tracked columns only)**: `full_name`, `email`, `city`, `loyalty_tier`.
`phone` (SCD1), `is_deleted`, `customer_id`, and all technical/metadata columns are **excluded** from `scd2_hash`.

## 3. Deduplication & Staging Rules

1. **Batch Filter**: Keep only rows where `CAST(batch_date AS DATE) = CAST(:run_date AS DATE)`.
2. **Data Quality (DQ) Rejection Rules**:
   - Reject rows where `customer_id IS NULL` or `TRIM(customer_id) = ''`.
   - Reject rows where `email IS NULL` or `POSITION('@' IN TRIM(email)) = 0` (missing `'@'`).
3. **Deduplication**: Partition by standardized `customer_id` (`UPPER(TRIM(customer_id))`), order by `CAST(updated_at AS TIMESTAMP) DESC`, keep `ROW_NUMBER() = 1` (latest `updated_at`).
4. **Standardization Order**: Apply `TRIM`, `UPPER`, `LOWER`, and type casts **before** computing `scd2_hash` and `customer_sk`.

## 4. SCD Type 2 State Transition Rules

Execute all state transitions inside a single atomic transaction (`BEGIN TRANSACTION;` ... `COMMIT;`):

| Scenario | Match Condition | Action on Existing Active Row | Action on Incoming Staged Row |
| :--- | :--- | :--- | :--- |
| **New Customer** | No active row for `customer_id` and `is_deleted = FALSE` | None | `INSERT` with `effective_from = CAST(:run_date AS DATE)`, `effective_to = DATE '9999-12-31'`, `is_current = TRUE`, `is_deleted = FALSE` |
| **Unchanged** | Active row exists; `scd2_hash` matches; `phone` matches; `is_deleted = FALSE` | No-op | No-op |
| **SCD1-Only Change (`phone`)** | Active row exists; `scd2_hash` matches; `is_deleted = FALSE`; `phone IS DISTINCT FROM target.phone` | `UPDATE` `phone` (and `source_updated_at`, `dw_loaded_at`) in place without changing `customer_sk`, `effective_from`, `effective_to`, or `is_current` | Do **NOT** insert a new version |
| **SCD2 Change** | Active row exists with `effective_from < CAST(:run_date AS DATE)`; `is_deleted = FALSE`; `scd2_hash` differs | `UPDATE`: `effective_to = CAST(:run_date AS DATE) - INTERVAL 1 DAY`, `is_current = FALSE` | `INSERT` new version (`effective_from = CAST(:run_date AS DATE)`, `effective_to = DATE '9999-12-31'`, `is_current = TRUE`, `is_deleted = FALSE`) carrying new SCD2 + SCD1 values |
| **Soft Delete** | Active row exists with `effective_from < CAST(:run_date AS DATE)`; incoming `is_deleted = TRUE` | `UPDATE`: `effective_to = CAST(:run_date AS DATE) - INTERVAL 1 DAY`, `is_current = FALSE`, `is_deleted = TRUE` | Do **NOT** insert a new active row |
| **Absent from Batch** | Active row exists; `customer_id` absent in `:run_date` batch | Untouched (remains `is_current = TRUE`) | None |
| **Idempotent Re-run** | Re-running same `:run_date` | Guard expiration with `effective_from < CAST(:run_date AS DATE)` | Guard insert with `NOT EXISTS` on deterministic `customer_sk` (and never insert soft-deleted rows) |

## 5. Generated Deliverables Required

1. `sql/ddl/01_create_dim_customer.sql`
2. `sql/pipelines/01_load_dim_customer.sql`
3. `sql/tests/01_test_dim_customer.sql`

## 6. Acceptance Criteria

- **After `2026-12-01`**:
  - `Total = 5`, `Active = 5`, `Expired = 0`.
  - Customers `C001`–`C005` are each present once with `effective_from = 2026-12-01`, `effective_to = 9999-12-31`, `is_current = TRUE`, `is_deleted = FALSE`.
- **After `2026-12-02`**:
  - `Total = 7`, `Active = 5`, `Expired = 2`.
  - `C001`: 2 rows — `v1` expired (`Pune`, `SILVER`, `2026-12-01` to `2026-12-01`, `is_current = FALSE`) & `v2` active (`Bengaluru`, `GOLD`, `2026-12-02` to `9999-12-31`, `is_current = TRUE`).
  - `C002`: 1 active row — `phone` updated in place to `9999911111` (still `effective_from = 2026-12-01`, `is_current = TRUE`).
  - `C003`: unchanged — 1 active row (`effective_from = 2026-12-01`).
  - `C004`: expired & soft-deleted — 1 row (`effective_from = 2026-12-01`, `effective_to = 2026-12-01`, `is_current = FALSE`, `is_deleted = TRUE`), **0 active rows**.
  - `C005`: untouched active (`effective_from = 2026-12-01`, `is_current = TRUE`).
  - `C006`: inserted active (`effective_from = 2026-12-02`, `effective_to = 9999-12-31`, `is_current = TRUE`).
- **After re-running `2026-12-02`**:
  - Idempotent: `Total = 7`, `Active = 5`, `Expired = 2`; surrogate keys, hashes, flags, and date windows unchanged.
- **SQL Test Suite**:
  - Every assertion in `sql/tests/01_test_dim_customer.sql` returns **0 rows**.
