#!/usr/bin/env python3
"""
Enterprise GCP Dataform & BigQuery — Specs-Driven Development Compiler
Compiles per-table BA/Modeler Excel STTM workbooks (`specs_input/<layer>/*_spec.xlsx`)
into deterministic Markdown specifications (`specs/<layer>/<target_table>.spec.md`).

Compatible with: Enterprise_GCP_Dataform_STTM_Template.xlsx (5-Tab Enterprise Schema)

Usage:
  python scripts/compile_specs.py                                  # Compile all READY workbooks
  python scripts/compile_specs.py --layer silver                   # Compile READY silver workbooks
  python scripts/compile_specs.py --layer silver --table silver_dim_customer
  python scripts/compile_specs.py --table silver_dim_customer --force
  python scripts/compile_specs.py --check                          # GitHub Actions CI drift gate
"""

from __future__ import annotations

import argparse
import difflib
import re
import sys
from pathlib import Path
from typing import Any

import openpyxl

# ------------------------------------------------------------------------------
# Constants & Controlled Vocabularies (Aligned with Ref_Dropdowns)
# ------------------------------------------------------------------------------
REQUIRED_SHEETS = [
    "01_Pipeline_Info",
    "02_Column_Mappings",
    "03_Joins_and_Transformations",
    "04_DQ_and_Assertions",
    "05_Test_Scenarios",
]

REQUIRED_HEADERS = {
    "02_Column_Mappings": [
        "col_order", "source_alias", "source_column", "target_column",
        "bq_data_type", "nullable", "column_role", "transform_type",
        "bq_sql_expression", "policy_tag_pii", "column_description",
    ],
    "03_Joins_and_Transformations": [
        "step_order", "step_category", "step_name", "upstream_ref_table",
        "join_type", "sql_logic_or_condition", "notes",
    ],
    "04_DQ_and_Assertions": [
        "assertion_id", "assertion_type", "severity",
        "sql_predicate_or_columns", "notes",
    ],
    "05_Test_Scenarios": [
        "scenario_step", "run_date", "input_condition",
        "expected_total_rows", "expected_active_rows",
        "expected_expired_rows", "specific_assertions",
    ],
}

MANDATORY_INFO_FIELDS = [
    "pipeline_id",
    "layer",
    "domain",
    "target_dataset",
    "target_table",
    "spec_version",
    "status",
    "materialization_type",
    "source_refs",
    "business_keys",
    "batch_date_col",
    "watermark_col",
    "partition_by",
    "cluster_by",
    "require_partition_filter",
    "delete_strategy",
    "tags",
]

VALID_LAYERS = {"BRONZE", "SILVER", "GOLD"}
VALID_STATUSES = {"DRAFT", "READY", "APPROVED", "DEPRECATED"}
VALID_MATERIALIZATIONS = {
    "INCREMENTAL_APPEND",
    "SCD2_MERGE",
    "SCD1_MERGE",
    "INCREMENTAL_MERGE",
    "GOLD_AGG_INCREMENTAL",
    "TABLE",
    "VIEW",
}
VALID_DELETE_STRATEGIES = {"NONE", "SOFT_DELETE_FLAG", "STATUS_AS_SCD2", "INFER_MISSING_KEY"}
VALID_BQ_BASE_TYPES = {
    "STRING", "INT64", "NUMERIC", "BIGNUMERIC", "FLOAT64",
    "BOOL", "DATE", "TIMESTAMP", "DATETIME", "BYTES", "JSON", "STRUCT",
}
VOLATILE_TIMESTAMP_COLS = {
    "updated_at", "source_updated_at", "dw_loaded_at", "_ingested_at",
    "created_at", "modified_at", "load_timestamp", "etl_updated_at",
}
HARDCODED_ENV_PATTERN = re.compile(r"(^|[\s,])(dev|qa|uat|stg|prod)_|\.", re.IGNORECASE)


