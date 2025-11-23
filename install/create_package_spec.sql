create or replace PACKAGE ddq_engine
AS
    -- Public record describing a validation error
    TYPE t_validation_error IS RECORD (
        rule_id        NUMBER,
        column_name    VARCHAR2(128),
        rule_type      VARCHAR2(30),
        error_message  VARCHAR2(4000),
        error_type         VARCHAR2(20) DEFAULT 'RULE_ERROR',
        pk_value       VARCHAR2(4000)  -- for composite PKs this will be a JSON string
    );

    TYPE t_validation_error_tab IS TABLE OF t_validation_error;

    ---------------------------------------------------------------------
    -- Main APIs
    ---------------------------------------------------------------------
    -- Validate a single row identified by primary key value.
    -- For single-column PK: pass the value as a string (same as before).
    -- For composite PK: pass a JSON string like '{"COL1":"v1","COL2":123}'.
    FUNCTION validate_row (
        p_table_name   IN VARCHAR2,
        p_pk_value     IN VARCHAR2       -- scalar or JSON object for composite
    ) RETURN t_validation_error_tab;

    -- Validate an entire table in batches; returns all errors found.
    -- For composite PKs, returned errors contain pk_value as JSON per-row.
    FUNCTION validate_table (
        p_table_name   IN VARCHAR2,
        p_batch_size   IN PLS_INTEGER DEFAULT 1000
    ) RETURN t_validation_error_tab;

    -- Rule management
    PROCEDURE add_rule (
        p_table_name    IN VARCHAR2,
        p_column_name   IN VARCHAR2,
        p_rule_type     IN VARCHAR2,
        p_expression    IN VARCHAR2,
        p_error_message IN VARCHAR2,
        p_created_by    IN VARCHAR2 DEFAULT USER
    );

    PROCEDURE remove_rule (
        p_rule_id IN NUMBER
    );

    -- Helper: print validation results
    PROCEDURE print_errors(
        p_errs IN t_validation_error_tab
    );

END ddq_engine;