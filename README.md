# Specs-Driven Development (SDD) — SCD Type 2 SQL POC

A blank-slate POC workspace demonstrating **Specs-Driven Development (SDD)** for building, auditing, and verifying **Slowly Changing Dimension (SCD) Type 2** pipelines in **DuckDB ANSI SQL** using Antigravity.

## Repository Layout

```text
.
├── AGENTS.md                           # Project constitution & 5-step SDD lifecycle
├── README.md                           # This quickstart guide
├── .agents/
│   ├── rules/
│   │   ├── scd2-invariants.md          # Always-on SCD2 data engineering invariants
│   │   └── sql-standards.md            # Model-decision DuckDB ANSI SQL standards
│   └── skills/
│       ├── generate-pipeline.md        # Spec-to-SQL generation workflow
│       └── audit-pipeline.md           # Independent QA audit checklist
├── docs/
│   ├── ARCHITECTURE.md                 # Data-flow diagram & design rationale
│   └── SPEC_TEMPLATE.md                # Reusable 6-section specification template
├── specs/                              # Human-owned single source of truth
│   ├── dim_customer.spec.md
│   └── dim_product.spec.md
├── data/
│   └── raw/                            # Immutable sample source CSV snapshots
│       ├── customers.csv
│       └── products.csv
└── sql/                                # Agent-generated deliverables (empty initially)
    ├── ddl/.gitkeep
    ├── pipelines/.gitkeep
    └── tests/.gitkeep
```

## Quickstart Guide

### 1. Verify Antigravity Rules & Constitution Are Loaded
Before generating any SQL, confirm the workspace governance is active:
- Open a chat in this workspace and verify Antigravity recognizes `AGENTS.md` and `.agents/rules/scd2-invariants.md` (`trigger: always_on`), plus `.agents/rules/sql-standards.md` (`trigger: model_decision`).
- Ask a quick sanity check, for example:
  > *"Summarize the active SCD2 invariants and directory ownership rules in this workspace."*
- Confirm it cites the 6 SCD2 invariants and states that `specs/` is human-owned, `data/raw/` is immutable, and no SQL is generated without an approved spec.

### 2. Invoke `/plan` to Generate & Test the Pipelines
Run the spec-to-SQL workflow using `/plan` so the agent inspects the specs and validates CSV headers before writing code:

```text
/plan Generate, audit, and verify the SCD2 SQL pipelines for specs/dim_customer.spec.md and specs/dim_product.spec.md following .agents/skills/generate-pipeline.md and .agents/skills/audit-pipeline.md. Run batches 2026-12-01, 2026-12-02, and re-run 2026-12-02 in DuckDB to prove idempotency and acceptance criteria.
```

### 3. Expected Lifecycle & Verification
1. **Read Spec** — Parses `specs/dim_customer.spec.md` and `specs/dim_product.spec.md`.
2. **Plan First** — Validates CSV headers in `data/raw/` against each spec and presents the file generation plan for review.
3. **Generate** — Creates:
   - `sql/ddl/01_create_dim_customer.sql`, `sql/pipelines/01_load_dim_customer.sql`, `sql/tests/01_test_dim_customer.sql`
   - `sql/ddl/02_create_dim_product.sql`, `sql/pipelines/02_load_dim_product.sql`, `sql/tests/02_test_dim_product.sql`
4. **Audit** — Produces a Pass/Fail table using `.agents/skills/audit-pipeline.md`.
5. **Verify** — Executes DDL, day-1 batch (`2026-12-01`), day-2 batch (`2026-12-02`), day-2 idempotent replay (`2026-12-02`), and confirms all 0-row-failure test assertions pass.

### 4. Expected Acceptance Counts

| Dimension | After `2026-12-01` | After `2026-12-02` | Re-run `2026-12-02` (Idempotent) |
| :--- | :--- | :--- | :--- |
| `dim_customer` | Total=5, Active=5, Expired=0 | Total=7, Active=5, Expired=2 | Total=7, Active=5, Expired=2 |
| `dim_product` | Total=5, Active=5, Expired=0 | Total=8, Active=6, Expired=2 | Total=8, Active=6, Expired=2 |

### 5. Adding a New Dimension
1. Copy `docs/SPEC_TEMPLATE.md` to `specs/dim_<name>.spec.md`.
2. Fill in all 6 sections and place immutable sample data in `data/raw/<source>.csv`.
3. Use `/plan` with `.agents/skills/generate-pipeline.md` to produce, audit, and verify the SQL deliverables.
