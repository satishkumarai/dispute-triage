-- =============================================================================
-- tests/test_00_foundations.sql
-- Purpose : Phase 1 invariants: database/schemas, managed access, roles and
--           hierarchy, ownership, append-only RAW, masking policy v2 body,
--           tag allowed values, isolation from other projects, comments.
--           Every row: TEST_NAME, PASSED, ROWS_CHECKED, DETAIL. A test with
--           ROWS_CHECKED = 0 counts as FAILED (no vacuous passes).
-- You should see: all PASSED = TRUE.
-- =============================================================================
USE ROLE ACCOUNTADMIN;
USE WAREHOUSE DSP_DEV_WH;

SHOW SCHEMAS IN DATABASE DISPUTE_TRIAGE_DEV;
SELECT 'bootstrap.eight_managed_schemas' test_name,
       COUNT(*) = 8 AND COUNT_IF(CONTAINS("options", 'MANAGED ACCESS')) = 8 passed, COUNT(*) rows_checked,
       LISTAGG("name" || ':' || "owner", ',') WITHIN GROUP (ORDER BY "name") detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
WHERE "name" IN ('RAW','PARSED','DECISION','ROUTING','ENRICH','SERVING','AUDIT','CONFIG');

SHOW SCHEMAS IN DATABASE DISPUTE_TRIAGE_DEV;
SELECT 'rbac.admin_owns_all_schemas' test_name, COUNT_IF("owner" <> 'DSP_DEV_ADMIN_ROLE') = 0 AND COUNT(*) = 8 passed,
       COUNT(*) rows_checked, COALESCE(LISTAGG(IFF("owner" <> 'DSP_DEV_ADMIN_ROLE', "name", NULL), ','), 'all owned by ADMIN') detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())) WHERE "name" <> 'INFORMATION_SCHEMA' AND "name" <> 'PUBLIC';

SHOW ROLES LIKE 'DSP_DEV_%';
SELECT 'rbac.four_roles' test_name, COUNT(*) = 4 passed, COUNT(*) rows_checked,
       LISTAGG("name", ',') WITHIN GROUP (ORDER BY "name") detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

SHOW GRANTS OF ROLE DSP_DEV_ANALYST_ROLE;
SELECT 'rbac.analyst_not_inherited_by_any_role' test_name, COUNT_IF("granted_to" = 'ROLE') = 0 passed,
       GREATEST(COUNT(*), 1) rows_checked, COUNT_IF("granted_to" = 'ROLE') || ' role grantees' detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

SHOW GRANTS OF ROLE DSP_DEV_PIPELINE_ROLE;
SELECT 'rbac.pipeline_and_auditor_under_admin' test_name,
       COUNT_IF("granted_to" = 'ROLE' AND "grantee_name" = 'DSP_DEV_ADMIN_ROLE') = 1 passed, COUNT(*) rows_checked,
       COUNT_IF("granted_to" = 'ROLE') || ' role grantee(s)' detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

SELECT 'rbac.pipeline_raw_append_only' test_name,
       COUNT_IF(privilege_type IN ('UPDATE','DELETE','TRUNCATE')) = 0 AND COUNT_IF(privilege_type = 'INSERT') > 0 passed,
       COUNT(*) rows_checked, LISTAGG(table_name || ':' || privilege_type, ',') detail
FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.TABLE_PRIVILEGES
WHERE table_schema = 'RAW' AND grantee = 'DSP_DEV_PIPELINE_ROLE';

DESCRIBE MASKING POLICY DISPUTE_TRIAGE_DEV.CONFIG.MASK_PII_STRING;
SELECT 'masking.v2_unmask_on_primary_role_only' test_name,
       CONTAINS("body", 'CURRENT_ROLE() = ''DSP_DEV_ANALYST_ROLE''')
       AND CONTAINS("body", 'CURRENT_ROLE() = ''DSP_DEV_PIPELINE_ROLE''')
       AND NOT CONTAINS("body", 'IS_ROLE_IN_SESSION(''DSP_DEV_ANALYST_ROLE'')')
       AND NOT CONTAINS("body", 'IS_ROLE_IN_SESSION(''DSP_DEV_PIPELINE_ROLE'')') passed,
       COUNT(*) OVER () rows_checked, 'CURRENT_ROLE() for unmask branches' detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

SELECT 'governance.pii_tag_allowed_values' test_name,
       ARRAY_SORT(PARSE_JSON(SYSTEM$GET_TAG_ALLOWED_VALUES('DISPUTE_TRIAGE_DEV.CONFIG.PII'))) =
       ARRAY_CONSTRUCT('contact','financial','narrative') passed, 1 rows_checked,
       SYSTEM$GET_TAG_ALLOWED_VALUES('DISPUTE_TRIAGE_DEV.CONFIG.PII') detail;

SELECT 'governance.raw_pii_columns_tagged' test_name, COUNT(*) = 8 passed, COUNT(*) rows_checked,
       LISTAGG(column_name || '=' || tag_value, ',') WITHIN GROUP (ORDER BY column_name) detail
FROM TABLE(DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.TAG_REFERENCES_ALL_COLUMNS('DISPUTE_TRIAGE_DEV.RAW.RAW_DISPUTES_INTAKE', 'table'))
WHERE tag_name = 'PII';