# ------------------------------------------------------------------------------
# Workbook Parsing Helpers
# ------------------------------------------------------------------------------
def _clean(val: Any) -> str:
    if val is None:
        return ""
    if isinstance(val, bool):
        return "TRUE" if val else "FALSE"
    if isinstance(val, float) and val.is_integer():
        return str(int(val))
    return str(val).strip()


def _md_escape(text: str) -> str:
    return text.replace("|", "\\|").replace("\r\n", " ").replace("\n", " ").strip()


def read_pipeline_info(ws) -> dict[str, str]:
    info: dict[str, str] = {}
    for row in list(ws.iter_rows(values_only=True))[1:]:
        if row and row[0] is not None:
            key = _clean(row[0])
            if key:
                info[key] = _clean(row[1]) if len(row) > 1 else ""
    return info


def read_sheet_as_dicts(ws, sheet_name: str) -> tuple[list[dict[str, str]], list[str]]:
    errors: list[str] = []
    rows = list(ws.iter_rows(values_only=True))
    if not rows:
        return [], [f"Sheet '{sheet_name}' is empty."]

    headers = [_clean(h) for h in rows[0]]
    expected = REQUIRED_HEADERS.get(sheet_name, [])
    missing_headers = [h for h in expected if h not in headers]
    if missing_headers:
        errors.append(
            f"Sheet '{sheet_name}' is missing required header(s): {', '.join(missing_headers)} "
            "(Precaution P1: do not rename/delete header columns)."
        )
        return [], errors

    records: list[dict[str, str]] = []
    for row in rows[1:]:
        if all(_clean(v) == "" for v in row):
            continue
        rec = {
            headers[i]: (_clean(row[i]) if i < len(row) else "")
            for i in range(len(headers))
            if headers[i]
        }
        records.append(rec)
    return records, errors


def is_valid_bq_type(dtype: str) -> bool:
    upper = dtype.upper().strip()
    if upper in VALID_BQ_BASE_TYPES:
        return True
    if upper.startswith("ARRAY<") and upper.endswith(">"):
        return True
    if upper.startswith("STRUCT<") and upper.endswith(">"):
        return True
    if re.match(r"^(NUMERIC|BIGNUMERIC)\(\d+(,\s*\d+)?\)$", upper):
        return True
    if re.match(r"^STRING\(\d+\)$", upper):
        return True
    return False


