-- =============================================================================
-- 02_procedure.sql
-- Python stored procedure that pulls campaigns from the LinkedIn Campaign
-- Management API (adCampaigns search finder) and MERGEs them into
-- LINKEDIN_CAMPAIGNS.
--
-- Usage:
--   CALL SYNC_LINKEDIN_CAMPAIGNS(ARRAY_CONSTRUCT('123456789', '987654321'));
-- =============================================================================

USE ROLE LINKEDIN_ETL_ROLE;
USE DATABASE LINKEDIN_DB;
USE SCHEMA LINKEDIN_ADS;

CREATE OR REPLACE PROCEDURE SYNC_LINKEDIN_CAMPAIGNS(
    AD_ACCOUNT_IDS ARRAY,
    LINKEDIN_VERSION VARCHAR DEFAULT '202611'   -- YYYYMM; LinkedIn sunsets versions ~12 months after release
)
RETURNS VARCHAR
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python', 'requests')
HANDLER = 'main'
EXTERNAL_ACCESS_INTEGRATIONS = (LINKEDIN_API_EAI)
SECRETS = (
    'client_id'     = LINKEDIN_CLIENT_ID,
    'client_secret' = LINKEDIN_CLIENT_SECRET,
    'refresh_token' = LINKEDIN_REFRESH_TOKEN
)
EXECUTE AS OWNER
AS
$$
import json
import time
from datetime import datetime, timezone

import _snowflake
import requests
from snowflake.snowpark.types import StructType, StructField, StringType, LongType

TOKEN_URL = "https://www.linkedin.com/oauth/v2/accessToken"
API_BASE = "https://api.linkedin.com/rest"
PAGE_SIZE = 1000  # max allowed by adCampaigns search

# Include every status; otherwise archived/completed campaigns that still have
# historical metrics would be missing names.
ALL_STATUSES = [
    "ACTIVE", "PAUSED", "ARCHIVED", "COMPLETED", "CANCELED",
    "DRAFT", "PENDING_DELETION", "REMOVED",
]


def get_access_token():
    """Exchange the stored refresh token for a short-lived access token."""
    resp = requests.post(
        TOKEN_URL,
        data={
            "grant_type": "refresh_token",
            "refresh_token": _snowflake.get_generic_secret_string("refresh_token"),
            "client_id": _snowflake.get_generic_secret_string("client_id"),
            "client_secret": _snowflake.get_generic_secret_string("client_secret"),
        },
        timeout=30,
    )
    resp.raise_for_status()
    return resp.json()["access_token"]


def request_with_retry(session, url, max_attempts=5):
    """GET with simple exponential backoff on throttling / transient errors."""
    for attempt in range(max_attempts):
        resp = session.get(url, timeout=60)
        if resp.status_code in (429, 500, 502, 503, 504) and attempt < max_attempts - 1:
            time.sleep(2 ** attempt)
            continue
        resp.raise_for_status()
        return resp.json()


def fetch_campaigns(http, account_id):
    """Page through /adAccounts/{id}/adCampaigns?q=search using cursor pagination."""
    # Rest.li 2.0 syntax; the parentheses/commas/colons must NOT be URL-encoded,
    # which is why the query string is built by hand instead of via params=.
    search = "(status:(values:List({})))".format(",".join(ALL_STATUSES))
    base_url = (
        f"{API_BASE}/adAccounts/{account_id}/adCampaigns"
        f"?q=search&search={search}&pageSize={PAGE_SIZE}"
    )

    page_token = None
    while True:
        url = base_url + (f"&pageToken={requests.utils.quote(page_token)}" if page_token else "")
        body = request_with_retry(http, url)
        for element in body.get("elements", []):
            yield element
        page_token = body.get("metadata", {}).get("nextPageToken")
        if not page_token:
            break


def epoch_ms_to_str(value):
    if value is None:
        return None
    return datetime.fromtimestamp(value / 1000, tz=timezone.utc).strftime("%Y-%m-%d %H:%M:%S")


def to_row(c, account_id):
    run = c.get("runSchedule") or {}
    audit = (c.get("changeAuditStamps") or {}).get("lastModified") or {}
    return (
        int(c["id"]),
        f"urn:li:sponsoredCampaign:{c['id']}",
        c.get("name"),
        int(account_id),
        c.get("campaignGroup"),
        c.get("status"),
        c.get("type"),
        c.get("objectiveType"),
        c.get("costType"),
        epoch_ms_to_str(run.get("start")),
        epoch_ms_to_str(run.get("end")),
        epoch_ms_to_str(audit.get("time")),
        json.dumps(c),
    )


