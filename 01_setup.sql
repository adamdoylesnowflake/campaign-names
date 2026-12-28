-- =============================================================================
-- 01_setup.sql
-- One-time setup: target table, secrets, network rule, external access integration.
-- Replace the <PLACEHOLDERS> and the database/schema/role names to match your environment.
-- =============================================================================

USE ROLE ACCOUNTADMIN;  -- or a role with CREATE INTEGRATION
USE DATABASE LINKEDIN_DB;   -- database where the Openflow connector lands data
USE SCHEMA LINKEDIN_ADS;

-- -----------------------------------------------------------------------------
-- Lookup table for campaign attributes
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS LINKEDIN_CAMPAIGNS (
    CAMPAIGN_ID          NUMBER        NOT NULL,
    CAMPAIGN_URN         VARCHAR,          -- urn:li:sponsoredCampaign:<id>
    CAMPAIGN_NAME        VARCHAR,
    AD_ACCOUNT_ID        NUMBER,
    CAMPAIGN_GROUP_URN   VARCHAR,
    STATUS               VARCHAR,
    TYPE                 VARCHAR,
    OBJECTIVE_TYPE       VARCHAR,
    COST_TYPE            VARCHAR,
    RUN_SCHEDULE_START   TIMESTAMP_NTZ,
    RUN_SCHEDULE_END     TIMESTAMP_NTZ,
    LAST_MODIFIED_AT     TIMESTAMP_NTZ,
    RAW                  VARIANT,          -- full API payload for anything not flattened
    LOADED_AT            TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
    CONSTRAINT PK_LINKEDIN_CAMPAIGNS PRIMARY KEY (CAMPAIGN_ID)
);

-- -----------------------------------------------------------------------------
-- Secrets (reuse the same LinkedIn OAuth app the Openflow connector uses).
-- The procedure exchanges the refresh token for a short-lived access token on
-- every run, so nothing needs to be rotated until the refresh token expires
-- (LinkedIn refresh tokens are valid for 365 days).
-- If these secrets already exist, skip this block and update the names in
-- 02_procedure.sql instead.
-- -----------------------------------------------------------------------------
CREATE SECRET IF NOT EXISTS LINKEDIN_CLIENT_ID
    TYPE = GENERIC_STRING
    SECRET_STRING = '<LINKEDIN_CLIENT_ID>';

CREATE SECRET IF NOT EXISTS LINKEDIN_CLIENT_SECRET
    TYPE = GENERIC_STRING
    SECRET_STRING = '<LINKEDIN_CLIENT_SECRET>';

CREATE SECRET IF NOT EXISTS LINKEDIN_REFRESH_TOKEN
    TYPE = GENERIC_STRING
    SECRET_STRING = '<LINKEDIN_REFRESH_TOKEN>';

-- -----------------------------------------------------------------------------
-- Network egress: api.linkedin.com (REST API) and www.linkedin.com (OAuth token)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE NETWORK RULE LINKEDIN_API_NETWORK_RULE
    MODE = EGRESS
    TYPE = HOST_PORT
    VALUE_LIST = ('api.linkedin.com:443', 'www.linkedin.com:443');

CREATE OR REPLACE EXTERNAL ACCESS INTEGRATION LINKEDIN_API_EAI
    ALLOWED_NETWORK_RULES = (LINKEDIN_API_NETWORK_RULE)
    ALLOWED_AUTHENTICATION_SECRETS = (LINKEDIN_CLIENT_ID, LINKEDIN_CLIENT_SECRET, LINKEDIN_REFRESH_TOKEN)
    ENABLED = TRUE;

-- Grant to the role that will own the procedure and task
GRANT USAGE ON INTEGRATION LINKEDIN_API_EAI TO ROLE LINKEDIN_ETL_ROLE;
GRANT READ ON SECRET LINKEDIN_CLIENT_ID     TO ROLE LINKEDIN_ETL_ROLE;
GRANT READ ON SECRET LINKEDIN_CLIENT_SECRET TO ROLE LINKEDIN_ETL_ROLE;
GRANT READ ON SECRET LINKEDIN_REFRESH_TOKEN TO ROLE LINKEDIN_ETL_ROLE;
GRANT EXECUTE TASK ON ACCOUNT TO ROLE LINKEDIN_ETL_ROLE;