# ------------------------------------------------------------------------------
# Enterprise Guardrail Validation (Aligned with BA Precautions P1-P10)
# ------------------------------------------------------------------------------
def validate_spec(
    xlsx_path: Path,
    info: dict[str, str],
    cols: list[dict[str, str]],
    joins: list[dict[str, str]],
    dqs: list[dict[str, str]],
    repo_root: Path,
) -> tuple[list[str], list[str]]:
    errors: list[str] = []
    warnings: list[str] = []

    # 1. Mandatory pipeline metadata
    for field in MANDATORY_INFO_FIELDS:
        if not info.get(field):
            errors.append(f"[01_Pipeline_Info] Mandatory attribute '{field}' is blank.")

    layer = info.get("layer", "").upper()
    if layer and layer not in VALID_LAYERS:
        errors.append(f"[01_Pipeline_Info] Invalid layer '{layer}'. Must be one of {sorted(VALID_LAYERS)}.")

    # Check folder matches layer if structured under specs_input/<layer>/
    parent_dir = xlsx_path.parent.name.upper()
    if parent_dir in VALID_LAYERS and layer and parent_dir != layer:
        errors.append(
            f"[01_Pipeline_Info] Layer mismatch: workbook is inside '{xlsx_path.parent.name}/' "
            f"but layer='{layer}'."
        )

    status = info.get("status", "").upper()
    if status and status not in VALID_STATUSES:
        errors.append(f"[01_Pipeline_Info] Invalid status '{status}'. Must be one of {sorted(VALID_STATUSES)}.")

    mat_type = info.get("materialization_type", "").upper()
    if mat_type and mat_type not in VALID_MATERIALIZATIONS:
        errors.append(
            f"[01_Pipeline_Info] Invalid materialization_type '{mat_type}'. "
            f"Allowed: {sorted(VALID_MATERIALIZATIONS)}."
        )

    del_strat = info.get("delete_strategy", "").upper()
    if del_strat and del_strat not in VALID_DELETE_STRATEGIES:
        errors.append(
            f"[01_Pipeline_Info] Invalid delete_strategy '{del_strat}'. "
            f"Allowed: {sorted(VALID_DELETE_STRATEGIES)}."
        )

    # 2. BigQuery Partitioning & Clustering Guardrails (P3)
    cluster_cols = [c.strip().lower() for c in info.get("cluster_by", "").split(",") if c.strip()]
    if len(cluster_cols) > 4:
        errors.append(f"[01_Pipeline_Info] BigQuery allows max 4 cluster_by columns; found {len(cluster_cols)}.")

    if mat_type == "SCD2_MERGE":
        if not info.get("surrogate_key"):
            errors.append("[01_Pipeline_Info] 'surrogate_key' is mandatory when materialization_type = SCD2_MERGE.")
        if cluster_cols and cluster_cols[0] != "is_current":
            errors.append(
                "[01_Pipeline_Info] Precaution P3: For SCD2_MERGE tables, 'is_current' MUST be the FIRST "
                f"column in cluster_by (got: '{info.get('cluster_by')}')."
            )

    if layer == "GOLD" and info.get("require_partition_filter", "").upper() != "TRUE":
        warnings.append(
            "[01_Pipeline_Info] Gold tables should set require_partition_filter = TRUE to prevent BI full scans."
        )

    # 3. Environment-agnostic upstream refs (P10)
    src_refs = info.get("source_refs", "")
    if src_refs and HARDCODED_ENV_PATTERN.search(src_refs):
        errors.append(
            f"[01_Pipeline_Info] Precaution P10: Do not hardcode env/dataset prefixes in source_refs ('{src_refs}'). "
            "Use logical Dataform names (e.g., bronze_customers)."
        )

    # 4. External transform SQL file check (P6)
    ext_sql = info.get("external_transform_sql", "").strip()
    if ext_sql and ext_sql.upper() != "NONE":
        if not (repo_root / ext_sql).exists():
            errors.append(
                f"[01_Pipeline_Info] external_transform_sql '{ext_sql}' was not found relative to repo root."
            )

    # 5. Column Mappings (STTM) validations (P2, P4, P9)
    if not cols:
        errors.append("[02_Column_Mappings] No mapped columns found. Populate at least one column.")
    else:
        seen_targets: set[str] = set()
        has_bk = False
        scd2_cols: list[str] = []
        for idx, c in enumerate(cols, start=2):
            tgt = c.get("target_column", "")
            dtype = c.get("bq_data_type", "")
            role = c.get("column_role", "").upper()
            if not tgt:
                errors.append(f"[02_Column_Mappings] Row {idx}: target_column is blank.")
                continue
            if tgt.lower() in seen_targets:
                errors.append(f"[02_Column_Mappings] Duplicate target_column '{tgt}'.")
            seen_targets.add(tgt.lower())

            if not dtype or not is_valid_bq_type(dtype):
                errors.append(
                    f"[02_Column_Mappings] Column '{tgt}': invalid BigQuery type '{dtype}' "
                    "(Precaution P2: use STRING, INT64, NUMERIC, BOOL, DATE, TIMESTAMP, etc.)."
                )
            if role == "BUSINESS_KEY":
                has_bk = True
            if role == "SCD2":
                scd2_cols.append(tgt)
                if tgt.lower() in VOLATILE_TIMESTAMP_COLS:
                    errors.append(
                        f"[02_Column_Mappings] Precaution P4: Volatile timestamp '{tgt}' must NOT be tagged as SCD2."
                    )
            if not c.get("column_description"):
                warnings.append(f"[02_Column_Mappings] Column '{tgt}' is missing column_description (Precaution P9).")

        if not has_bk:
            errors.append("[02_Column_Mappings] At least one column must be tagged with column_role = BUSINESS_KEY.")
        if mat_type == "SCD2_MERGE" and not scd2_cols:
            errors.append("[02_Column_Mappings] SCD2_MERGE requires at least one column tagged column_role = SCD2.")

    # 6. Joins / Transformations upstream check (P10)
    for j in joins:
        up_ref = j.get("upstream_ref_table", "")
        if up_ref and up_ref.upper() != "N/A" and HARDCODED_ENV_PATTERN.search(up_ref):
            errors.append(
                f"[03_Joins_and_Transformations] Step '{j.get('step_name')}': do not hardcode dataset/env prefix "
                f"in upstream_ref_table ('{up_ref}')."
            )

    # 7. DQ Assertions check
    if not dqs:
        warnings.append("[04_DQ_and_Assertions] No DQ assertions defined; consider adding UNIQUE_KEY / SCD2 checks.")

    return errors, warnings