SCHEMA = StructType([
    StructField("CAMPAIGN_ID", LongType()),
    StructField("CAMPAIGN_URN", StringType()),
    StructField("CAMPAIGN_NAME", StringType()),
    StructField("AD_ACCOUNT_ID", LongType()),
    StructField("CAMPAIGN_GROUP_URN", StringType()),
    StructField("STATUS", StringType()),
    StructField("TYPE", StringType()),
    StructField("OBJECTIVE_TYPE", StringType()),
    StructField("COST_TYPE", StringType()),
    StructField("RUN_SCHEDULE_START", StringType()),
    StructField("RUN_SCHEDULE_END", StringType()),
    StructField("LAST_MODIFIED_AT", StringType()),
    StructField("RAW", StringType()),
])


def main(session, ad_account_ids, linkedin_version):
    if not ad_account_ids:
        return "No ad account IDs supplied."

    http = requests.Session()
    http.headers.update({
        "Authorization": f"Bearer {get_access_token()}",
        "LinkedIn-Version": linkedin_version,
        "X-Restli-Protocol-Version": "2.0.0",
    })

    rows = []
    for account_id in ad_account_ids:
        account_id = str(account_id).split(":")[-1]  # accept '123' or 'urn:li:sponsoredAccount:123'
        rows.extend(to_row(c, account_id) for c in fetch_campaigns(http, account_id))

    if not rows:
        return "0 campaigns returned from LinkedIn."

    session.create_dataframe(rows, schema=SCHEMA) \
        .write.mode("overwrite").save_as_table("LINKEDIN_CAMPAIGNS_STAGE", table_type="temporary")

    session.sql("""
        MERGE INTO LINKEDIN_CAMPAIGNS t
        USING (
            SELECT CAMPAIGN_ID, CAMPAIGN_URN, CAMPAIGN_NAME, AD_ACCOUNT_ID, CAMPAIGN_GROUP_URN,
                   STATUS, TYPE, OBJECTIVE_TYPE, COST_TYPE,
                   TRY_TO_TIMESTAMP_NTZ(RUN_SCHEDULE_START) AS RUN_SCHEDULE_START,
                   TRY_TO_TIMESTAMP_NTZ(RUN_SCHEDULE_END)   AS RUN_SCHEDULE_END,
                   TRY_TO_TIMESTAMP_NTZ(LAST_MODIFIED_AT)   AS LAST_MODIFIED_AT,
                   PARSE_JSON(RAW) AS RAW
            FROM LINKEDIN_CAMPAIGNS_STAGE
        ) s
        ON t.CAMPAIGN_ID = s.CAMPAIGN_ID
        WHEN MATCHED THEN UPDATE SET
            CAMPAIGN_URN = s.CAMPAIGN_URN, CAMPAIGN_NAME = s.CAMPAIGN_NAME,
            AD_ACCOUNT_ID = s.AD_ACCOUNT_ID, CAMPAIGN_GROUP_URN = s.CAMPAIGN_GROUP_URN,
            STATUS = s.STATUS, TYPE = s.TYPE, OBJECTIVE_TYPE = s.OBJECTIVE_TYPE,
            COST_TYPE = s.COST_TYPE, RUN_SCHEDULE_START = s.RUN_SCHEDULE_START,
            RUN_SCHEDULE_END = s.RUN_SCHEDULE_END, LAST_MODIFIED_AT = s.LAST_MODIFIED_AT,
            RAW = s.RAW, LOADED_AT = CURRENT_TIMESTAMP()
        WHEN NOT MATCHED THEN INSERT
            (CAMPAIGN_ID, CAMPAIGN_URN, CAMPAIGN_NAME, AD_ACCOUNT_ID, CAMPAIGN_GROUP_URN,
             STATUS, TYPE, OBJECTIVE_TYPE, COST_TYPE, RUN_SCHEDULE_START, RUN_SCHEDULE_END,
             LAST_MODIFIED_AT, RAW, LOADED_AT)
        VALUES
            (s.CAMPAIGN_ID, s.CAMPAIGN_URN, s.CAMPAIGN_NAME, s.AD_ACCOUNT_ID, s.CAMPAIGN_GROUP_URN,
             s.STATUS, s.TYPE, s.OBJECTIVE_TYPE, s.COST_TYPE, s.RUN_SCHEDULE_START, s.RUN_SCHEDULE_END,
             s.LAST_MODIFIED_AT, s.RAW, CURRENT_TIMESTAMP())
    """).collect()

    return f"Merged {len(rows)} campaigns from {len(ad_account_ids)} ad account(s)."
$$;
