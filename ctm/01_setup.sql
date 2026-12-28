-- =============================================================================
-- 01_setup.sql
-- One-time setup for loading CallTrackingMetrics (CTM) call data into Snowflake.
-- Replace <PLACEHOLDERS> and database/schema/role/warehouse names as needed.
-- =============================================================================

USE ROLE ACCOUNTADMIN;  -- or a role with CREATE INTEGRATION
CREATE DATABASE IF NOT EXISTS CTM_DB;
CREATE SCHEMA IF NOT EXISTS CTM_DB.RAW;      -- bronze: ingestion role only
CREATE SCHEMA IF NOT EXISTS CTM_DB.CURATED;  -- silver/gold: analysts

CREATE WAREHOUSE IF NOT EXISTS CTM_WH
    WAREHOUSE_SIZE = XSMALL AUTO_SUSPEND = 60 AUTO_RESUME = TRUE INITIALLY_SUSPENDED = TRUE;

USE SCHEMA CTM_DB.RAW;

-- -----------------------------------------------------------------------------
-- Bronze: one row per API record, untouched JSON + load metadata
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS CTM_CALLS_RAW (
    RECORD      VARIANT,
    ACCOUNT_ID  VARCHAR,
    ENDPOINT    VARCHAR,
    BATCH_ID    VARCHAR,
    LOAD_TS     TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

-- -----------------------------------------------------------------------------
-- Control table: high-water mark per account for incremental loads
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS CTM_LOAD_CONTROL (
    ACCOUNT_ID       VARCHAR PRIMARY KEY,
    LAST_LOADED_DATE DATE,        -- last end_date successfully pulled
    LAST_RUN_TS      TIMESTAMP_NTZ,
    LAST_BATCH_ID    VARCHAR,
    LAST_ROW_COUNT   NUMBER
);

-- -----------------------------------------------------------------------------
-- Secrets: CTM uses HTTP Basic auth with an API access key + secret key.
-- Use account-level keys, or agency-level keys to read multiple sub-accounts.
-- -----------------------------------------------------------------------------
CREATE SECRET IF NOT EXISTS CTM_API_CREDENTIALS
    TYPE = PASSWORD
    USERNAME = '<CTM_ACCESS_KEY>'
    PASSWORD = '<CTM_SECRET_KEY>';

-- -----------------------------------------------------------------------------
-- Network egress to the CTM API
-- -----------------------------------------------------------------------------
CREATE OR REPLACE NETWORK RULE CTM_API_NETWORK_RULE
    MODE = EGRESS
    TYPE = HOST_PORT
    VALUE_LIST = ('api.calltrackingmetrics.com:443');

CREATE OR REPLACE EXTERNAL ACCESS INTEGRATION CTM_API_EAI
    ALLOWED_NETWORK_RULES = (CTM_API_NETWORK_RULE)
    ALLOWED_AUTHENTICATION_SECRETS = (CTM_API_CREDENTIALS)
    ENABLED = TRUE;

-- -----------------------------------------------------------------------------
-- Roles: raw data restricted to the ingestion role
-- -----------------------------------------------------------------------------
CREATE ROLE IF NOT EXISTS CTM_INGEST_ROLE;
CREATE ROLE IF NOT EXISTS CTM_ANALYST_ROLE;

GRANT USAGE ON WAREHOUSE CTM_WH TO ROLE CTM_INGEST_ROLE;
GRANT USAGE ON WAREHOUSE CTM_WH TO ROLE CTM_ANALYST_ROLE;
GRANT USAGE ON DATABASE CTM_DB TO ROLE CTM_INGEST_ROLE;
GRANT USAGE ON DATABASE CTM_DB TO ROLE CTM_ANALYST_ROLE;
GRANT ALL ON SCHEMA CTM_DB.RAW     TO ROLE CTM_INGEST_ROLE;
GRANT ALL ON SCHEMA CTM_DB.CURATED TO ROLE CTM_INGEST_ROLE;
GRANT ALL ON ALL TABLES IN SCHEMA CTM_DB.RAW TO ROLE CTM_INGEST_ROLE;
GRANT USAGE ON SCHEMA CTM_DB.CURATED TO ROLE CTM_ANALYST_ROLE;
-- Analyst SELECT grants are made explicitly in 04_governance.sql (not via
-- FUTURE grants) so the unmasked RAW_RECORD column is never exposed.

GRANT USAGE ON INTEGRATION CTM_API_EAI TO ROLE CTM_INGEST_ROLE;
GRANT READ ON SECRET CTM_API_CREDENTIALS TO ROLE CTM_INGEST_ROLE;
GRANT EXECUTE TASK ON ACCOUNT TO ROLE CTM_INGEST_ROLE;
