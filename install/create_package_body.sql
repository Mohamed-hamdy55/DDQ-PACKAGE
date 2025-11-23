create or replace PACKAGE BODY ddq_engine
AS
    ---------------------------------------------------------------------
    -- Package-level cached variables (session-scoped)
    ---------------------------------------------------------------------
    c_rule_error CONSTANT VARCHAR2(20) := 'RULE_ERROR';
    c_row_error  CONSTANT VARCHAR2(20) := 'ROW_ERROR';

    TYPE t_rule_row IS RECORD (
    rule_id         NUMBER,
    table_name      VARCHAR2(128),
    column_name     VARCHAR2(128),
    rule_type       VARCHAR2(30),
    rule_expression VARCHAR2(4000),
    error_message   VARCHAR2(4000),
    active_flag     CHAR(1)
    );

    -- Cache: primary key columns for tables (list of columns)
    TYPE t_pk_map IS TABLE OF SYS.ODCIVARCHAR2LIST INDEX BY VARCHAR2(128);
    g_pk_map     t_pk_map;

    ---------------------------------------------------------------------
    -- Private: Check if required tables exist
    ---------------------------------------------------------------------
    FUNCTION installer_tables_exist RETURN BOOLEAN IS
        v_count NUMBER;
    BEGIN
        SELECT COUNT(*)
        INTO v_count
        FROM user_tables
        WHERE table_name IN ('DDQ_VALIDATION_RULES','DDQ_VALIDATION_LOG');

        IF v_count = 2 THEN
            RETURN TRUE;
        ELSE
            RETURN FALSE;
        END IF;
    END installer_tables_exist;

    ---------------------------------------------------------------------
    -- Private: sanitize or transform the expression for CHECK/CUSTOM rule to allow evaluation.
    ---------------------------------------------------------------------
    FUNCTION p_expr_clause(p_expression IN VARCHAR2) RETURN VARCHAR2 IS
    BEGIN
        IF p_expression IS NULL THEN
            RAISE_APPLICATION_ERROR(-20002, 'Empty expression');
        END IF;
        RETURN p_expression;
    END p_expr_clause;

    ---------------------------------------------------------------------
    -- Private: fetch primary key column names for table (as a list)
    -- Returns an empty list if no PK, a list with 1 item for single PK,
    -- or multiple items for composite PK.
    ---------------------------------------------------------------------
    FUNCTION get_pk_columns_list(p_table IN VARCHAR2) RETURN SYS.ODCIVARCHAR2LIST IS
        v_key VARCHAR2(128) := upper(p_table);
        v_list SYS.ODCIVARCHAR2LIST := SYS.ODCIVARCHAR2LIST();
        CURSOR c_pk IS
            SELECT acc.column_name
            FROM user_constraints uc
            JOIN user_cons_columns acc ON uc.constraint_name = acc.constraint_name
            WHERE uc.constraint_type = 'P'
              AND uc.table_name = upper(p_table)
            ORDER BY acc.position;
        v_col VARCHAR2(128);
        idx PLS_INTEGER := 0;
    BEGIN
        IF g_pk_map.EXISTS(v_key) THEN
            RETURN g_pk_map(v_key);
        END IF;

        OPEN c_pk;
        LOOP
            FETCH c_pk INTO v_col;
            EXIT WHEN c_pk%NOTFOUND;
            idx := idx + 1;
            v_list.EXTEND;
            v_list(idx) := v_col;
        END LOOP;
        CLOSE c_pk;

        -- cache (may be empty list)
        g_pk_map(v_key) := v_list;
        RETURN v_list;
    EXCEPTION
        WHEN OTHERS THEN
            IF c_pk%ISOPEN THEN CLOSE c_pk; END IF;
            RETURN SYS.ODCIVARCHAR2LIST();
    END get_pk_columns_list;

    ---------------------------------------------------------------------
    -- Private: safely produce a SQL literal from a string value.
    -- This is a simple escaper: it wraps in single quotes and doubles single quotes inside.
    -- Note: numeric values should be passed as numeric strings without quotes if desired,
    -- but to keep it general we quote everything; SQL will convert where appropriate.
    ---------------------------------------------------------------------
    FUNCTION q_literal(p_val IN VARCHAR2) RETURN VARCHAR2 IS
    BEGIN
        IF p_val IS NULL THEN
            RETURN 'NULL';
        ELSE
            RETURN '''' || REPLACE(p_val, '''', '''''') || '''';
        END IF;
    END q_literal;

    ---------------------------------------------------------------------
    -- Private: Build WHERE clause for PK columns and a corresponding serialized PK JSON
    -- p_pk_cols: list of pk column names
    -- p_pk_json_or_scalar: input provided by caller (either scalar string or JSON object string)
    -- Returns: v_where_clause (e.g. "COL1 = 'x' AND COL2 = 'y'"), and v_serialized_pk (JSON string)
    ---------------------------------------------------------------------
    PROCEDURE make_where_clause_for_pk (
        p_table IN VARCHAR2,
        p_pk_cols IN SYS.ODCIVARCHAR2LIST,
        p_pk_input IN VARCHAR2,       -- scalar or JSON
        v_where OUT VARCHAR2,
        v_serialized_pk OUT VARCHAR2  -- JSON representation of PK for logging
    ) IS
        v_where_parts VARCHAR2(32767);
        v_json_obj    JSON_OBJECT_T; -- requires Oracle JSON support (12.2+)
        v_col VARCHAR2(128);
        v_val VARCHAR2(4000);
        v_has_json BOOLEAN := FALSE;
        v_tmp VARCHAR2(4000);
        i PLS_INTEGER;
        v_input_trim VARCHAR2(32767) := NVL(TRIM(p_pk_input),'');
    BEGIN
        v_where := NULL;
        v_serialized_pk := NULL;

        -- detect JSON: simple heuristic — starts with '{' and ends with '}'
        IF v_input_trim IS NOT NULL AND substr(v_input_trim,1,1) = '{' THEN
            v_has_json := TRUE;
        END IF;

        IF v_has_json THEN
            -- parse JSON to get values for each pk column
            BEGIN
                v_json_obj := JSON_OBJECT_T.parse(v_input_trim);
            EXCEPTION WHEN OTHERS THEN
                RAISE_APPLICATION_ERROR(-20050, 'Invalid JSON PK input: ' || SQLERRM);
            END;

            v_where_parts := NULL;
            FOR i IN 1 .. p_pk_cols.COUNT LOOP
                v_col := p_pk_cols(i);
                IF v_json_obj.has(v_col) THEN
                    v_tmp := v_json_obj.get(v_col).to_string; -- returns JSON literal, possibly quoted
                    -- For JSON get we may receive quoted string like "abc" or number; strip outer quotes if present
                    IF substr(v_tmp,1,1) = '"' AND substr(v_tmp, -1, 1) = '"' THEN
                        v_val := substr(v_tmp,2, length(v_tmp)-2);
                    ELSE
                        v_val := v_tmp;
                    END IF;
                ELSE
                    v_val := NULL; -- missing PK part
                END IF;

                IF i > 1 THEN v_where_parts := v_where_parts || ' AND '; END IF;
                v_where_parts := v_where_parts || dbms_assert.simple_sql_name(v_col) || ' = ' || q_literal(v_val);
            END LOOP;

            v_where := v_where_parts;
            -- normalize serialized PK: use original JSON (with normalized keys order is not guaranteed)
            v_serialized_pk := v_input_trim;
        ELSE
            -- scalar input: expected only for single-column PK tables
            IF p_pk_cols.COUNT = 1 THEN
                v_col := p_pk_cols(1);
                v_where := dbms_assert.simple_sql_name(v_col) || ' = ' || q_literal(p_pk_input);
                -- create JSON serialization for consistency
                v_serialized_pk := '{"' || v_col || '":' || q_literal(p_pk_input) || '}';
            ELSE
                RAISE_APPLICATION_ERROR(-20051, 'Composite PK expected as JSON input for table '||p_table);
            END IF;
        END IF;
    END make_where_clause_for_pk;

    ---------------------------------------------------------------------
    -- Private: Logging (autonomous transaction)
    ---------------------------------------------------------------------
    PROCEDURE log_error (
        p_table_name    IN VARCHAR2,
        p_pk_value      IN VARCHAR2,
        p_column_name   IN VARCHAR2,
        p_rule_id       IN NUMBER,
        p_error_message IN VARCHAR2,
        p_error_type IN VARCHAR2
    ) IS
        PRAGMA AUTONOMOUS_TRANSACTION;
    BEGIN
        EXECUTE IMMEDIATE 'INSERT INTO ddq_validation_log (table_name, primary_key, column_name, rule_id, error_message, error_type) ' ||
             'VALUES (:1, :2, :3, :4, :5, :6)'
        USING 
        upper(p_table_name), p_pk_value, p_column_name, p_rule_id, p_error_message, p_error_type;

        COMMIT;
    EXCEPTION
        WHEN OTHERS THEN
            NULL; -- logging failure must not break caller
    END log_error;

    ---------------------------------------------------------------------
    -- Public: Add/Remove rules (same as before)
    ---------------------------------------------------------------------
    PROCEDURE add_rule (
        p_table_name    IN VARCHAR2,
        p_column_name   IN VARCHAR2,
        p_rule_type     IN VARCHAR2,
        p_expression    IN VARCHAR2,
        p_error_message IN VARCHAR2,
        p_created_by    IN VARCHAR2 DEFAULT USER
    ) IS
    BEGIN
        IF NOT installer_tables_exist THEN
            RAISE_APPLICATION_ERROR(-20099, 
                'Required tables DDQ_VALIDATION_RULES or DDQ_VALIDATION_LOG do not exist. Please run DDQ_INITIALIZER.');
        END IF;

        -- Add rule in rules table
        EXECUTE IMMEDIATE 'INSERT INTO ddq_validation_rules (table_name, column_name, rule_type, rule_expression, error_message, created_by)
                           VALUES (:1, :2, :3, :4, :5, :6)'
            USING upper(p_table_name), p_column_name, upper(p_rule_type), p_expression, p_error_message, p_created_by;
        COMMIT;
    EXCEPTION
        WHEN DUP_VAL_ON_INDEX THEN
            RAISE_APPLICATION_ERROR(-20001, 'Duplicate rule');
        WHEN OTHERS THEN
            RAISE;
    END add_rule;

    PROCEDURE remove_rule(p_rule_id IN NUMBER) IS
    BEGIN
        IF NOT installer_tables_exist THEN
            RAISE_APPLICATION_ERROR(-20099, 
                'Required tables DDQ_VALIDATION_RULES or DDQ_VALIDATION_LOG do not exist. Please run DDQ_INITIALIZER.');
        END IF;

        EXECUTE IMMEDIATE 'DELETE FROM ddq_validation_rules WHERE rule_id = :1'
        USING p_rule_id;    

        COMMIT;
    END remove_rule;

    ---------------------------------------------------------------------
    -- Private: Get rules for a table (active only)
    ---------------------------------------------------------------------
    FUNCTION get_rules_for_table(p_table IN VARCHAR2) RETURN SYS_REFCURSOR IS
        v_cur SYS_REFCURSOR;
        v_sql VARCHAR2(32767);
    BEGIN
        v_sql := 'SELECT rule_id, table_name, column_name, rule_type, rule_expression, error_message, active_flag ' ||
                 'FROM ddq_validation_rules ' ||
                 'WHERE table_name = :1 AND active_flag = ''Y'' ' ||
                 'ORDER BY rule_id';

        OPEN v_cur FOR v_sql USING upper(p_table);
        RETURN v_cur;
    END get_rules_for_table;

    ---------------------------------------------------------------------
    -- Private: Evaluate single rule for a given row (supports composite PK via WHERE clause)
    -- Returns TRUE if passes, FALSE if fails. If fails, p_out_msg populated.
    ---------------------------------------------------------------------
    FUNCTION evaluate_rule_for_row (
        p_rule        IN t_rule_row,
        p_table_name  IN VARCHAR2,
        p_pk_cols     IN SYS.ODCIVARCHAR2LIST,
        p_pk_input    IN VARCHAR2,  -- scalar or JSON
        p_out_msg     OUT VARCHAR2
    ) RETURN BOOLEAN IS
        v_sql VARCHAR2(32767);
        v_cnt NUMBER := 0;
        v_expr VARCHAR2(4000) := p_rule.rule_expression;
        v_col VARCHAR2(128) := p_rule.column_name;
        v_where VARCHAR2(32767);
        v_serialized_pk VARCHAR2(4000);
    BEGIN
        p_out_msg := NULL;

        -- Build WHERE clause and serialized pk representation
        make_where_clause_for_pk(p_table_name, p_pk_cols, p_pk_input, v_where, v_serialized_pk);

        IF p_rule.rule_type = 'NOT_NULL' THEN
            v_sql := 'SELECT 1 FROM ' || dbms_assert.simple_sql_name(p_table_name) ||
                     ' WHERE ' || dbms_assert.simple_sql_name(v_col) || ' IS NOT NULL AND ' || v_where;
            BEGIN
                EXECUTE IMMEDIATE v_sql INTO v_cnt;
            EXCEPTION WHEN NO_DATA_FOUND THEN v_cnt := 0; WHEN OTHERS THEN v_cnt := 0; END;
            IF v_cnt = 1 THEN RETURN TRUE; ELSE p_out_msg := COALESCE(p_rule.error_message, v_col || ' must not be null'); RETURN FALSE; END IF;

        ELSIF p_rule.rule_type = 'REGEX' THEN
            v_sql := 'SELECT CASE WHEN REGEXP_LIKE(' || dbms_assert.simple_sql_name(v_col) || ', ' || q_literal(v_expr) || ', ''i'') THEN 1 ELSE 0 END FROM ' ||
                     dbms_assert.simple_sql_name(p_table_name) || ' WHERE ' || v_where;
            BEGIN
                EXECUTE IMMEDIATE v_sql INTO v_cnt;
            EXCEPTION WHEN NO_DATA_FOUND THEN v_cnt := 0; WHEN OTHERS THEN v_cnt := 0; END;
            IF v_cnt = 1 THEN RETURN TRUE; ELSE p_out_msg := COALESCE(p_rule.error_message, 'REGEX validation failed for ' || v_col); RETURN FALSE; END IF;

        ELSIF p_rule.rule_type = 'RANGE' THEN
            DECLARE
                v_s1 VARCHAR2(100);
                v_s2 VARCHAR2(100);
                v_min NUMBER;
                v_max NUMBER;
            BEGIN
                v_s1 := trim(substr(v_expr, 1, instr(v_expr, '|', 1, 1)-1));
                v_s2 := trim(substr(v_expr, instr(v_expr, '|', 1, 1)+1));
                v_min := to_number(v_s1);
                v_max := to_number(v_s2);
                v_sql := 'SELECT CASE WHEN ' || dbms_assert.simple_sql_name(v_col) || ' BETWEEN ' || v_min || ' AND ' || v_max ||
                         ' THEN 1 ELSE 0 END FROM ' || dbms_assert.simple_sql_name(p_table_name) || ' WHERE ' || v_where;
                BEGIN
                    EXECUTE IMMEDIATE v_sql INTO v_cnt;
                EXCEPTION WHEN OTHERS THEN v_cnt := 0; END;
                IF v_cnt = 1 THEN RETURN TRUE; ELSE p_out_msg := COALESCE(p_rule.error_message, v_col || ' out of range'); RETURN FALSE; END IF;
            EXCEPTION WHEN OTHERS THEN p_out_msg := 'Invalid RANGE expression for rule ' || p_rule.rule_id; RETURN FALSE;
            END;

        ELSIF p_rule.rule_type IN ('CHECK','CUSTOM') THEN
            -- Evaluate boolean expression in context of the row using the WHERE clause.
            -- We'll build an SQL that returns 1 if expression is true for that row.
            -- Expression must reference columns directly; we wrap it inside SELECT COUNT(1) ... WHERE (expr) AND <pk_where>
            v_sql := 'SELECT COUNT(1) FROM ' || dbms_assert.simple_sql_name(p_table_name) ||
                     ' WHERE (' || p_expr_clause(p_rule.rule_expression) || ') AND ' || v_where;
            BEGIN
                EXECUTE IMMEDIATE v_sql INTO v_cnt;
                IF v_cnt > 0 THEN RETURN TRUE; ELSE p_out_msg := COALESCE(p_rule.error_message, 'CHECK failed on ' || NVL(v_col,'(expression)')); RETURN FALSE; END IF;
            EXCEPTION WHEN OTHERS THEN p_out_msg := 'Error evaluating rule ' || p_rule.rule_id || ': ' || SQLERRM; RETURN FALSE;
            END;

        ELSE
            p_out_msg := 'Unsupported rule type: ' || p_rule.rule_type;
            RETURN FALSE;
        END IF;
    END evaluate_rule_for_row;

    ---------------------------------------------------------------------
    -- Private: check if a row with the given PK exists
    ---------------------------------------------------------------------
    FUNCTION row_exists(
        p_table_name IN VARCHAR2,
        p_pk_input   IN VARCHAR2
    ) RETURN BOOLEAN IS
        v_pk_cols SYS.ODCIVARCHAR2LIST := get_pk_columns_list(p_table_name);
        v_where   VARCHAR2(32767);
        v_serial  VARCHAR2(4000);
        v_count   NUMBER := 0;
    BEGIN
        -- Build WHERE clause from PK
        make_where_clause_for_pk(p_table_name, v_pk_cols, p_pk_input, v_where, v_serial);

        -- Check row existence
        EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM ' || dbms_assert.simple_sql_name(p_table_name) ||
                          ' WHERE ' || v_where
            INTO v_count;

        RETURN v_count > 0;
    EXCEPTION
        WHEN OTHERS THEN
            RETURN FALSE;
    END row_exists;

    ---------------------------------------------------------------------
    -- Public: Validate single row (supports composite PK via JSON)
    ---------------------------------------------------------------------
    FUNCTION validate_row (
        p_table_name   IN VARCHAR2,
        p_pk_value     IN VARCHAR2
    ) RETURN t_validation_error_tab IS
        v_ret t_validation_error_tab := t_validation_error_tab();
        v_pk_cols SYS.ODCIVARCHAR2LIST := SYS.ODCIVARCHAR2LIST();
        v_rules_cur SYS_REFCURSOR;
        v_rule_row t_rule_row;
        v_msg VARCHAR2(4000);
        v_serialized_pk VARCHAR2(4000);
    BEGIN
        IF NOT installer_tables_exist THEN
            RAISE_APPLICATION_ERROR(-20099, 
                'Required tables DDQ_VALIDATION_RULES or DDQ_VALIDATION_LOG do not exist. Please run DDQ_INITIALIZER.');
        END IF;

        -- Get pk columns
        v_pk_cols := get_pk_columns_list(p_table_name);

        IF v_pk_cols.COUNT = 0 THEN
            RAISE_APPLICATION_ERROR(-20010, 'Table '||p_table_name||' has no primary key defined');
        END IF;

        -- Ensure the PK row exists
        IF NOT row_exists(p_table_name, p_pk_value) THEN
            v_ret.EXTEND;
            v_ret(v_ret.COUNT).error_type := c_row_error;
            v_ret(v_ret.COUNT).error_message := 'Row with PK ' || p_pk_value || ' does not exist';
            -- compute serialized pk for return/log (if caller passed scalar for single PK, we produce JSON)
            DECLARE
                v_w VARCHAR2(32767);
            BEGIN
                make_where_clause_for_pk(p_table_name, v_pk_cols, p_pk_value, v_w, v_serialized_pk);
            EXCEPTION WHEN OTHERS THEN v_serialized_pk := NULL;
            END;

            v_ret(v_ret.COUNT).pk_value := v_serialized_pk;

            -- log
            BEGIN
                log_error(p_table_name, v_serialized_pk, v_rule_row.column_name, v_rule_row.rule_id, v_msg, c_row_error);
            EXCEPTION WHEN OTHERS THEN NULL; END;

            RETURN v_ret;
        END IF;

        -- Get rules
        v_rules_cur := get_rules_for_table(p_table_name);   --[ (rule_id, rule_name, ...), ()]

        LOOP
            FETCH v_rules_cur INTO v_rule_row.rule_id, v_rule_row.table_name, v_rule_row.column_name,
                                   v_rule_row.rule_type, v_rule_row.rule_expression, v_rule_row.error_message, v_rule_row.active_flag;
            EXIT WHEN v_rules_cur%NOTFOUND;

            -- Evaluate rule against row identified by p_pk_value
            IF evaluate_rule_for_row(v_rule_row, upper(p_table_name), v_pk_cols, p_pk_value, v_msg) THEN
                NULL; -- passed
            ELSE
                v_ret.EXTEND;
                v_ret(v_ret.COUNT).rule_id := v_rule_row.rule_id;
                v_ret(v_ret.COUNT).column_name := v_rule_row.column_name;
                v_ret(v_ret.COUNT).rule_type := v_rule_row.rule_type;
                v_ret(v_ret.COUNT).error_message := v_msg;
                v_ret(v_ret.COUNT).error_type := c_rule_error;

                -- compute serialized pk for return/log (if caller passed scalar for single PK, we produce JSON)
                DECLARE
                    v_w VARCHAR2(32767);
                BEGIN
                    make_where_clause_for_pk(p_table_name, v_pk_cols, p_pk_value, v_w, v_serialized_pk);
                EXCEPTION WHEN OTHERS THEN v_serialized_pk := NULL;
                END;

                v_ret(v_ret.COUNT).pk_value := v_serialized_pk;

                -- log
                BEGIN
                    log_error(p_table_name, v_serialized_pk, v_rule_row.column_name, v_rule_row.rule_id, v_msg, c_rule_error);
                EXCEPTION WHEN OTHERS THEN NULL; END;
            END IF;
        END LOOP;
        CLOSE v_rules_cur;

        RETURN v_ret;
    EXCEPTION
        WHEN OTHERS THEN
            RAISE;
    END validate_row;

    ---------------------------------------------------------------------
    -- Public: Validate entire table in batches. Returns all errors found.
    -- For composite PKs we select PK JSON per row using JSON_OBJECT().
    ---------------------------------------------------------------------
    FUNCTION validate_table (
        p_table_name   IN VARCHAR2,
        p_batch_size   IN PLS_INTEGER DEFAULT 1000
    ) RETURN t_validation_error_tab IS
        v_ret t_validation_error_tab := t_validation_error_tab();
        v_pk_cols SYS.ODCIVARCHAR2LIST := SYS.ODCIVARCHAR2LIST();
        v_sql VARCHAR2(32767);
        v_cur SYS_REFCURSOR;
        v_pk_json CLOB;
        v_pks SYS.ODCIVARCHAR2LIST := SYS.ODCIVARCHAR2LIST();
        v_count PLS_INTEGER := 0;
        v_done BOOLEAN := FALSE;
        v_errors t_validation_error_tab;
    BEGIN
        IF NOT installer_tables_exist THEN
            RAISE_APPLICATION_ERROR(-20099, 
                'Required tables DDQ_VALIDATION_RULES or DDQ_VALIDATION_LOG do not exist. Please run DDQ_INITIALIZER.');
        END IF;

        v_pk_cols := get_pk_columns_list(p_table_name);

        IF v_pk_cols.COUNT = 0 THEN
            RAISE_APPLICATION_ERROR(-20012, 'validate_table: Table '||p_table_name||' has no primary key');
        END IF;

        -- Build SELECT expression that returns PK as JSON object per-row
        -- e.g. SELECT JSON_OBJECT('COL1' VALUE COL1, 'COL2' VALUE COL2) pk_json FROM TABLE
        v_sql := 'SELECT JSON_OBJECT(';
        FOR i IN 1..v_pk_cols.COUNT LOOP
            IF i > 1 THEN v_sql := v_sql || ', '; END IF;
            v_sql := v_sql || '''' || v_pk_cols(i) || ''' VALUE ' || dbms_assert.simple_sql_name(v_pk_cols(i));
        END LOOP;
        v_sql := v_sql || ') AS pk_json FROM ' || dbms_assert.simple_sql_name(upper(p_table_name));

        OPEN v_cur FOR v_sql;

        LOOP
            v_pks := SYS.ODCIVARCHAR2LIST();
            v_count := 0;
            FOR i IN 1 .. p_batch_size LOOP
                BEGIN
                    FETCH v_cur INTO v_pk_json;
                    EXIT WHEN v_cur%NOTFOUND;
                    v_pks.EXTEND;
                    v_pks(v_pks.COUNT) := v_pk_json;
                    v_count := v_count + 1;
                EXCEPTION WHEN NO_DATA_FOUND THEN EXIT;
                END;
            END LOOP;

            IF v_pks.COUNT = 0 THEN EXIT; END IF;

            -- For each pk in this batch call validate_row (could be optimized to evaluate rules in sets)
            FOR i IN 1 .. v_pks.COUNT LOOP
                BEGIN
                    v_errors := validate_row(p_table_name, v_pks(i));
                    IF v_errors.COUNT > 0 THEN
                        FOR j IN 1..v_errors.COUNT LOOP
                            v_ret.EXTEND;
                            v_ret(v_ret.COUNT) := v_errors(j);
                        END LOOP;
                    END IF;
                EXCEPTION WHEN OTHERS THEN
                    NULL; -- continue on errors
                END;
            END LOOP;

        END LOOP;

        CLOSE v_cur;
        RETURN v_ret;
    END validate_table;


    ------------------------------------------------
    -- Public: print validation results
    ------------------------------------------------
    PROCEDURE print_errors(p_errs IN t_validation_error_tab) IS
    BEGIN
        IF NOT installer_tables_exist THEN
            RAISE_APPLICATION_ERROR(-20099, 
                'Required tables DDQ_VALIDATION_RULES or DDQ_VALIDATION_LOG do not exist. Please run DDQ_INITIALIZER.');
        END IF;

        DBMS_OUTPUT.put_line('Errors count = ' || NVL(TO_CHAR(p_errs.COUNT),'0'));
        FOR i IN 1..p_errs.COUNT LOOP
            DBMS_OUTPUT.put_line('{ ' || 
                'Rule = ' || 
                CASE 
                    WHEN p_errs(i).rule_id IS NULL THEN '-' 
                    ELSE TO_CHAR(p_errs(i).rule_id) 
                END ||
                ' , Col = ' || NVL(p_errs(i).column_name,'-') ||
                ' , PK = ' || NVL(p_errs(i).pk_value,'-') ||
                ' , ERR Msg = ' || NVL(p_errs(i).error_message,'-') ||
                ' , ERR Type = ' || NVL(p_errs(i).error_type,'-') ||
                ' }'
            );
        END LOOP;
    END print_errors;

END ddq_engine;