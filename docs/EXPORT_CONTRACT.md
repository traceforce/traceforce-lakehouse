# Export contract: TraceForce metadata snapshots

Producer: TraceForce's export job, run daily around 11:00 UTC for every org with a CONNECTED
S3, GCS or Azure Blob Storage Provider.
Consumer: the lakehouse module's daily MERGE/DELETE — the `export_<table>` Glue tables on AWS
(Athena), or the external tables on GCP (BigQuery) and Snowflake (AWS or Azure).

## Location

```
<bucket>/<prefix>/_traceforce/lakehouse/exports/<table>/dt=YYYY-MM-DD/<HHMMSS>.jsonl.gz
```

- `dt` and `HHMMSS` are UTC at the start of the run (around 11:00 UTC; the consumer merges at
  12:30 UTC, so a later file is merged the next day or on a manual `{"job":"exports"}` run). A manual re-run the same day writes a
  second file; the consumer takes the lexically greatest path among the files with at least one
  row within the last 7 days of `dt` (see the empty-file note below), so the newest file wins and
  nothing is ever overwritten. Failures are not
  retried automatically; the next daily run supersedes them.
- Files with a `dt` more than 8 days before the run's UTC date are deleted, so no consumer may
  read further back than that.
- Permissions: the job runs under the TraceForce role the customer's Storage Provider grant
  already trusts and writes only new keys; it never overwrites.
- One file per table per run (gzip, JSON Lines, UTF-8). An empty table still writes a
  zero-line file, but no engine reads rows from it, so the newest non-empty file stays the
  effective snapshot: a table that genuinely drops to zero rows keeps its stale mirror rows
  until it has a row again (see `terraform/aws/athena/sql/mirror_export_delete.sql.tftpl`; GCP folds the
  same delete into `terraform/gcp/sql/mirror_export.sql.tftpl`; Snowflake keeps it separate too, in
  `terraform/snowflake/core/sql/mirror_export_delete.sql.tftpl`).

## Content

- One JSON object per line, keys = TraceForce's database column names, values as JSON
  encodes them: strings, numbers, booleans, `null`; `timestamptz` as RFC 3339 with offset
  (`2026-09-14T04:00:12.345678+00:00`); the other two types a contract `timestamp` may come from
  as Postgres writes them: `timestamp` without the offset (`2026-09-14T04:00:12.345678`, read as
  UTC) and `date` as `2026-09-14` (read as midnight UTC); `uuid` as string; `jsonb`
  objects/arrays and SQL arrays **as JSON text (a string)**, not nested JSON, so the consumer can
  keep them as one string column. A `jsonb` column holding a bare scalar (none exist today) is
  exported as that scalar.
  The mirrors keep the microseconds on every cloud. (AWS parses with `from_iso8601_timestamp_nanos`,
  and with `from_iso8601_timestamp` only for a value the first can't read, such as a bare date.)
- Rows: exactly the contract columns (`export_tables` in `terraform/schema/columns.json`, the one
  column list every cloud module reads), `WHERE org_id = $org` for tenant tables; whole table for
  `agent_catalog`, `mcp_catalog`, `mcp_categories`, `issue_types` and `llm_model_prices` (global, no
  `org_id` column).
  Soft-deleted rows (`deleted_at` set) are included; consumers filter.
- Columns outside the contract are never exported, so adding a column to TraceForce's database
  never changes the snapshot. Exposing it in Iceberg means adding it to the contract on both
  sides, the export job's table list and `export_tables`, in either order: a missing key reads as
  NULL and an unknown key is ignored on every cloud.

## Decoded enum columns

The producer decodes integer proto-enum columns to human-readable text at export time: it calls
the proto enum's `String()`, strips the enum-name prefix, and lowercases the result (e.g.
`SENSITIVE_DATA_CATEGORY_CREDENTIALS` -> `credentials`). Array enum columns are decoded
element-wise into a JSON text array (e.g. `["remote","local_process"]`). These columns are therefore
`string` in the mirror, not integers.

Decoded columns (`[]` = JSON text array):

- `connector_containment_findings`: `op`, `outcome`, `finding_status`, `risky_action_category`, `risky_action_subcategory`
- `sensitive_data_findings`: `category`, `type`, `finding_status`; a `type` of 100000 or above is an
  org custom type, exported as `custom_<id>` (e.g. `custom_100001`)
- `org_sensitive_data_custom_types`: `category`
- `prompt_injection_findings`: `finding_status`
- the three findings tables: `review_verdict`, `review_reason` (e.g. `real_action`,
  `not_reviewed_no_session`, `failed`)
- `sandboxes`: `runtime_type`
- `agent_accounts`: `agent_type`, `plan`
- `agent_instances`: `agent_type`, `agent_deployment`, `unknown_plan_reason`, `model_host`
- `agent_catalog`: `agent_type`
- `mcp_catalog`: `source_type`, `execution_environment[]`, `authentication_methods[]`
- `org_mcp_catalog`: `source_type`, `execution_environment[]`, `authentication_methods[]`
- `mcp_server_instances`: `agent_type`, `transport_type`, `transport_security_type`,
  `deployment_model`, `auth_type`, `distribution_channel`, `found_via`, `linked_plans[]`
