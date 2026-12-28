-- =============================================================================
-- 05_cortex_enrichment.sql (optional)
-- Enrich call transcripts with Cortex AI SQL functions. Only useful if CTM
-- transcription is enabled on GEHA's account. Transcripts may be PHI; keep this
-- table under the same access controls as CTM_CALLS.
-- =============================================================================

USE ROLE CTM_INGEST_ROLE;
USE WAREHOUSE CTM_WH;

CREATE OR REPLACE DYNAMIC TABLE CTM_DB.CURATED.CTM_CALL_INSIGHTS
    TARGET_LAG = '1 day'      -- Cortex calls are billed per token; refresh sparingly
    WAREHOUSE = CTM_WH
AS
SELECT
    CALL_ID,
    CALLED_AT,
    SNOWFLAKE.CORTEX.SENTIMENT(TRANSCRIPT)                     AS SENTIMENT_SCORE,  -- -1 to 1
    SNOWFLAKE.CORTEX.SUMMARIZE(TRANSCRIPT)                     AS SUMMARY,
    AI_CLASSIFY(TRANSCRIPT,
        ['Enrollment', 'Claims', 'Billing', 'Provider search', 'Other']):labels[0]::VARCHAR
                                                               AS CALL_REASON
FROM CTM_DB.CURATED.CTM_CALLS
WHERE TRANSCRIPT IS NOT NULL;
