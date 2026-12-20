---
trigger: always_on
description: Enforces non-negotiable SCD Type 2 data engineering invariants across all specs, SQL pipelines, audits, and tests.
---

# SCD Type 2 Invariants

Every SCD Type 2 pipeline designed, generated, audited, or modified in this repository **MUST** satisfy all six invariants below:

## 1. Single Active Version per Business Key
- For any business key `<bk>`, there must be **at most one** row with `is_current = TRUE`.
- Normal active entities have exactly one row with `is_current = TRUE` and `effective_to = DATE '9999-12-31'`.
- Soft-deleted entities have **zero** rows with `is_current = TRUE`; their final historical row is expired (`is_current = FALSE`, `is_deleted = TRUE`).

## 2. Non-Overlapping Effective Date Windows
- For any business key `<bk>`, historical and current version windows `[effective_from, effective_to]` must **never overlap** and must satisfy `effective_from <= effective_to`.
- When an active row with `effective_from < :run_date` is expired on `:run_date`, its closing date is set to `effective_to = :run_date - INTERVAL 1 DAY`, and any successor version starts at `effective_from = :run_date`.
- Every row with `is_current = TRUE` must carry `effective_to = DATE '9999-12-31'`, and every row with `is_current = FALSE` must carry `effective_to < DATE '9999-12-31'`.

## 3. Null-Safe Deterministic `scd2_hash`
- `scd2_hash` must be computed deterministically over **all and only** the SCD2-tracked columns listed in the spec, in the exact order specified.
- Every tracked column must be explicitly cast and null-guarded with a sentinel before concatenation:
  ```sql
  MD5(
      COALESCE(CAST(col_1 AS VARCHAR), '__NULL__') || '|' ||
      COALESCE(CAST(col_2 AS VARCHAR), '__NULL__')
  )
  ```
- Never include SCD1 columns, business keys (unless required by spec—default is tracked attributes only), or metadata columns (`dw_loaded_at`, `source_updated_at`, `effective_from`, `effective_to`, `is_current`) inside `scd2_hash`.
- Changes to NULL vs. non-NULL (e.g., `NULL -> 'Pune'`) must always produce a different hash.

## 4. Strict SCD1 vs. SCD2 Separation
- **SCD2-tracked column change**: expires the previous active version and inserts a new active version with `effective_from = :run_date`.
- **SCD1 in-place column change only** (matching `scd2_hash`): updates the existing active row **in place** without expiring it, without changing `effective_from` or `<entity>_sk`, and without inserting a new version.
- **Mixed SCD1 + SCD2 change**: treated as an SCD2 transition; the new version carries both the new SCD2 values and the new SCD1 values, while the expired version retains its original historical values.
- **Soft-delete vs. status-change**: follow the spec explicitly. Soft-delete (`is_deleted = TRUE`) expires the active row and inserts **no** new active row; a lifecycle status change (e.g., `ACTIVE -> DISCONTINUED`) is a normal SCD2 transition where the new row becomes `is_current = TRUE`.

## 5. Atomic Transactions
- Every load pipeline that mutates a target dimension table (expire / soft-delete updates, SCD1 in-place updates, and new-version inserts) **MUST** execute inside a single explicit transaction:
  ```sql
  BEGIN TRANSACTION;
  -- 1. Staging / temp table build & DQ checks
  -- 2. SCD2 expire & soft-delete UPDATE
  -- 3. SCD1 in-place UPDATE
  -- 4. New & versioned row INSERT
  COMMIT;
  ```
- Partial commits that leave a business key with zero active rows (when not soft-deleted) or two active rows are forbidden.

## 6. Idempotent Re-Runs
- Re-running a pipeline for the same `:run_date` against the already-loaded target table **MUST** leave row counts, surrogate keys, `effective_from`, `effective_to`, `is_current`, `is_deleted`, and `scd2_hash` unchanged.
- Guard every expire/update/insert against already-applied `:run_date` state (for example: only expire rows where `effective_from < :run_date`, and guard inserts with `NOT EXISTS` on deterministic surrogate key `<entity>_sk`).
- Never depend on non-deterministic values (`RANDOM()`, `UUID()`, row order without tie-breaker) for surrogate keys or hash comparisons.