- `mcp_servers`: `distribution_channels[]`, `auth_types[]`, `sandbox_runtime_types[]`
- `mcp_categories`: `resource_type`
- `agents`: `agent_type`, `plan`, `deployment_types[]`, `sandbox_runtime_types[]`
- `agent_issues`: `agent_type`, `plan`, `issue_status`
- `mcp_server_issues`: `issue_status`
- `issue_types`: `entity_type`, `issue_detail`, `applicable_to`
- `user_groups`: `user_group_source`
- `user_group_members`, `idp_directory_users`: `state`
- `enforcement_events`: `agent_type`, `control`, `surface`, `mode`, `action`,
  `risky_action_subcategory`, `sensitive_data_category`

In 1.13.0, `enforcement_events.metadata` is optional JSON text. Model Selection
uses `control = 'model_selection'`, `surface = 'model_request'`, `mode = 'block'`
and `action = 'deny'`. Version 1 carries a `details` object with `reason`,
`request_kind`, `llm_model_type` and an optional catalog `host_pattern`.
If the workspace match is unique, `agent_user` carries `source = workspace`
and an inferred `account_id`. Resolve it only within the event tenant, device,
sandbox and app. Each event ID counts as one refused request.
Optional `policy` contains `attribution` and tenant policy `ids`. Exporters
omit unrecognized payloads. Count the row even when metadata is absent.

**Upgrade to 1.13.0.** On AWS and Azure, applying the new schema recreates
only the `enforcement_events` mirror for this change. Run the mirror after
applying to refill it, or wait for the daily 12:30 UTC run. The Databricks
`freshness` view can still say the table is fresh while it is empty.
Check the row count before relying on prevention totals.

`mcp_categories.resource_type` uses an explicit `ISSUE_DETAIL_MCP_RESOURCE_TYPE_` prefix, so it
reads `public` / `internal_apps`.

`mcp_server_type` is NOT decoded: it is a catalog-assigned product key, not a proto enum, resolved
through `mcp_catalog` / `org_mcp_catalog`. The same holds for `bridge_proxy_server_type` inside
`mcp_server_instances.metadata`.

Enum keys inside JSON columns are decoded the same way (`k[]` = every element of array `k`):

- `customer_storage.provider` on the three findings tables, `agent_conversations`,
  `agent_conversation_files` and `enforcement_events`; `conversation_storage.provider` on the three findings tables
- `agent_accounts`: `metadata.source_deployment_type`; `security_settings.training_data_usage`,
  `.mfa`, `.location_sharing`, `.remote_browser_data`, `.conversation_storage`
- `mcp_server_instances`: `metadata.config_type`, `.agent_identity`, `.agent_deployment`;
  `security_findings.secrets[].source_type`, `.unsafe_commands[].severity`, `.cert_status`,
  `.min_tls_version` (reads `1_2`, `1_3`, ...); `tools.tools[].tool_status`, `tools.tools[].hitl_setting`,
  `tools.tools[].permission_type`
- `agent_issues`, `mcp_server_issues`: `metadata.resolutionReason`, `metadata.dismissalReason`
- the three findings tables: `review_facts.environment`, `.user_asked`, `.injection_followed`,
  `.injection_source`, `.went_somewhere`, and `.bulk` (sensitive_data_findings only, set by TraceForce)

Only an integer at a listed key is decoded; a missing key, null, string or non-integer number is
left as is. A listed column is re-encoded as compact JSON with sorted keys.

## Derived columns

These have no TraceForce database column; the producer computes them from another column of the
same row:

- `org_sensitive_data_custom_types.type`: `custom_<id>` from `sensitive_data_type`, the same value
  `sensitive_data_findings.type` carries for that type.
- `issue_types.criticality`: `trigger_score` in the console's risk bands, `low` below 40, `medium`
  below 60, `high` below 80, else `critical`.
- `issue_detail` on `sensitive_data_findings` (from `category`), `connector_containment_findings`
  (from `risky_action_category`) and `prompt_injection_findings`: the issue detail TraceForce
  maps the finding to, decoded like `issue_types.issue_detail`; NULL when it maps to none.
- `review_detail_storage` on the three findings tables (from `review_meta`): its `detail_storage`
  pointer to the AI review's explanation file, decoded like `customer_storage`; NULL when there is
  none. The rest of `review_meta` is internal and not exported.

## Producer-side validation

Before writing a table, the export job checks that every column in this contract exists
in TraceForce's database with a compatible type (a derived column through its source column). A
mismatch fails the run for that table and is reported to TraceForce; the previous snapshot stays the newest and the mirror keeps yesterday's rows.

## Tables

| Group | Tables |
|---|---|
| Identity | devices, sandboxes, agent_accounts, agent_instances, agent_instances_accounts, device_owner_mappings, device_component_versions |
| Agents | agent_catalog (global), agents, llm_model_prices (global) |
| Findings + bridge to logs | sensitive_data_findings, org_sensitive_data_custom_types, connector_containment_findings, prompt_injection_findings, agent_conversations, agent_conversation_files |
| MCP | mcp_server_instances, mcp_server_agent_instances, mcp_servers, mcp_catalog (global), org_mcp_catalog, mcp_categories (global) |
| Issues | agent_issues, mcp_server_issues, issue_type_controls, issue_types (global) |
| User groups + IdP | user_groups, user_group_members, user_group_devices, idp_directory_users |
| Enforcement | enforcement_events (append-only audit ledger, ENG-654) |

Deferred: policies + their lookup chain, orgs, idp_integrations.

## Sizing

A full daily snapshot of the largest single org is well under 100 MB gzipped; most tables
are a few thousand rows.
