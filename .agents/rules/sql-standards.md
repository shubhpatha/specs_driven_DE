---
trigger: model_decision
description: Apply when generating, editing, reviewing, or auditing SQL DDL, SCD2 load pipelines, or SQL test assertion files.
---

# SQL Standards (DuckDB ANSI SQL)

Follow these standards for every `.sql` file generated under `sql/`.

## 1. Dialect & Parameterization
- Target **DuckDB ANSI SQL** exclusively.
- Parameterize batch processing with `:run_date` (treated as `DATE`, e.g., `CAST(:run_date AS DATE)`).
- Keep date arithmetic explicit and portable in DuckDB (e.g., `CAST(:run_date AS DATE) - INTERVAL 1 DAY`, `DATE '9999-12-31'`).

## 2. Naming & Formatting
- **SQL keywords**: `UPPERCASE` (`SELECT`, `FROM`, `WHERE`, `JOIN`, `CASE`, `WHEN`, `THEN`, `ELSE`, `END`, `COALESCE`, `CAST`, `BEGIN TRANSACTION`, `COMMIT`).
- **Identifiers** (tables, CTEs, columns, aliases): lowercase `snake_case`.
- Use consistent 4-space indentation and trailing commas avoided (use clean trailing commas after column lines consistently—one column per line).

## 3. Traceability Header Comment
Every generated SQL file must start with a structured header comment block linking it back to its spec:

```sql
-- ============================================================================
-- Pipeline ID : <pipeline_id>
-- Spec File   : specs/<entity>.spec.md
-- Deliverable : <sql/path/to/file.sql>
-- Dialect     : DuckDB ANSI SQL
-- Description : <one-line purpose>
-- ============================================================================
```

## 4. DDL Standards (`sql/ddl/`)
- Use `CREATE TABLE IF NOT EXISTS <target_table> (...)`.
- Declare explicit column data types matching the spec exactly (`VARCHAR`, `DECIMAL(12,2)`, `CHAR(3)`, `BOOLEAN`, `DATE`, `TIMESTAMP`).
- Define an explicit `PRIMARY KEY` on the deterministic surrogate key (`<entity>_sk`).
- Apply `NOT NULL` constraints on surrogate keys, business keys, `scd2_hash`, `effective_from`, `effective_to`, `is_current`, and audit timestamps where applicable.

## 5. Query & Pipeline Structure (`sql/pipelines/`)
- **No `SELECT *`** anywhere in production SQL or tests. Always list columns explicitly.
- Structure complex logic using **modular CTEs** with clear, single-purpose names (e.g., `raw_source`, `filtered_batch`, `dq_validated`, `deduplicated`, `standardized`, `hashed`, `classified_changes`).
- Deduplicate using deterministic window functions (`ROW_NUMBER() OVER (PARTITION BY <bk> ORDER BY updated_at DESC, ... ) = 1`).
- Wrap all DML statements in `BEGIN TRANSACTION;` and `COMMIT;`.
- Document any temporary staging tables cleanly (`CREATE OR REPLACE TEMP TABLE ...`) and drop or isolate them so re-runs are safe.

## 6. Test Assertion Standards (`sql/tests/`)
- Every test must be written as a **0-row-failure SQL assertion**: a query that returns **0 rows on PASS** and returns offending rows (with a descriptive `test_name` column) on **FAIL**.
- Include assertions covering:
  1. Row count totals, active counts, and expired counts for the target batch state.
  2. Uniqueness of the surrogate key (`<entity>_sk`).
  3. At most one active row (`is_current = TRUE`) per business key.
  4. Zero overlapping `[effective_from, effective_to]` date windows per business key.
  5. Active/expired sentinel consistency (`is_current = TRUE` iff `effective_to = DATE '9999-12-31'`).
  6. Entity-specific SCD1 in-place, SCD2 versioning, soft-delete, or status-change checks from the spec.
  7. Null-safety / `NOT NULL` and `scd2_hash` recomputation parity checks.
- Do not mix destructive DML into test files; tests must be read-only against dimension tables.
