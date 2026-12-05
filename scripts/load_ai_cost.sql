-- =============================================================================
-- scripts/load_ai_cost.sql
-- Purpose : Copy dispute-project AI spend (query tag dsp:*) from ACCOUNT_USAGE into
--           DISPUTE_TRIAGE_DEV.AUDIT.AI_COST_DAILY for the dashboard (V_DASH_AI_COST).
--           ACCOUNT_USAGE needs ACCOUNTADMIN (or IMPORTED PRIVILEGES on SNOWFLAKE).
--           To schedule it, grant SNOWFLAKE.USAGE_VIEWER to a dedicated role first.
-- Idempotent: MERGE on (usage_date, function_name); last 35 days are refreshed.
-- Run as  : ACCOUNTADMIN
-- You should see: rows inserted/updated, one per day x function.
-- =============================================================================
USE ROLE ACCOUNTADMIN;
USE WAREHOUSE DSP_DEV_WH;
MERGE INTO DISPUTE_TRIAGE_DEV.AUDIT.AI_COST_DAILY t
USING (
  WITH h AS (
    SELECT h.*, ROW_NUMBER() OVER (ORDER BY h.start_time, h.query_id, h.function_name) rid
    FROM SNOWFLAKE.ACCOUNT_USAGE.CORTEX_AI_FUNCTIONS_USAGE_HISTORY h
    WHERE h.query_tag ILIKE 'dsp:%' AND h.start_time >= DATEADD(day, -35, CURRENT_TIMESTAMP())),
  tok AS (SELECT rid, SUM(m.value:value::NUMBER) tokens FROM h, LATERAL FLATTEN(h.metrics) m GROUP BY rid)
  SELECT h.start_time::DATE usage_date, h.function_name, MAX(NULLIF(h.model_name, '')) model_name,
         COUNT(DISTINCT h.query_id) queries, SUM(tok.tokens) tokens, SUM(h.credits) credits
  FROM h LEFT JOIN tok ON tok.rid = h.rid
  GROUP BY 1, 2) s
ON t.usage_date = s.usage_date AND t.function_name = s.function_name
WHEN MATCHED THEN UPDATE SET model_name = s.model_name, queries = s.queries, tokens = s.tokens, credits = s.credits,
                             loaded_at = CURRENT_TIMESTAMP()
WHEN NOT MATCHED THEN INSERT (usage_date, function_name, model_name, queries, tokens, credits)
                      VALUES (s.usage_date, s.function_name, s.model_name, s.queries, s.tokens, s.credits);