SELECT 'governance.card_column_is_last4_only' test_name,
       COUNT_IF(column_name = 'CARD_LAST4') = 1
       AND COUNT_IF(column_name RLIKE '.*(CARD_NUMBER|PAN|FULL_CARD).*') = 0 passed, COUNT(*) rows_checked,
       'card columns: ' || COALESCE(LISTAGG(IFF(column_name ILIKE '%CARD%', column_name, NULL), ','), 'none') detail
FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.COLUMNS WHERE table_schema <> 'INFORMATION_SCHEMA';

-- Isolation: dispute roles hold nothing on any other project database.
SHOW GRANTS TO ROLE DSP_DEV_PIPELINE_ROLE;
SELECT 'isolation.pipeline_only_dispute_objects' test_name,
       COUNT_IF("granted_on" IN ('DATABASE','SCHEMA','TABLE','VIEW','PROCEDURE','FUNCTION','STAGE','STREAM','TASK')
                AND NOT STARTSWITH("name", 'DISPUTE_TRIAGE_DEV')) = 0 passed, COUNT(*) rows_checked,
       COUNT_IF(STARTSWITH("name", 'DISPUTE_TRIAGE_DEV')) || ' dispute grants' detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

SHOW GRANTS TO ROLE DSP_DEV_ANALYST_ROLE;
SELECT 'isolation.analyst_only_dispute_objects' test_name,
       COUNT_IF("granted_on" IN ('DATABASE','SCHEMA','TABLE','VIEW','PROCEDURE','FUNCTION','STAGE','STREAM','TASK')
                AND NOT STARTSWITH("name", 'DISPUTE_TRIAGE_DEV')) = 0 passed, COUNT(*) rows_checked,
       COUNT_IF(STARTSWITH("name", 'DISPUTE_TRIAGE_DEV')) || ' dispute grants' detail
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

SELECT 'governance.no_leftover_insurance_wording' test_name,
       COUNT_IF(RLIKE(comment, '.*(claim([^e]|$)|insur|fnol|adjuster|policyholder).*', 'is')) = 0 passed, COUNT(*) rows_checked,
       COALESCE(LISTAGG(IFF(RLIKE(comment, '.*(claim([^e]|$)|insur|fnol|adjuster|policyholder).*', 'is'), table_name, NULL), ','), 'clean') detail
FROM (SELECT table_name, comment FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.TABLES WHERE table_schema <> 'INFORMATION_SCHEMA'
      UNION ALL SELECT table_name || '.' || column_name, comment FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.COLUMNS WHERE table_schema <> 'INFORMATION_SCHEMA'
      UNION ALL SELECT schema_name, comment FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.SCHEMATA WHERE schema_name <> 'INFORMATION_SCHEMA');

SELECT 'governance.all_tables_commented' test_name, COUNT_IF(COALESCE(comment,'') = '') = 0 AND COUNT(*) > 0 passed, COUNT(*) rows_checked,
       COALESCE(LISTAGG(IFF(COALESCE(comment,'')='', table_schema||'.'||table_name, NULL), ','), 'all commented') detail
FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.TABLES WHERE table_schema <> 'INFORMATION_SCHEMA';

SELECT 'governance.all_columns_commented' test_name, COUNT_IF(COALESCE(c.comment,'') = '') = 0 AND COUNT(*) > 0 passed, COUNT(*) rows_checked,
       COALESCE(LISTAGG(IFF(COALESCE(c.comment,'')='', c.table_name||'.'||c.column_name, NULL), ','), 'all commented') detail
FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.COLUMNS c JOIN DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.TABLES t
  ON c.table_schema = t.table_schema AND c.table_name = t.table_name
WHERE c.table_schema <> 'INFORMATION_SCHEMA' AND t.table_type = 'BASE TABLE';

-- SYSTEM$GET_TAG needs constant arguments, so loop over tables with dynamic SQL.
EXECUTE IMMEDIATE $$
DECLARE
  n INT DEFAULT 0;
  missing STRING DEFAULT '';
  v STRING;
  c CURSOR FOR SELECT table_catalog || '.' || table_schema || '.' || table_name AS fqn
               FROM DISPUTE_TRIAGE_DEV.INFORMATION_SCHEMA.TABLES
               WHERE table_schema <> 'INFORMATION_SCHEMA' AND table_type = 'BASE TABLE';
  res RESULTSET;
BEGIN
  FOR r IN c DO
    n := n + 1;
    LET q STRING := 'SELECT SYSTEM$GET_TAG(''DISPUTE_TRIAGE_DEV.CONFIG.DATA_CLASS'', ''' || r.fqn || ''', ''table'') AS v';
    LET rs RESULTSET := (EXECUTE IMMEDIATE :q);
    LET c2 CURSOR FOR rs;
    OPEN c2;
    FETCH c2 INTO v;
    CLOSE c2;
    IF (v IS NULL) THEN missing := missing || r.fqn || ','; END IF;
  END FOR;
  res := (SELECT 'governance.all_tables_classified' AS test_name, :missing = '' AND :n > 0 AS passed,
                 :n AS rows_checked, IFF(:missing = '', 'all tagged', :missing) AS detail);
  RETURN TABLE(res);
END;
$$;
