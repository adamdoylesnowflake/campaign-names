# CallTrackingMetrics → Snowflake (sample)

This sample pulls call data from the CallTrackingMetrics (CTM) REST API into Snowflake. It uses a Snowpark Python procedure scheduled by a Task. The raw JSON is kept in a bronze table, and curated silver and gold tables are built from it with Dynamic Tables.

## Files

| File | Purpose |
| --- | --- |
| `01_setup.sql` | Database and schemas, X-Small warehouse, raw and control tables, secret, network rule, External Access Integration, roles |
| `02_procedure.sql` | `CTM_LOAD_CALLS`: incremental load with paging and retries into `CTM_CALLS_RAW` |
| `03_task_and_models.sql` | Hourly Task, plus Dynamic Tables for typed calls, tags, custom fields and a daily summary |
| `04_governance.sql` | PII/PHI tags, masking policies, a secure view and analyst grants |
| `05_cortex_enrichment.sql` | Optional: Cortex sentiment, summary and call-reason classification on transcripts |

Run the files in order after you replace the `<PLACEHOLDERS>`.

## CTM API essentials

- **Host:** `https://api.calltrackingmetrics.com/api/v1`
- **Auth:** HTTP Basic, where the username is the API **access key** and the password is the **secret key**. These are stored in a Snowflake `PASSWORD` secret. Keys can be account-level or agency-level. Agency keys can read sub-accounts.
- **Calls endpoint:** `GET /accounts/{account_id}/calls.json?start_date=YYYY-MM-DD&end_date=YYYY-MM-DD&per_page=N&page=N`
- **Paging:** each response includes `calls`, `page`, `total_pages`, `total_entries` and `next_page`. The procedure keeps requesting pages until it reaches `total_pages`.
- **Other useful endpoints** you can load the same way: `/accounts.json`, `/accounts/{id}/numbers.json`, `/accounts/{id}/sources.json`, `/accounts/{id}/form_reactors`.
- **Docs:** https://postman.calltrackingmetrics.com/ and https://github.com/calltracking/calltracking.github.io

## Design notes

- **Incremental loads:** `CTM_LOAD_CONTROL` stores the last date loaded for each account. Each run starts again `OVERLAP_DAYS` before that date, so calls that were updated after the last run (new tags, scores, transcripts) are pulled again. The CTM date filter works on the call date, not on an `updated_at` field, so the overlap is what picks up late changes.
- **Duplicates:** because of the overlap, the raw table holds duplicates on purpose. `CTM_CALLS` removes them with `QUALIFY ROW_NUMBER() ... ORDER BY LOAD_TS DESC`. If raw storage grows, prune old copies on a schedule.
- **Retries:** requests that fail with HTTP 429 or 5xx are retried with exponential backoff, and the code waits as long as `Retry-After` says when CTM sends it. The watermark only moves forward after a batch has been inserted.
- **Governance:** phone numbers, caller names, recording URLs and transcripts are masked for everyone except the ingestion role. Analysts read `CTM_CALLS_V`, which leaves out the raw JSON. Only the ingestion role can read the raw schema.
- **Alternative:** Openflow can run the same pull with no code, using a trigger, then InvokeHTTP, then a write to Snowflake, with JsonTreeReader splitting `calls[]` into rows.

## Caveats

- **Not tested against a live CTM account.** Check the field names in `03_task_and_models.sql` (`called_at`, `talk_time`, `tag_list`, `audio`, `transcription_text`, `custom_fields` and others) against a real payload first: `SELECT RECORD FROM CTM_DB.RAW.CTM_CALLS_RAW LIMIT 5;`
- **Paging and rate limits:** check the maximum `per_page` value and the rate limits for GEHA's CTM plan.
- **Cortex costs:** the Cortex functions in file 05 are billed per token. Keep their refresh lag long, and confirm that Cortex use with PHI is acceptable under GEHA's policies.
