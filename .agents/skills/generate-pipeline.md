# Skill: Generate SCD2 Pipeline from Spec

Use this skill to generate all SQL deliverables for a single approved specification in `specs/<entity>.spec.md`.

## Prerequisites
- An approved spec exists at `specs/<entity>.spec.md`.
- `.agents/rules/scd2-invariants.md` and `.agents/rules/sql-standards.md` are loaded.
- Source CSV referenced in the spec exists under `data/raw/` (read-only).

## Step-by-Step Procedure

### Step 1: Parse the Specification
Read `specs/<entity>.spec.md` and extract:
1. Metadata (`pipeline_id`, source path, target table name, parameter `:run_date`).
2. Business key, surrogate key formula, SCD2-tracked columns, SCD1 in-place columns, soft-delete column (if any), and technical/metadata columns.
3. Exact type conversions and cleansing rules (`TRIM`, `UPPER`, `LOWER`, `CAST`).
4. Staging filter, deduplication key/ordering, and DQ rejection predicates.
5. State transition matrix (new key, unchanged, SCD1-only, SCD2 change, mixed SCD1+SCD2, soft delete / status change).
6. Required deliverable file paths and Acceptance Criteria.

### Step 2: Validate Source CSV Headers Against the Spec
- Read the header row of the source CSV listed in the spec (do **not** modify the CSV).
- Confirm every source column referenced in the spec exists in the CSV header with the expected spelling and casing.
- Inspect sample data values only to confirm formats (e.g., ISO-8601 timestamps, `YYYY-MM-DD` dates, boolean representations, decimal precision).
- If any column is missing or mismatches the spec, **STOP** and report the discrepancy to the user before generating SQL.

### Step 3: Generate DDL (`sql/ddl/<nn>_create_<target>.sql`)
- Add the traceability header comment.
- Write `CREATE TABLE IF NOT EXISTS <target>` with explicit column types, `NOT NULL` constraints matching the spec, and `PRIMARY KEY (<entity>_sk)`.
- Include every business key, SCD2 column, SCD1 column, soft-delete column (if present in spec), and technical/metadata column.

### Step 4: Generate Atomic SCD2 Load Pipeline (`sql/pipelines/<nn>_load_<target>.sql`)
- Add the traceability header comment.
- Wrap all target mutations in `BEGIN TRANSACTION;` ... `COMMIT;`.
- Build a `TEMP` staging table using modular CTEs (no `SELECT *`):
  1. Read CSV via DuckDB `read_csv_auto` (or documented source table/CSV path) with explicit column casting.
  2. Filter `batch_date = CAST(:run_date AS DATE)`.
  3. Apply DQ rejection filters from the spec (explicit `WHERE` clauses).
  4. Deduplicate per business key keeping latest `updated_at`.
  5. Apply cleansing/standardization (`TRIM`, `UPPER`, `LOWER`).
  6. Compute deterministic null-safe `scd2_hash` over **only** the SCD2-tracked columns in spec order.
  7. Compute deterministic `<entity>_sk = MD5(<bk> || '|' || CAST(CAST(:run_date AS DATE) AS VARCHAR))`.
- Execute target mutations in safe order:
  1. **Expire changed / soft-deleted active rows**: `UPDATE <target>` setting `effective_to = CAST(:run_date AS DATE) - INTERVAL 1 DAY`, `is_current = FALSE` (and `is_deleted = TRUE` for soft deletes) where `is_current = TRUE` AND `effective_from < CAST(:run_date AS DATE)` AND (SCD2 hash differs OR soft-deleted).
  2. **SCD1 in-place update**: `UPDATE <target>` setting only SCD1 columns (and `source_updated_at` / `dw_loaded_at` as appropriate per spec) where `is_current = TRUE`, `scd2_hash` matches, entity is not soft-deleted, and any SCD1 column differs (`IS DISTINCT FROM`).
  3. **Insert new keys & new SCD2 versions**: `INSERT INTO <target>` with explicit column list for non-soft-deleted staged rows where no active row with matching `scd2_hash` exists **and** `NOT EXISTS` a row with the same `<entity>_sk` (ensuring idempotent re-runs on the same `:run_date`).
- Double-check soft-delete handling: a soft-deleted row **never** triggers an `INSERT` of a new active row.
- Double-check status-change handling: when status is an SCD2-tracked column (e.g., `dim_product`), `ACTIVE -> DISCONTINUED` triggers both expire of v1 and insert of v2 with `is_current = TRUE`.

### Step 5: Generate SQL Test Assertions (`sql/tests/<nn>_test_<target>.sql`)
- Add the traceability header comment.
- Write read-only **0-row-failure SQL assertions** covering:
  - Surrogate key uniqueness and `NOT NULL` integrity
  - Single active version per business key (`COUNT(*) FILTER (WHERE is_current) <= 1`)
  - Non-overlapping effective date windows per business key
  - Date/flag consistency (`is_current = TRUE` iff `effective_to = DATE '9999-12-31'`)
  - `scd2_hash` recomputation parity check against stored SCD2 column values
  - Spec-specific behavioral checks (SCD1 in-place, SCD2 versioning, soft delete vs. status change, DQ rules)
  - Acceptance criteria row count checks (parameterized or clearly sectioned per batch milestone)

### Step 6: Hand Off to Audit
- Invoke `.agents/skills/audit-pipeline.md` to independently audit all three generated SQL files against the spec and invariants before declaring completion.
