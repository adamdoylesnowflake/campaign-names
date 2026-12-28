-- =============================================================================
-- 03_task_and_models.sql
-- Schedule the load, then model raw JSON into curated Dynamic Tables.
-- Field names below follow CTM's call JSON; verify against a sample payload
-- (SELECT RECORD FROM CTM_DB.RAW.CTM_CALLS_RAW LIMIT 5) and adjust as needed.
-- =============================================================================

USE ROLE CTM_INGEST_ROLE;
USE WAREHOUSE CTM_WH;

-- -----------------------------------------------------------------------------
-- Task: hourly incremental load
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TASK CTM_DB.RAW.CTM_LOAD_CALLS_TASK
    WAREHOUSE = CTM_WH
    SCHEDULE = 'USING CRON 0 * * * * America/Chicago'
    COMMENT = 'Incremental pull of CallTrackingMetrics calls'
AS
    CALL CTM_DB.RAW.CTM_LOAD_CALLS(ARRAY_CONSTRUCT('<CTM_ACCOUNT_ID>'));

ALTER TASK CTM_DB.RAW.CTM_LOAD_CALLS_TASK RESUME;

-- Optional one-time backfill:
-- CALL CTM_DB.RAW.CTM_LOAD_CALLS(ARRAY_CONSTRUCT('<CTM_ACCOUNT_ID>'), 0, '2026-01-01');

-- -----------------------------------------------------------------------------
-- Silver: typed, de-duplicated calls (latest load of each call wins)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE DYNAMIC TABLE CTM_DB.CURATED.CTM_CALLS
    TARGET_LAG = '1 hour'
    WAREHOUSE = CTM_WH
AS
SELECT
    RECORD:id::NUMBER                         AS CALL_ID,
    RECORD:sid::VARCHAR                       AS CALL_SID,
    ACCOUNT_ID,
    TRY_TO_TIMESTAMP_TZ(RECORD:called_at::VARCHAR) AS CALLED_AT,
    RECORD:direction::VARCHAR                 AS DIRECTION,
    RECORD:duration::NUMBER                   AS DURATION_SEC,
    RECORD:talk_time::NUMBER                  AS TALK_TIME_SEC,
    RECORD:ring_time::NUMBER                  AS RING_TIME_SEC,
    RECORD:status::VARCHAR                    AS STATUS,
    RECORD:source::VARCHAR                    AS TRACKING_SOURCE,
    RECORD:tracking_number::VARCHAR           AS TRACKING_NUMBER,
    RECORD:business_number::VARCHAR           AS BUSINESS_NUMBER,
    RECORD:caller_number::VARCHAR             AS CALLER_NUMBER,     -- PII
    RECORD:name::VARCHAR                      AS CALLER_NAME,       -- PII
    RECORD:city::VARCHAR                      AS CALLER_CITY,
    RECORD:state::VARCHAR                     AS CALLER_STATE,
    RECORD:country::VARCHAR                   AS CALLER_COUNTRY,
    RECORD:audio::VARCHAR                     AS RECORDING_URL,     -- PHI risk
    RECORD:transcription_text::VARCHAR        AS TRANSCRIPT,        -- PHI risk
    RECORD:custom_fields                      AS CUSTOM_FIELDS,
    RECORD                                    AS RAW_RECORD,
    LOAD_TS
FROM CTM_DB.RAW.CTM_CALLS_RAW
QUALIFY ROW_NUMBER() OVER (PARTITION BY RECORD:id ORDER BY LOAD_TS DESC) = 1;

-- -----------------------------------------------------------------------------
-- Silver: one row per call tag (LATERAL FLATTEN of the tag array)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE DYNAMIC TABLE CTM_DB.CURATED.CTM_CALL_TAGS
    TARGET_LAG = '1 hour'
    WAREHOUSE = CTM_WH
AS
SELECT c.CALL_ID, t.value::VARCHAR AS TAG
FROM CTM_DB.CURATED.CTM_CALLS c,
     LATERAL FLATTEN(INPUT => c.RAW_RECORD:tag_list) t;

-- -----------------------------------------------------------------------------
-- Silver: one row per custom field (key/value)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE DYNAMIC TABLE CTM_DB.CURATED.CTM_CALL_CUSTOM_FIELDS
    TARGET_LAG = '1 hour'
    WAREHOUSE = CTM_WH
AS
SELECT c.CALL_ID, f.key AS FIELD_NAME, f.value::VARCHAR AS FIELD_VALUE
FROM CTM_DB.CURATED.CTM_CALLS c,
     LATERAL FLATTEN(INPUT => c.CUSTOM_FIELDS) f;

-- -----------------------------------------------------------------------------
-- Gold: daily call summary by tracking source
-- -----------------------------------------------------------------------------
CREATE OR REPLACE DYNAMIC TABLE CTM_DB.CURATED.CTM_DAILY_SOURCE_SUMMARY
    TARGET_LAG = '1 hour'
    WAREHOUSE = CTM_WH
AS
SELECT
    CALLED_AT::DATE                  AS CALL_DATE,
    TRACKING_SOURCE,
    COUNT(*)                         AS CALLS,
    COUNT_IF(TALK_TIME_SEC > 0)      AS ANSWERED_CALLS,
    AVG(TALK_TIME_SEC)               AS AVG_TALK_TIME_SEC,
    SUM(DURATION_SEC) / 60           AS TOTAL_MINUTES
FROM CTM_DB.CURATED.CTM_CALLS
GROUP BY 1, 2;
