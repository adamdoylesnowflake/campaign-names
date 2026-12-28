-- =============================================================================
-- 02_procedure.sql
-- Python stored procedure: pulls calls from the CTM REST API incrementally and
-- lands each call as raw JSON in CTM_CALLS_RAW (bronze).
--
-- Usage:
--   CALL CTM_LOAD_CALLS(ARRAY_CONSTRUCT('<CTM_ACCOUNT_ID>'));            -- incremental
--   CALL CTM_LOAD_CALLS(ARRAY_CONSTRUCT('<CTM_ACCOUNT_ID>'), 2, '2026-01-01'); -- backfill
-- =============================================================================

USE ROLE CTM_INGEST_ROLE;
USE WAREHOUSE CTM_WH;
USE SCHEMA CTM_DB.RAW;

CREATE OR REPLACE PROCEDURE CTM_LOAD_CALLS(
    ACCOUNT_IDS   ARRAY,
    OVERLAP_DAYS  NUMBER  DEFAULT 2,      -- re-pull recent days to catch late updates
    START_DATE    VARCHAR DEFAULT NULL    -- 'YYYY-MM-DD'; overrides the control table
)
RETURNS VARCHAR
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python', 'requests')
HANDLER = 'main'
EXTERNAL_ACCESS_INTEGRATIONS = (CTM_API_EAI)
SECRETS = ('ctm' = CTM_API_CREDENTIALS)
EXECUTE AS OWNER
AS
$$
import json
import time
import uuid
from datetime import date, timedelta

import _snowflake
import requests
from snowflake.snowpark.types import StructType, StructField, StringType

API_BASE = "https://api.calltrackingmetrics.com/api/v1"
PER_PAGE = 100
DEFAULT_LOOKBACK_DAYS = 30   # first run for an account with no control row
MAX_ATTEMPTS = 6


def build_http():
    creds = _snowflake.get_username_password("ctm")
    http = requests.Session()
    http.auth = (creds.username, creds.password)   # HTTP Basic auth
    http.headers.update({"Accept": "application/json"})
    return http


def get_json(http, url, params=None):
    """GET with exponential backoff on 429 / 5xx, honouring Retry-After."""
    for attempt in range(MAX_ATTEMPTS):
        resp = http.get(url, params=params, timeout=60)
        if resp.status_code in (429, 500, 502, 503, 504) and attempt < MAX_ATTEMPTS - 1:
            retry_after = resp.headers.get("Retry-After")
            time.sleep(int(retry_after) if retry_after and retry_after.isdigit() else 2 ** attempt)
            continue
        resp.raise_for_status()
        return resp.json()


def fetch_calls(http, account_id, start_date, end_date):
    """Yield every call for the date range, following all pages."""
    url = f"{API_BASE}/accounts/{account_id}/calls.json"
    page = 1
    while True:
        body = get_json(http, url, params={
            "start_date": start_date,
            "end_date": end_date,
            "per_page": PER_PAGE,
            "page": page,
        })
        for call in body.get("calls", []):
            yield call
        total_pages = body.get("total_pages") or 1
        if page >= total_pages or not body.get("calls"):
            break
        page += 1


def get_start_date(session, account_id, overlap_days):
    rows = session.sql(
        "SELECT LAST_LOADED_DATE FROM CTM_LOAD_CONTROL WHERE ACCOUNT_ID = ?",
        params=[account_id],
    ).collect()
    if rows and rows[0][0]:
        return rows[0][0] - timedelta(days=overlap_days)
    return date.today() - timedelta(days=DEFAULT_LOOKBACK_DAYS)


SCHEMA = StructType([
    StructField("RECORD", StringType()),
    StructField("ACCOUNT_ID", StringType()),
    StructField("ENDPOINT", StringType()),
    StructField("BATCH_ID", StringType()),
])


def main(session, account_ids, overlap_days, start_date_override):
    http = build_http()
    end_date = date.today()
    summary = []

    for account_id in account_ids:
        account_id = str(account_id)
        batch_id = str(uuid.uuid4())
        start = (date.fromisoformat(start_date_override) if start_date_override
                 else get_start_date(session, account_id, int(overlap_days)))
        endpoint = f"/accounts/{account_id}/calls.json"

        rows = [(json.dumps(c), account_id, endpoint, batch_id)
                for c in fetch_calls(http, account_id, start.isoformat(), end_date.isoformat())]

        if rows:
            session.create_dataframe(rows, schema=SCHEMA) \
                .write.mode("overwrite").save_as_table("CTM_CALLS_STAGE", table_type="temporary")
            session.sql("""
                INSERT INTO CTM_CALLS_RAW (RECORD, ACCOUNT_ID, ENDPOINT, BATCH_ID, LOAD_TS)
                SELECT PARSE_JSON(RECORD), ACCOUNT_ID, ENDPOINT, BATCH_ID, CURRENT_TIMESTAMP()
                FROM CTM_CALLS_STAGE
            """).collect()

        # Advance the watermark only after the batch landed successfully
        session.sql("""
            MERGE INTO CTM_LOAD_CONTROL t
            USING (SELECT ? AS ACCOUNT_ID, ?::DATE AS D, ? AS B, ? AS N) s
            ON t.ACCOUNT_ID = s.ACCOUNT_ID
            WHEN MATCHED THEN UPDATE SET LAST_LOADED_DATE = s.D, LAST_RUN_TS = CURRENT_TIMESTAMP(),
                                         LAST_BATCH_ID = s.B, LAST_ROW_COUNT = s.N
            WHEN NOT MATCHED THEN INSERT (ACCOUNT_ID, LAST_LOADED_DATE, LAST_RUN_TS, LAST_BATCH_ID, LAST_ROW_COUNT)
                                  VALUES (s.ACCOUNT_ID, s.D, CURRENT_TIMESTAMP(), s.B, s.N)
        """, params=[account_id, end_date.isoformat(), batch_id, len(rows)]).collect()

        summary.append(f"{account_id}: {len(rows)} calls ({start} to {end_date})")

    return "; ".join(summary)
$$;