# ------------------------------------------------------------------------------
# Deterministic Markdown Generator (GCP Dataform + BigQuery Ready)
# ------------------------------------------------------------------------------
def _sort_key_numeric(item: dict[str, str], field: str) -> tuple[int, str]:
    raw = item.get(field, "")
    try:
        return (int(float(raw)), raw)
    except (ValueError, TypeError):
        return (9999, raw)


def build_markdown(
    xlsx_rel_path: str,
    info: dict[str, str],
    cols: list[dict[str, str]],
    joins: list[dict[str, str]],
    dqs: list[dict[str, str]],
    tests: list[dict[str, str]],
) -> str:
    cols_sorted = sorted(cols, key=lambda x: _sort_key_numeric(x, "col_order"))
    joins_sorted = sorted(joins, key=lambda x: _sort_key_numeric(x, "step_order"))

    layer = info["layer"].upper()
    layer_lower = layer.lower()
    target_table = info["target_table"]
    spec_version = info.get("spec_version", "v1.0")
    mat_type = info["materialization_type"].upper()
    del_strat = info["delete_strategy"].upper()

    scd2_cols = [c["target_column"] for c in cols_sorted if c.get("column_role", "").upper() == "SCD2"]
    scd1_cols = [c["target_column"] for c in cols_sorted if c.get("column_role", "").upper() == "SCD1"]
    del_cols = [c["target_column"] for c in cols_sorted if c.get("column_role", "").upper() == "SOFT_DELETE"]
    pii_cols = [
        f"`{c['target_column']}` ({c['policy_tag_pii']})"
        for c in cols_sorted
        if c.get("policy_tag_pii") and c.get("policy_tag_pii", "").upper() != "NONE"
    ]

    ext_sql = info.get("external_transform_sql", "NONE")
    source_refs_fmt = ", ".join(f"`{s.strip()}`" for s in info["source_refs"].split(",") if s.strip())
    tags_fmt = ", ".join(f"`{t.strip()}`" for t in info["tags"].split(",") if t.strip())
    cluster_fmt = ", ".join(f"`{c.strip()}`" for c in info["cluster_by"].split(",") if c.strip())

    lines: list[str] = [
        f"# Dataform Pipeline Specification: `{target_table}` ({layer} — {mat_type})",
        "",
        f"> Auto-generated from `{xlsx_rel_path}` (Spec Version: `{spec_version}`). "
        "Do NOT edit this file manually; update the Excel workbook and run `python scripts/compile_specs.py`.",
        "",
        "## 1. Metadata & BigQuery / Dataform Configuration",
        f"- **Pipeline ID:** `{info['pipeline_id']}`",
        f"- **Layer / Domain:** `{layer}` / `{info['domain']}`",
        f"- **Target Dataset / Table:** `{info['target_dataset']}.{target_table}`",
        f"- **Spec Version:** `{spec_version}`",
        f"- **Materialization Type:** `{mat_type}`",
        f"- **Upstream Dataform Refs (`${{ref(...)}}`):** {source_refs_fmt}",
        f"- **Business Key(s):** `{info['business_keys']}`",
        f"- **Surrogate Key:** `{info.get('surrogate_key') or 'NONE'}`",
        f"- **Batch Date Column / Watermark Column:** `{info['batch_date_col']}` / `{info['watermark_col']}`",
        f"- **BigQuery `partitionBy`:** `{info['partition_by']}`",
        f"- **BigQuery `clusterBy`:** {cluster_fmt}",
        f"- **BigQuery `partitionExpirationDays`:** `{info.get('partition_expiration_days') or 'NONE'}`",
        f"- **BigQuery `requirePartitionFilter`:** `{info['require_partition_filter'].upper()}`",
        f"- **Late-Arriving Lookback Window (Days):** `{info.get('lookback_window_days') or '0'}`",
        f"- **Delete Strategy:** `{del_strat}`",
        f"- **Dataform Tags:** {tags_fmt}",
        f"- **External Transform SQL:** `{ext_sql or 'NONE'}`",
    ]
    if info.get("business_notes"):
        lines.append(f"- **Business Notes:** {info['business_notes']}")

    # Section 2: Schema & STTM
    lines += [
        "",
        "## 2. Schema & Column Mapping (STTM)",
        "",
        "| # | Src Alias | Source Column | Target Column | BQ Data Type | Nullable | Role | Transform Type | BigQuery SQL Expression | PII Policy Tag | Description |",
        "|---|---|---|---|---|---|---|---|---|---|---|",
    ]
    for c in cols_sorted:
        lines.append(
            f"| {c.get('col_order', '')} | `{_md_escape(c.get('source_alias', ''))}` | "
            f"`{_md_escape(c.get('source_column', ''))}` | `{_md_escape(c.get('target_column', ''))}` | "
            f"`{_md_escape(c.get('bq_data_type', ''))}` | {c.get('nullable', '')} | "
            f"`{_md_escape(c.get('column_role', ''))}` | `{_md_escape(c.get('transform_type', ''))}` | "
            f"`{_md_escape(c.get('bq_sql_expression', ''))}` | `{_md_escape(c.get('policy_tag_pii', 'NONE') or 'NONE')}` | "
            f"{_md_escape(c.get('column_description', ''))} |"
        )

    lines += [
        "",
        "### Derived Column Groups",
        f"- **SCD2 Hash Columns (ordered):** `{', '.join(scd2_cols) if scd2_cols else 'None'}`",
        f"- **SCD1 In-Place Columns:** `{', '.join(scd1_cols) if scd1_cols else 'None'}`",
        f"- **PII / Sensitive Columns:** {', '.join(pii_cols) if pii_cols else 'None'}",
    ]

    # Section 3: Joins, Dedup & Complex Transformations
    lines += ["", "## 3. Joins, Filtering, Deduplication & Complex Transformations"]
    if ext_sql and ext_sql.upper() != "NONE":
        lines.append(
            f"- **External Transformation File Referenced:** Load primary staging CTE logic from `{ext_sql}` "
            "and wrap it with standardized BigQuery partitioning, hashing, audit columns, and materialization."
        )
    if joins_sorted:
        lines += [
            "",
            "| Step | Category | Step Name | Upstream Ref | Join Type | SQL Logic / Condition | Notes |",
            "|---|---|---|---|---|---|---|",
        ]
        for j in joins_sorted:
            lines.append(
                f"| {j.get('step_order', '')} | `{_md_escape(j.get('step_category', ''))}` | "
                f"{_md_escape(j.get('step_name', ''))} | `{_md_escape(j.get('upstream_ref_table', 'N/A'))}` | "
                f"`{_md_escape(j.get('join_type', 'N/A'))}` | `{_md_escape(j.get('sql_logic_or_condition', ''))}` | "
                f"{_md_escape(j.get('notes', ''))} |"
            )
    else:
        lines.append("- No additional joins or multi-step transformations specified beyond Section 2 mappings.")

    # Section 4: Layer & Materialization Semantics
    lines += ["", "## 4. BigQuery & Dataform Load Semantics"]
    if mat_type == "INCREMENTAL_APPEND" or layer == "BRONZE":
        lines += [
            '- **Dataform Type:** `type: "incremental"`.',
            f"- **Idempotent Partition Reload:** In `pre_operations`, execute `DELETE FROM ${{self()}} WHERE {info['partition_by']} = DATE('${{dataform.projectConfig.vars.run_date}}');` before inserting the current batch slice.",
            "- **Audit Stamping:** Populate `_batch_date`, `_ingested_at` (`CURRENT_TIMESTAMP()`), and `_row_hash`.",
        ]
    elif mat_type == "SCD2_MERGE":
        del_text = (
            f"When `{del_cols[0]} = TRUE`, expire active row (`effective_to = DATE_SUB(v_run_date, INTERVAL 1 DAY)`, "
            f"`is_current = FALSE`, `{del_cols[0]} = TRUE`) and do NOT insert a new active row."
            if del_strat == "SOFT_DELETE_FLAG" and del_cols
            else f"Delete strategy `{del_strat}`: track status transitions as normal SCD2 versions (`is_current = TRUE`)."
        )
        lines += [
            '- **Dataform Type:** `type: "operations"` with `hasOutput: true` (using reusable helpers in `dataform/includes/scd2_utils.js` & `hash_utils.js`).',
            "- **Atomicity:** Execute expiration, SCD1 in-place updates, and new version inserts inside a single BigQuery `BEGIN TRANSACTION; ... COMMIT TRANSACTION;` block.",
            "- **Partition & Cluster Pruning:** Filter active target rows with `is_current = TRUE` (cluster key #1) and guard against re-runs where `effective_from = v_run_date`.",
            f"- **Change Hash:** Compute `scd2_hash` via null-safe `TO_HEX(SHA256(ARRAY_TO_STRING([...], '|')))` over ordered SCD2 columns: `{', '.join(scd2_cols)}`.",
            f"- **Delete Handling:** {del_text}",
            "- **Idempotency:** Re-running the same `run_date` produces zero duplicate rows and leaves existing versions unchanged.",
        ]
    else:
        lines += [
            f'- **Dataform Type:** `type: "incremental"` (or `"table"` if `materialization_type = TABLE`) for `{mat_type}`.',
            f"- **High-Volume Partition Pruning:** Declare `v_lookback_start_date = DATE_SUB(DATE('${{dataform.projectConfig.vars.run_date}}'), INTERVAL {info.get('lookback_window_days') or '3'} DAY)` inside `pre_operations` and apply `updatePartitionFilter` / partition predicates on both source and target tables.",
            "- **Deduplication:** Apply `QUALIFY ROW_NUMBER() OVER (PARTITION BY <business_keys> ORDER BY <watermark_col> DESC) = 1` prior to merge/insert.",
        ]

    # Section 5: Data Quality & Dataform Assertions
    lines += ["", "## 5. Data Quality & Dataform Assertions"]
    if dqs:
        lines += [
            "",
            "| Assertion ID | Type | Severity | SQL Predicate / Columns | Notes |",
            "|---|---|---|---|---|",
        ]
        for d in dqs:
            lines.append(
                f"| `{_md_escape(d.get('assertion_id', ''))}` | `{_md_escape(d.get('assertion_type', ''))}` | "
                f"`{_md_escape(d.get('severity', ''))}` | `{_md_escape(d.get('sql_predicate_or_columns', ''))}` | "
                f"{_md_escape(d.get('notes', ''))} |"
            )
    else:
        lines.append("- Implement default `uniqueKey` and `nonNull` assertions on business/surrogate keys.")

    # Section 6: Deliverables Required (Strictly Scoped per Table)
    lines += [
        "",
        "## 6. Generated Dataform Deliverables Required (Strict Blast Radius)",
        f"1. `dataform/definitions/{layer_lower}/{target_table}.sqlx`",
        f"2. `dataform/definitions/assertions/assert_{target_table}.sqlx`",
        "",
        "> **Traceability Header Requirement:** Both generated `.sqlx` files must begin with a comment referencing "
        f"`specs/{layer_lower}/{target_table}.spec.md` and `spec_version: {spec_version}`.",
    ]

    # Section 7: Batch Test Scenarios
    lines += ["", "## 7. Acceptance & Batch Test Scenarios"]
    if tests:
        lines += [
            "",
            "| Scenario Step | Run Date | Input Condition | Expected Total | Expected Active | Expected Expired | Specific Assertions |",
            "|---|---|---|---|---|---|---|",
        ]
        for t in tests:
            lines.append(
                f"| `{_md_escape(t.get('scenario_step', ''))}` | `{_md_escape(t.get('run_date', ''))}` | "
                f"{_md_escape(t.get('input_condition', ''))} | {t.get('expected_total_rows', '')} | "
                f"{t.get('expected_active_rows', '')} | {t.get('expected_expired_rows', '')} | "
                f"{_md_escape(t.get('specific_assertions', ''))} |"
            )
    else:
        lines.append("- Verify Initial Load, Delta Load, and Idempotent Re-run in dev BigQuery dataset via `dataform run --actions`.")

    return "\n".join(lines) + "\n"


