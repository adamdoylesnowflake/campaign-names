# LinkedIn Campaign Names for the Openflow LinkedIn Ads Connector

The Openflow LinkedIn Ads connector calls LinkedIn's **Reporting API**. That API returns metrics plus `pivotValues` (a campaign URN such as `urn:li:sponsoredCampaign:123456`), but it doesn't return campaign names. This sample fills the gap. It runs a scheduled Snowflake Task that calls a Python stored procedure. The procedure reads LinkedIn's **Campaign Management API** (`adCampaigns`) and keeps a `LINKEDIN_CAMPAIGNS` lookup table up to date. A view then joins that table to the connector's metrics.

## Files

| File | Purpose |
| --- | --- |
| `01_setup.sql` | Lookup table, secrets, network rule, External Access Integration, grants |
| `02_procedure.sql` | `SYNC_LINKEDIN_CAMPAIGNS` Python stored procedure |
| `03_task_and_view.sql` | Daily Task and the metrics + names view |

Run the files in order after you replace the `<PLACEHOLDERS>`. You'll also need to change the database, schema, role and warehouse names to match your environment.

## Prerequisites

- The LinkedIn OAuth app the connector already uses. It needs the `r_ads` scope and approval for the Advertising API.
- A **refresh token**, client ID and client secret stored as Snowflake `GENERIC_STRING` secrets. Each time the procedure runs, it trades the refresh token for a new access token. LinkedIn refresh tokens last 365 days, so update the secret before it expires.
- The ad account IDs to sync.

## How it works

1. The procedure posts to `https://www.linkedin.com/oauth/v2/accessToken` to get an access token.
2. For each ad account, it calls `GET https://api.linkedin.com/rest/adAccounts/{id}/adCampaigns?q=search` with the `LinkedIn-Version` and `X-Restli-Protocol-Version: 2.0.0` headers. It pages through results with `pageToken`/`pageSize`, and it requests every campaign status, so archived and completed campaigns that still have historical metrics also get names.
3. It MERGEs the results on `CAMPAIGN_ID`, so renamed campaigns get updated. The full JSON payload is kept in `RAW`.
4. `LINKEDIN_CAMPAIGN_METRICS_V` takes the numeric ID from the end of the `pivotValues` URN and joins it to the lookup table.

## Notes and caveats

- **Untested against LinkedIn.** This code hasn't been run against a live LinkedIn account. Test it in a dev schema first with `CALL SYNC_LINKEDIN_CAMPAIGNS(ARRAY_CONSTRUCT('<id>'));`.
- **API version.** The default is `202611`. LinkedIn retires versions about a year after release, so pass a newer `LINKEDIN_VERSION` value when needed.
- **Plain `requests`, not the SDK.** The sample uses `requests` instead of `linkedin-api-client` so it only needs packages that are available in Snowflake. Because of that, the Rest.li query string is built by hand, and its `( ) : ,` characters must not be URL-encoded.
- **Check `pivotValues` in the view.** The view reads `pivotValues` as an array (`PIVOTVALUES[0]`). If your connector table stores it as a string, change the view to match.
- **Campaign groups and creatives.** You can handle these the same way by copying the procedure and pointing it at `adCampaignGroups` or `creatives`.
- **Alternative.** The same API call can run as a small custom Openflow flow next to the connector, if you'd rather keep everything in Openflow.
