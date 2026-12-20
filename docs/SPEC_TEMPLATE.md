# Spec: `<target_table>` (SCD Type 2 Pipeline)

> Copy this template to `specs/<target_table>.spec.md` and replace all `<...>` placeholders. Do not generate SQL until this spec is reviewed and approved.

## 1. Metadata

| Field | Value |
| :--- | :--- |
| **Pipeline ID** | `pl_<target_table>_scd2` |
| **Spec Status** | `DRAFT` / `APPROVED` |
| **Source File / Table** | `data/raw/<source>.csv` |
| **Target Table** | `<target_table>` |
| **SQL Dialect** | DuckDB ANSI SQL |
| **Run Parameter** | `:run_date` (`DATE`, format `YYYY-MM-DD`) |
| **Owner** | `<human owner>` |

## 2. Schema & Column Mapping

| Target Column | Source Column | Data Type | Role | Transformation / Expression | Nullable |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `<entity>_sk` | *(derived)* | `VARCHAR` | Surrogate Key (PK) | `MD5(<bk> \|\| '\|' \|\| CAST(effective_from AS VARCHAR))` | NO |
| `<business_key>` | `<src_bk>` | `VARCHAR` | Business Key | `<e.g., TRIM + UPPER>` | NO |
| `<scd2_col_1>` | `<src_col_1>` | `<TYPE>` | SCD2 Tracked | `<e.g., TRIM>` | YES / NO |
| `<scd1_col_1>` | `<src_col_1>` | `<TYPE>` | SCD1 In-Place | `<e.g., TRIM>` | YES / NO |
| `<soft_delete_col>` | `<src_flag>` | `BOOLEAN` | Soft Delete *(optional)* | `CAST(<src_flag> AS BOOLEAN)` | NO |
| `scd2_hash` | *(derived)* | `VARCHAR` | Hash Diff | `MD5(COALESCE(CAST(col AS VARCHAR), '__NULL__') \|\| '\|' \|\| ...)` over SCD2 tracked columns only | NO |
| `effective_from` | `batch_date` | `DATE` | Technical / Metadata | `CAST(batch_date AS DATE)` | NO |
| `effective_to` | *(derived)* | `DATE` | Technical / Metadata | `DATE '9999-12-31'` if active; `CAST(:run_date AS DATE) - INTERVAL 1 DAY` when closed | NO |
| `is_current` | *(derived)* | `BOOLEAN` | Technical / Metadata | `TRUE` for active row; `FALSE` when expired | NO |
| `source_updated_at` | `updated_at` | `TIMESTAMP` | Technical / Metadata | `CAST(updated_at AS TIMESTAMP)` | NO |
| `dw_loaded_at` | *(system)* | `TIMESTAMP` | Technical / Metadata | `CURRENT_TIMESTAMP` | NO |

## 3. Deduplication & Staging Rules

1. **Batch Filter**: Select rows where `CAST(batch_date AS DATE) = CAST(:run_date AS DATE)`.
2. **Deduplication**: Partition by standardized `<business_key>`, order by `updated_at DESC`, keep `ROW_NUMBER() = 1`.
3. **Data Quality (DQ) Rejection Rules**:
   - Reject rows where `<business_key>` is `NULL` or blank after `TRIM`.
   - `<Add domain-specific DQ predicates here>`
4. **Standardization Order**: Cleanse and cast columns **before** computing `scd2_hash` and `<entity>_sk`.

## 4. SCD Type 2 State Transition Rules

| Scenario | Match Condition | Action on Existing Active Row | Action on Incoming Row |
| :--- | :--- | :--- | :--- |
| **New Entity** | No active row for `<bk>` (and not soft-deleted) | None | `INSERT` new row (`effective_from = :run_date`, `effective_to = 9999-12-31`, `is_current = TRUE`) |
| **Unchanged** | Active row exists; `scd2_hash` matches; SCD1 cols match | No-op | No-op |
| **SCD1-Only Change** | Active row exists; `scd2_hash` matches; any SCD1 col differs | `UPDATE` SCD1 column(s) in place (keep `<entity>_sk`, `effective_from`, `effective_to`, `is_current`) | No insert |
| **SCD2 Change** | Active row exists (`effective_from < :run_date`); `scd2_hash` differs | `UPDATE`: `effective_to = :run_date - INTERVAL 1 DAY`, `is_current = FALSE` | `INSERT` new version (`effective_from = :run_date`, `effective_to = 9999-12-31`, `is_current = TRUE`) |
| **Soft Delete** *(if applicable)* | Active row exists; incoming `is_deleted = TRUE` | `UPDATE`: `effective_to = :run_date - INTERVAL 1 DAY`, `is_current = FALSE`, `is_deleted = TRUE` | Do **NOT** insert a new active row |
| **Status Change** *(if applicable)* | `status` is SCD2 tracked; value changes | Normal SCD2 expire | Normal SCD2 insert with new `status` as `is_current = TRUE` |
| **Absent from Batch** | Active row exists; `<bk>` not present in `:run_date` batch | Untouched (remains `is_current = TRUE`) | None |
| **Idempotent Re-run** | Same `:run_date` executed again | No-op (guarded by `effective_from < :run_date` and state match) | No-op (guarded by `NOT EXISTS` on `<entity>_sk`) |

## 5. Generated Deliverables Required

1. `sql/ddl/<nn>_create_<target_table>.sql`
2. `sql/pipelines/<nn>_load_<target_table>.sql`
3. `sql/tests/<nn>_test_<target_table>.sql`

## 6. Acceptance Criteria

- **After `<batch_date_1>`**: `Total = <n>`, `Active = <n>`, `Expired = 0`.
- **After `<batch_date_2>`**: `Total = <n>`, `Active = <n>`, `Expired = <n>` — detail expected outcome per key.
- **After re-running `<batch_date_2>`**: Idempotent (`Total = <n>`, `Active = <n>`, `Expired = <n>`).
- **Test Assertions**: Every query in `sql/tests/<nn>_test_<target_table>.sql` returns **0 rows**.