# ------------------------------------------------------------------------------
# CLI Entrypoint
# ------------------------------------------------------------------------------
def discover_workbooks(input_dir: Path, layer_filter: str | None) -> list[Path]:
    if layer_filter:
        search_root = input_dir / layer_filter.lower()
        candidates = sorted(search_root.glob("*_spec.xlsx")) if search_root.exists() else []
    else:
        candidates = sorted(input_dir.rglob("*_spec.xlsx"))
    return [p for p in candidates if not p.name.startswith("~$")]


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Compile per-table Enterprise GCP Dataform Excel STTM workbooks into specs/<layer>/<table>.spec.md"
    )
    parser.add_argument("--layer", choices=["bronze", "silver", "gold"], help="Limit to one medallion layer")
    parser.add_argument("--table", help="Compile/check ONLY this target_table (e.g., silver_dim_customer)")
    parser.add_argument("--force", action="store_true", help="Compile even if status is DRAFT or APPROVED")
    parser.add_argument(
        "--check",
        action="store_true",
        help="CI Spec-Drift Mode: verify specs/*.spec.md match all READY & APPROVED Excel workbooks without writing.",
    )
    parser.add_argument("--input-dir", default="specs_input", help="Root folder for BA Excel specs (default: specs_input)")
    parser.add_argument("--output-dir", default="specs", help="Root folder for compiled Markdown specs (default: specs)")
    args = parser.parse_args()

    repo_root = Path.cwd()
    input_dir = Path(args.input_dir)
    output_dir = Path(args.output_dir)

    workbooks = discover_workbooks(input_dir, args.layer)
    if not workbooks:
        print(f"[ERROR] No *_spec.xlsx files found under '{input_dir}'" + (f"/{args.layer}" if args.layer else ""))
        return 1

    compiled = 0
    checked = 0
    skipped = 0
    failed = 0

    for xlsx_path in workbooks:
        try:
            wb = openpyxl.load_workbook(xlsx_path, data_only=True)
        except Exception as exc:
            print(f"[FAIL]     {xlsx_path}: Unable to open workbook ({exc})")
            failed += 1
            continue

        missing_sheets = [s for s in REQUIRED_SHEETS if s not in wb.sheetnames]
        if missing_sheets:
            print(f"[FAIL]     {xlsx_path}: Missing required sheet(s): {', '.join(missing_sheets)}")
            failed += 1
            continue

        info = read_pipeline_info(wb["01_Pipeline_Info"])
        target_table = info.get("target_table", "").strip()
        layer = info.get("layer", "").strip().upper()
        status = info.get("status", "DRAFT").strip().upper()

        if args.table and target_table != args.table:
            continue
        if args.layer and layer != args.layer.upper():
            continue

        # Status filtering logic
        if args.check:
            if status not in {"READY", "APPROVED"}:
                print(f"[SKIPPED]  {xlsx_path} (table={target_table or '?'}, status={status})")
                skipped += 1
                continue
        else:
            if not args.force and status != "READY":
                print(f"[SKIPPED]  {xlsx_path} (table={target_table or '?'}, status={status})")
                skipped += 1
                continue

        cols, err_cols = read_sheet_as_dicts(wb["02_Column_Mappings"], "02_Column_Mappings")
        joins, err_joins = read_sheet_as_dicts(wb["03_Joins_and_Transformations"], "03_Joins_and_Transformations")
        dqs, err_dqs = read_sheet_as_dicts(wb["04_DQ_and_Assertions"], "04_DQ_and_Assertions")
        tests, err_tests = read_sheet_as_dicts(wb["05_Test_Scenarios"], "05_Test_Scenarios")

        struct_errors = err_cols + err_joins + err_dqs + err_tests
        val_errors, val_warnings = validate_spec(xlsx_path, info, cols, joins, dqs, repo_root)
        all_errors = struct_errors + val_errors

        for w in val_warnings:
            print(f"[WARN]     {xlsx_path.name}: {w}")

        if all_errors:
            print(f"[FAIL]     {xlsx_path} ({len(all_errors)} validation error(s)):")
            for err in all_errors:
                print(f"           - {err}")
            failed += 1
            continue

        try:
            rel_xlsx = xlsx_path.resolve().relative_to(repo_root.resolve()).as_posix()
        except ValueError:
            rel_xlsx = xlsx_path.as_posix()

        md_content = build_markdown(rel_xlsx, info, cols, joins, dqs, tests)
        out_path = output_dir / layer.lower() / f"{target_table}.spec.md"

        if args.check:
            checked += 1
            if not out_path.exists():
                print(f"[DRIFT]    Missing compiled spec: {out_path} (run `python scripts/compile_specs.py`)")
                failed += 1
                continue
            existing = out_path.read_text(encoding="utf-8")
            if existing != md_content:
                print(f"[DRIFT]    Spec out of sync: {out_path} does not match {rel_xlsx}")
                diff_lines = list(
                    difflib.unified_diff(
                        existing.splitlines(),
                        md_content.splitlines(),
                        fromfile=str(out_path),
                        tofile=f"expected_from_{xlsx_path.name}",
                        lineterm="",
                        n=2,
                    )
                )
                for dl in diff_lines[:25]:
                    print(f"           {dl}")
                failed += 1
            else:
                print(f"[OK]       {out_path} matches {rel_xlsx} (version={info.get('spec_version')}, status={status})")
        else:
            out_path.parent.mkdir(parents=True, exist_ok=True)
            out_path.write_text(md_content, encoding="utf-8")
            print(
                f"[COMPILED] {rel_xlsx} -> {out_path} "
                f"(version={info.get('spec_version')}, status={status})"
            )
            compiled += 1

    print("-" * 72)
    if args.check:
        print(f"CI Check Summary: checked={checked}, skipped={skipped}, failed={failed}")
    else:
        print(f"Compile Summary: compiled={compiled}, skipped={skipped}, failed={failed}")

    if args.table and compiled == 0 and checked == 0 and failed == 0 and skipped == 0:
        print(f"[ERROR] Target table '{args.table}' was not found in any workbook under '{input_dir}'.")
        return 1

    return 1 if failed > 0 else 0


if __name__ == "__main__":
    sys.exit(main())