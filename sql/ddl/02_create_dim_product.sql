-- ============================================================================
-- Pipeline ID : pl_dim_product_scd2
-- Spec File   : specs/dim_product.spec.md
-- Deliverable : sql/ddl/02_create_dim_product.sql
-- Dialect     : DuckDB ANSI SQL
-- Description : Create target SCD Type 2 dimension table dim_product
-- ============================================================================

CREATE TABLE IF NOT EXISTS dim_product (
    product_sk VARCHAR NOT NULL,
    product_id VARCHAR NOT NULL,
    product_name VARCHAR NOT NULL,
    category VARCHAR,
    supplier_name VARCHAR,
    unit_price DECIMAL(12,2) NOT NULL,
    currency CHAR(3) NOT NULL,
    status VARCHAR NOT NULL,
    product_description VARCHAR,
    scd2_hash VARCHAR NOT NULL,
    effective_from DATE NOT NULL,
    effective_to DATE NOT NULL,
    is_current BOOLEAN NOT NULL,
    source_updated_at TIMESTAMP NOT NULL,
    dw_loaded_at TIMESTAMP NOT NULL,
    PRIMARY KEY (product_sk)
);
