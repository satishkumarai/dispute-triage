-- =============================================================================
-- tests/smoke/decision_probe.sql   (1 AI call - run manually, not in CI)
-- Purpose : Confirm snowflake-decision is reachable and the response shape is
--           unchanged for choice / score / noul.
-- You should see: one row, all *_OK = TRUE.
-- Run as  : DSP_DEV_PIPELINE_ROLE (holds USE AI FUNCTIONS).
-- =============================================================================
USE ROLE DSP_DEV_PIPELINE_ROLE;
USE WAREHOUSE DSP_DEV_WH;
ALTER SESSION SET QUERY_TAG = 'dsp:probe';
WITH r AS (
  SELECT PARSE_JSON(AI_COMPLETE(model => 'snowflake-decision', prompt => TO_JSON({
    'state': 'I was charged twice for one coffee. I still have the receipt.',
    'questions': {
      'c': {'type':'choice','instructions':'Dispute reason','criteria':{'duplicate_charge':'Charged twice','not_received':'Never delivered'}},
      's': {'type':'score','instructions':'Complexity','criteria':['Low','Mid','High']},
      'n': {'type':'noul','instructions':'The customer mentions financial hardship'}}}))) d)
SELECT d:answers:c:choice::STRING IN ('duplicate_charge','not_received')         AS choice_ok,
       d:answers:c:confidence IS NOT NULL                          AS choice_conf_ok,
       d:answers:s:score::FLOAT BETWEEN 0 AND 2                    AS score_ok,
       d:answers:s:probabilities:"0" IS NOT NULL                   AS score_probs_ok,
       d:answers:n:noul::FLOAT BETWEEN 0 AND 1                     AS noul_ok,
       d:answers:n:confidence IS NULL                              AS noul_has_no_conf,
       d                                                           AS raw
FROM r;
