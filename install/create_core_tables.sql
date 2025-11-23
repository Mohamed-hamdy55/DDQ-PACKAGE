---------------------------------------------------------------------
/* 
    Validation rules table: Table in which we store the rules that we
    need to evaluate on
*/
---------------------------------------------------------------------
CREATE TABLE ddq_validation_rules (
    rule_id NUMBER GENERATED ALWAYS AS IDENTITY,
    table_name VARCHAR2(128) NOT NULL,
    column_name VARCHAR2(128),
    rule_type VARCHAR2(30) NOT NULL,
    rule_expression VARCHAR2(4000),
    error_message VARCHAR2(4000),
    active_flag CHAR(1) DEFAULT 'Y' CHECK (active_flag IN ('Y','N')),
    created_by VARCHAR2(30),
    created_at DATE DEFAULT SYSDATE,
    CONSTRAINT ddq_rules_u1 UNIQUE(table_name, column_name, rule_type, rule_expression)
);

---------------------------------------------------------------------
/* 
    Logs table: Table in which we store the error logs after the rule
    checked
*/
---------------------------------------------------------------------
CREATE TABLE ddq_validation_log (
    log_id NUMBER GENERATED ALWAYS AS IDENTITY,
    table_name VARCHAR2(128) NOT NULL,
    primary_key VARCHAR2(4000),
    column_name VARCHAR2(128),
    rule_id NUMBER,
    error_message VARCHAR2(4000),
    error_type VARCHAR2(20) CHECK (error_type IN ('RULE_ERROR','ROW_ERROR')),
    logged_at DATE DEFAULT SYSDATE
);


---------------------------------------------------------------------
/* 
    Versions table: Table in which we store the installed version
    details, to use on each update
*/
---------------------------------------------------------------------
CREATE TABLE ddq_version (
    version_number VARCHAR2(20),
    installed_at DATE DEFAULT SYSDATE
);


CREATE INDEX ddq_rules_idx1 ON ddq_validation_rules(table_name, active_flag);
CREATE INDEX ddq_log_idx1 ON ddq_validation_log(table_name, logged_at);