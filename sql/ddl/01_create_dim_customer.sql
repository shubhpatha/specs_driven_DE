-- ============================================================================
-- Pipeline ID : pl_dim_customer_scd2
-- Spec File   : specs/dim_customer.spec.md
-- Deliverable : sql/ddl/01_create_dim_customer.sql
-- Dialect     : DuckDB ANSI SQL
-- Description : Create target SCD Type 2 dimension table dim_customer
-- ============================================================================

CREATE TABLE IF NOT EXISTS dim_customer (
    customer_sk VARCHAR NOT NULL,
    customer_id VARCHAR NOT NULL,
    full_name VARCHAR NOT NULL,
    email VARCHAR NOT NULL,
    city VARCHAR,
    loyalty_tier VARCHAR,
    phone VARCHAR,
    is_deleted BOOLEAN NOT NULL,
    scd2_hash VARCHAR NOT NULL,
    effective_from DATE NOT NULL,
    effective_to DATE NOT NULL,
    is_current BOOLEAN NOT NULL,
    source_updated_at TIMESTAMP NOT NULL,
    dw_loaded_at TIMESTAMP NOT NULL,
    PRIMARY KEY (customer_sk)
);
