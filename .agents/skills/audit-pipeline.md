# Skill: Audit SCD2 Pipeline

Use this skill to perform an independent QA audit on generated SQL deliverables against the governing specification (`specs/<entity>.spec.md`), `.agents/rules/scd2-invariants.md`, and `.agents/rules/sql-standards.md`.

## Audit Checklist

Evaluate every item objectively as **PASS**, **FAIL**, or **WARN** with exact file/line evidence. Do not rubber-stamp checks.

### 1. Schema Parity & SQL Standards
- [ ] Every column in `specs/<entity>.spec.md` appears in `sql/ddl/` with the exact name and data type.
- [ ] No extra undocumented columns exist in DDL or load SQL.
- [ ] `CREATE TABLE IF NOT EXISTS` and `PRIMARY KEY (<entity>_sk)` are present.
- [ ] Traceability header comment exists in DDL, load SQL, and test SQL.
- [ ] No `SELECT *` appears anywhere in any generated SQL file.
- [ ] Keywords are `UPPERCASE`, identifiers are `snake_case`, and logic uses modular CTEs.

### 2. Hash Completeness & Null Safety
- [ ] `scd2_hash` includes **every** SCD2-tracked column from the spec in exact order.
- [ ] `scd2_hash` excludes SCD1 columns and technical/metadata columns.
- [ ] Every column inside `scd2_hash` uses `COALESCE(CAST(col AS VARCHAR), '__NULL__')` and pipe (`|`) delimiting.
- [ ] Cleansing/standardization (`TRIM`, `UPPER`, `LOWER`) is applied **before** computing `scd2_hash` and `<entity>_sk`.

### 3. Date Arithmetic & Window Integrity
- [ ] Active rows receive `effective_from = CAST(:run_date AS DATE)` and `effective_to = DATE '9999-12-31'`.
- [ ] Expired rows receive `effective_to = CAST(:run_date AS DATE) - INTERVAL 1 DAY` and `is_current = FALSE`.
- [ ] No rule can produce `effective_from > effective_to` or overlapping windows `[effective_from, effective_to]`.
- [ ] `effective_from < CAST(:run_date AS DATE)` guards prevent an expired row from being overwritten on the same `:run_date` re-run.

### 4. Transaction Atomicity & Idempotency Proof
- [ ] Load SQL wraps all mutations inside `BEGIN TRANSACTION;` and `COMMIT;`.
- [ ] Surrogate key `<entity>_sk` is deterministic (`MD5(<bk> || '|' || CAST(effective_from AS VARCHAR))`).
- [ ] Re-running `:run_date` produces 0 new rows, 0 extra expirations, and unchanged state (trace mentally AND verify via test execution when DuckDB is available):
  - Trace `C001`/`P101` (changed key on day 2) on replay of day 2.
  - Trace `C002`/`P102` (SCD1-only change on day 2) on replay of day 2.
  - Trace `C004` (soft delete on day 2) / `P103` (status change on day 2) on replay of day 2.
  - Trace `C006`/`P106` (new key on day 2) on replay of day 2.

### 5. Soft-Delete vs. Status-Change Behavior
- [ ] For specs with a soft-delete column (e.g., `dim_customer.is_deleted`), `TRUE` expires the active row, sets `is_deleted = TRUE` and `is_current = FALSE`, and does **NOT** insert a new active row.
- [ ] For specs where `status` is an SCD2-tracked column (e.g., `dim_product.status`), changing `ACTIVE -> DISCONTINUED` expires the old row and inserts a new active row (`is_current = TRUE`) carrying `status = 'DISCONTINUED'`.
- [ ] SCD1-only updates never change `effective_from`, `<entity>_sk`, or create a second row.

### 6. DQ & Test Assertion Coverage
- [ ] Every staging filter, deduplication rule, and DQ rejection rule in the spec is enforced in `sql/pipelines/`.
- [ ] Every assertion in `sql/tests/` follows the 0-row-failure contract (0 rows returned = PASS).
- [ ] Read-only test files contain no DDL or DML mutations against target dimensions.

## Required Output Format

Always return the audit summary as a Markdown Pass/Fail table followed by any blocking findings and remediation steps:

| # | Check Category | Requirement | Status | Evidence / Notes |
| :--- | :--- | :--- | :--- | :--- |
| 1 | Schema Parity | DDL matches spec columns/types/PK | PASS / FAIL | `<file>:<line>` |
| 2 | SQL Standards | Traceability header, no `SELECT *`, CTEs, casing | PASS / FAIL | ... |
| 3 | Hash Integrity | Null-safe deterministic `scd2_hash` over SCD2 cols only | PASS / FAIL | ... |
| 4 | Date Arithmetic | Closed-window math, `9999-12-31` sentinel, no overlap | PASS / FAIL | ... |
| 5 | Atomicity | Single `BEGIN TRANSACTION` / `COMMIT` block | PASS / FAIL | ... |
| 6 | Idempotency | Replay proof for new, SCD1, SCD2, soft-delete/status | PASS / FAIL | ... |
| 7 | Soft Delete / Status | Exact spec semantics enforced | PASS / FAIL | ... |
| 8 | DQ & Tests | Rejection rules enforced; 0-row-failure assertions | PASS / FAIL | ... |

**Overall Verdict**: `PASS` (0 FAILs) or `FAIL` (list required fixes before proceeding to Verify).
