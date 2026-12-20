# AGENTS.md — Specs-Driven Development (SDD) Project Constitution

This repository implements a **Specs-Driven Development (SDD)** Proof of Concept for Slowly Changing Dimension (SCD) Type 2 pipelines in DuckDB ANSI SQL.

## 1. Core Mandate

- **`specs/` is the single source of truth.** Every table definition, column mapping, transformation, hash formula, data quality rule, and acceptance criterion originates from an approved specification file in `specs/*.spec.md`.
- **No spec, no SQL.** Agents **MUST NOT** generate, edit, or execute SQL code under `sql/` unless a corresponding specification file exists in `specs/` and is marked approved (or explicitly requested for implementation from an existing spec).
- If a spec is ambiguous, incomplete, or conflicts with source CSV headers in `data/raw/`, **stop and ask the human owner** to update the spec before writing code. Never silently invent columns, types, defaults, or business rules.

## 2. Directory Ownership

| Path | Owner | Policy |
| :--- | :--- | :--- |
| `specs/` | **Human-owned** | Authoritative pipeline contracts. Agents may read specs and propose edits, but must never silently alter approved business rules. |
| `data/raw/` | **Immutable** | Raw source CSV snapshots. Agents must **never** modify, overwrite, delete, or append to files in `data/raw/`. |
| `sql/` | **Agent-generated** | Generated DDL (`sql/ddl/`), load pipelines (`sql/pipelines/`), and assertion tests (`sql/tests/`). Always traceable to a spec. |
| `.agents/rules/` | Governance | Always-on and model-decision engineering invariants enforced during generation and review. |
| `.agents/skills/` | Workflows | Reusable step-by-step agent playbooks (`generate-pipeline.md`, `audit-pipeline.md`). |
| `docs/` | Reference | Architecture rationale (`ARCHITECTURE.md`) and blank authoring template (`SPEC_TEMPLATE.md`). |

## 3. The 5-Step SDD Lifecycle

Every pipeline must follow this sequence strictly:

1. **Read Spec** — Parse the target `specs/<entity>.spec.md` end-to-end and load applicable rules from `.agents/rules/`.
2. **Plan First** — Validate source CSV headers against the spec, outline exact deliverables and SCD2 state transitions, and confirm no ambiguities exist before generating SQL (use `/plan`).
3. **Generate** — Follow `.agents/skills/generate-pipeline.md` to produce DDL, atomic SCD2 load SQL, and 0-row-failure SQL test assertions in `sql/`.
4. **Audit** — Follow `.agents/skills/audit-pipeline.md` to independently verify schema parity, hash completeness, date arithmetic, idempotency, and soft-delete vs. status-change semantics.
5. **Verify** — Execute DDL, sequential batch loads (`2026-12-01`, `2026-12-02`), idempotent replay (`2026-12-02`), and all SQL test assertions in DuckDB. Report exact row counts against the spec's Acceptance Criteria.

## 4. Non-Negotiable Constraints

- Default SQL dialect: **DuckDB ANSI SQL**, parameterized by `:run_date`.
- Always enforce `.agents/rules/scd2-invariants.md` (`trigger: always_on`).
- Apply `.agents/rules/sql-standards.md` whenever generating or reviewing SQL.
- Never bypass failing assertions or alter `data/raw/` to make tests pass.
