-- =============================================================================
-- 03_task_and_view.sql
-- Schedule the sync and expose a "metrics + campaign names" view.
-- =============================================================================

USE ROLE LINKEDIN_ETL_ROLE;
USE DATABASE LINKEDIN_DB;
USE SCHEMA LINKEDIN_ADS;

-- -----------------------------------------------------------------------------
-- Daily refresh (campaign names change rarely). Adjust the schedule to match
-- the Openflow connector's ingestion cadence if desired.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TASK SYNC_LINKEDIN_CAMPAIGNS_TASK
    WAREHOUSE = LINKEDIN_WH           -- or omit to use serverless tasks
    SCHEDULE = 'USING CRON 0 5 * * * America/Chicago'
    COMMENT = 'Refresh LinkedIn campaign names from the adCampaigns REST API'
AS
    CALL SYNC_LINKEDIN_CAMPAIGNS(ARRAY_CONSTRUCT('<AD_ACCOUNT_ID_1>', '<AD_ACCOUNT_ID_2>'));

ALTER TASK SYNC_LINKEDIN_CAMPAIGNS_TASK RESUME;

-- Run once now to populate the table:
EXECUTE TASK SYNC_LINKEDIN_CAMPAIGNS_TASK;
-- or: CALL SYNC_LINKEDIN_CAMPAIGNS(ARRAY_CONSTRUCT('<AD_ACCOUNT_ID_1>'));

-- Check run history:
-- SELECT * FROM TABLE(INFORMATION_SCHEMA.TASK_HISTORY(TASK_NAME => 'SYNC_LINKEDIN_CAMPAIGNS_TASK'))
-- ORDER BY SCHEDULED_TIME DESC;

-- -----------------------------------------------------------------------------
-- Join view. Replace <CONNECTOR_REPORT_TABLE> with the table the Openflow
-- connector writes for the campaign-pivoted report.
-- pivotValues contains URNs such as 'urn:li:sponsoredCampaign:123456'; we strip
-- the numeric ID off the end. Check the column's type in your table first:
--   * if it is an ARRAY/VARIANT, use PIVOTVALUES[0]::STRING
--   * if it is a plain string, use PIVOTVALUES directly
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW LINKEDIN_CAMPAIGN_METRICS_V AS
SELECT
    c.CAMPAIGN_NAME,
    c.STATUS              AS CAMPAIGN_STATUS,
    c.CAMPAIGN_GROUP_URN,
    m.*
FROM <CONNECTOR_REPORT_TABLE> m
LEFT JOIN LINKEDIN_CAMPAIGNS c
    ON c.CAMPAIGN_ID = TRY_TO_NUMBER(SPLIT_PART(m.PIVOTVALUES[0]::STRING, ':', -1));

-- Sanity check: metrics rows whose campaign has no name yet
-- SELECT COUNT(*) FROM LINKEDIN_CAMPAIGN_METRICS_V WHERE CAMPAIGN_NAME IS NULL;
