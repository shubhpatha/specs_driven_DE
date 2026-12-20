# Architecture — SCD Type 2 SQL POC (Specs-Driven Development)

This document captures the high-level data flow and core architectural decisions behind the DuckDB ANSI SQL SCD Type 2 pipelines in this repository.

## 1. Data Flow Diagram

```text
+-------------------------------------------------------------------------+
|                    SPECS-DRIVEN GOVERNANCE LAYER                        |
|  specs/*.spec.md  --->  AGENTS.md + .agents/rules/* + .agents/skills/*  |
|  (Human-owned)          (Generate, Audit, Verify SQL Deliverables)      |
+------------------------------------+------------------------------------+
                                     |
                                     v
+----------------------+    +-------------------------+    +--------------------+
|   data/raw/*.csv     |    |    Staging Temp Table   |    |  Target Dimension  |
|   (Immutable Source) |    |   (Batch = :run_date)   |    |   (DuckDB Table)   |
+----------------------+    +-------------------------+    +--------------------+
| customers.csv        |    | 1. Filter by batch_date |    | dim_customer       |
| products.csv         |--->| 2. DQ Rejection Checks  |--->| dim_product        |
|                      |    | 3. Dedupe (latest ts)   |    |                    |
+----------------------+    | 4. Standardize strings  |    | Atomic TXN:        |
                            | 5. Compute scd2_hash    |    |  - Expire changed  |
                            | 6. Compute entity_sk    |    |  - Soft-delete     |
                            +-------------------------+    |  - SCD1 in-place   |
                                                           |  - Insert new/v2   |
                                                           +---------+----------+
                                                                     |
                                                                     v
                                                           +--------------------+
                                                           | sql/tests/*.sql    |
                                                           | 0-Row-Failure QA   |
                                                           | Assertions         |
                                                           +--------------------+
```

## 2. Key Design Decisions

### 2.1 Hash Diffing (`scd2_hash`)
- **Why**: Comparing a single fixed-width MD5 digest replaces brittle multi-column `OR` chains (`a <> b OR (a IS NULL AND b IS NOT NULL) OR ...`), scales cleanly as tracked attributes grow, and guarantees consistent diff behavior.
- **How**: Every SCD2-tracked column is standardized first (`TRIM`, `UPPER`/`LOWER`, typed `CAST`), null-guarded with a dedicated sentinel (`'__NULL__'`), concatenated with a pipe (`|`) delimiter, and hashed with `MD5(...)`.
- **Boundary**: SCD1 in-place columns and technical metadata are intentionally **excluded** from `scd2_hash` so cosmetic or non-historical updates never trigger spurious version rows.

### 2.2 Deterministic Surrogate Keys (`<entity>_sk`)
- **Formula**: `MD5(<business_key> || '|' || CAST(effective_from AS VARCHAR))`
- **Why**: Unlike auto-incrementing sequences or random UUIDs, a deterministic key computed from the standardized business key and batch `effective_from` date is:
  - **Idempotent**: Re-running the same `:run_date` generates the exact same primary key, making duplicate-insert protection trivial (`PRIMARY KEY` + `NOT EXISTS`).
  - **Reproducible**: Rebuildable from raw history in any environment without managing sequence state.
  - **Portable**: Works identically across DuckDB, Snowflake, BigQuery, Databricks, and Postgres.
- **Trade-off**: Assumes at most one version per business key per `effective_from` day (enforced by staging deduplication keeping the latest `updated_at`).

### 2.3 Date Intervals (Closed-Open vs. Inclusive `effective_to`)
- **Conceptual Model**: SCD Type 2 timelines partition each business key's history into contiguous, non-overlapping periods—commonly reasoned about as **closed-open intervals** `[start_date, next_start_date)` so every calendar point maps to at most one row with zero gaps or overlaps.
- **Physical Storage Convention in This POC**: To support simple human-readable SQL and `BETWEEN` joins, this POC stores an **inclusive** `effective_to` date computed as `:run_date - INTERVAL 1 DAY` when closing a previous active row, and the open-ended sentinel `DATE '9999-12-31'` for active rows:
  - Example (`C001` changed on `2026-12-02`):
    - `v1`: `effective_from = 2026-12-01`, `effective_to = 2026-12-01`, `is_current = FALSE`
    - `v2`: `effective_from = 2026-12-02`, `effective_to = 9999-12-31`, `is_current = TRUE`
  - **Point-in-time queries**:
    - Using stored inclusive bounds: `WHERE :as_of_date BETWEEN effective_from AND effective_to`
    - Equivalent half-open (closed-open) interpretation: `WHERE :as_of_date >= effective_from AND :as_of_date < effective_to + INTERVAL 1 DAY`
  - **Non-overlap rule**: For consecutive versions `v(n)` and `v(n+1)`, `v(n).effective_to < v(n+1).effective_from` (specifically `v(n).effective_to = v(n+1).effective_from - INTERVAL 1 DAY`), guaranteeing zero overlap for any `DATE` value.

### 2.4 Soft-Delete vs. Lifecycle Status Change
- **Soft Delete (`dim_customer.is_deleted`)**: Represents removal from the source system. The active row is expired (`effective_to = :run_date - INTERVAL 1 DAY`, `is_current = FALSE`, `is_deleted = TRUE`), and **no** new active row is inserted.
- **Status Change (`dim_product.status`)**: Represents an attribute transition (`ACTIVE -> DISCONTINUED`) for an entity that remains cataloged. It follows a standard SCD2 transition: the prior row expires and the new `DISCONTINUED` row becomes `is_current = TRUE`.

### 2.5 Atomic Execution & Idempotency
- Every load script executes inside a single `BEGIN TRANSACTION; ... COMMIT;` block so downstream readers never observe half-transitioned state (e.g., an expired row without its replacement).
- Guarding expirations with `effective_from < :run_date` and inserts with `NOT EXISTS` on `<entity>_sk` guarantees safe, repeatable backfills and retries for the same `:run_date`.
