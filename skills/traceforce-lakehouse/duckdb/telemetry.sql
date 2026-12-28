-- Load Scout's new raw OTLP-JSON telemetry files into agent_events_base. The local lakehouse keeps
-- whole UTC upload days, as Scout keeps its dt= folders: a day goes once it ended more than 30 days
-- ago. Older files aren't read, and older rows and loaded_files entries are deleted.
-- A DuckDB port of terraform/azure/databricks/sql/ingest_agent_events.sql.tftpl: the same rows and
-- values, checked by tests/golden/run_duckdb.py. Run by duckdb_sync.sh, which creates the snapshot
-- tables first (the view below joins llm_model_prices) and sets root (Scout's folder, / separators),
-- empty (an empty file: read_ndjson_objects needs at least one) and skip (files DuckDB couldn't
-- read this sync: neither loaded nor recorded, so the next sync tries them again).
-- Attribute values keep their OTLP encoding for arrays and kvlists; scalars are decoded to text as
-- AWS does. Attribute maps have sorted keys (first value wins on a duplicate key), so the JSON text
-- matches AWS's CAST(MAP AS JSON).
SET VARIABLE troot = getvariable('root') || '/telemetry/';
SET VARIABLE cutoff = CAST(make_timestamp(epoch_us(get_current_timestamp())) - INTERVAL 30 DAY AS DATE);
CREATE TABLE IF NOT EXISTS loaded_files (path VARCHAR PRIMARY KEY);

-- Upload time from a file name: <YYYYMMDD_HHMMSS.mmm>_<uuid>_... (minted by our exporter, UTC);
-- NULL if it isn't a valid time.
CREATE OR REPLACE TEMP MACRO tf_upload_ts(name) AS TRY_CAST(regexp_replace(
  regexp_extract(name, '^([0-9]{8}_[0-9]{6}\.[0-9]{3})_', 1),
  '^([0-9]{4})([0-9]{2})([0-9]{2})_([0-9]{2})([0-9]{2})([0-9]{2})', '\1-\2-\3 \4:\5:\6') AS TIMESTAMP);

-- Scout writes <name>.tmp and then renames it, so the glob only sees complete files. One batch of
-- them: the caller runs this file again until it loads none, so a run cut short keeps its batches.
CREATE OR REPLACE TEMP TABLE files AS
FROM (SELECT file, replace(file, '\', '/') AS path
      FROM glob(getvariable('troot') || 'agent=*/dt=*/**/*.json.gz'))
WHERE tf_upload_ts(parse_filename(file)) >= getvariable('cutoff')
  AND path NOT IN (SELECT path FROM loaded_files) AND path NOT IN (SELECT unnest(getvariable('skip')))
ORDER BY file LIMIT 100;
SET VARIABLE new_files = (SELECT list(file) FROM files);

-- OTLP nanoseconds (JSON text) to UTC TIMESTAMP: 0 (OTLP's "unknown") and non-integers become
-- NULL; rounds to the nearest microsecond, as AWS's timestamp(6) cast does.
CREATE OR REPLACE TEMP MACRO tf_ns_ts(ns) AS CASE
  WHEN regexp_full_match(ns, '[+-]?[0-9]+') AND TRY_CAST(ns AS BIGINT) <> 0
  THEN make_timestamp(CAST((CAST(TRY_CAST(ns AS BIGINT) AS HUGEINT) + 500) // 1000 AS BIGINT)) END;

-- Integer text to BIGINT, NULL for anything else (1.5, 42.0, 1e3, out of range), as AWS's TRY_CAST.
CREATE OR REPLACE TEMP MACRO tf_bigint(s) AS
  CASE WHEN regexp_full_match(s, '[+-]?[0-9]+') THEN TRY_CAST(s AS BIGINT) END;

-- One JSON scalar to text, as AWS's json_extract_scalar; null, arrays and objects are NULL.
CREATE OR REPLACE TEMP MACRO tf_scalar(v) AS
  CASE WHEN json_type(v) NOT IN ('NULL', 'ARRAY', 'OBJECT') THEN json_extract_string(v, '$') END;

-- Present and not JSON null.
CREATE OR REPLACE TEMP MACRO tf_has(v, path) AS coalesce(json_type(v, path), 'NULL') <> 'NULL';

-- A JSON list of OTLP {key, value} pairs: its keys sorted, duplicates once (tf_keys), and the
-- value of a key's first pair (tf_first). The maps below are built from these, so the first value
-- wins on a duplicate key and the JSON text has sorted keys.
CREATE OR REPLACE TEMP MACRO tf_keys(arr) AS list_sort(list_distinct(list_filter(
  list_transform(coalesce(arr, CAST([] AS JSON[])), lambda e: json_extract_string(e, '$.key')),
  lambda k: k IS NOT NULL)));
CREATE OR REPLACE TEMP MACRO tf_first(arr, k) AS
  json_extract(list_filter(arr, lambda e: json_extract_string(e, '$.key') = k)[1], '$.value');

-- The OTLP list at path, as a list of JSON elements (NULL unless it is an array).
CREATE OR REPLACE TEMP MACRO tf_list(v, path) AS
  CASE WHEN json_type(v, path) = 'ARRAY' THEN json_extract(v, path || '[*]') END;

-- A value inside a kvlist -> text: scalars decoded, anything else kept as its OTLP JSON.
CREATE OR REPLACE TEMP MACRO tf_inner(y) AS coalesce(
  tf_scalar(json_extract(y, '$.stringValue')), tf_scalar(json_extract(y, '$.intValue')),
  tf_scalar(json_extract(y, '$.doubleValue')), tf_scalar(json_extract(y, '$.boolValue')),
  CAST(y AS VARCHAR));

-- One attribute value -> text: scalars decoded; arrays as their OTLP JSON ([] when empty, as an
-- empty OTLP array is arrayValue:{}); kvlists (Cursor tool args are one) one level into a JSON
-- object, keys sorted, first value wins, nested values keep their OTLP JSON, empty -> {}.
CREATE OR REPLACE TEMP MACRO tf_value(x) AS coalesce(
  tf_scalar(json_extract(x, '$.stringValue')), tf_scalar(json_extract(x, '$.intValue')),
  tf_scalar(json_extract(x, '$.doubleValue')), tf_scalar(json_extract(x, '$.boolValue')),
  CASE WHEN tf_has(x, '$.arrayValue') THEN
    CASE WHEN tf_has(x, '$.arrayValue.values') THEN CAST(json_extract(x, '$.arrayValue.values') AS VARCHAR)
         ELSE '[]' END END,
  CASE WHEN tf_has(x, '$.kvlistValue') THEN CAST(to_json(CAST(map_from_entries(list_transform(
    tf_keys(tf_list(x, '$.kvlistValue.values')),
    lambda k2: {'key': k2, 'value': tf_inner(tf_first(tf_list(x, '$.kvlistValue.values'), k2))}))
    AS MAP(VARCHAR, VARCHAR))) AS VARCHAR) END);

-- An attribute list -> map of decoded values: keys sorted, first value wins. Empty -> {}.
CREATE OR REPLACE TEMP MACRO tf_attr_map(arr) AS CAST(map_from_entries(list_transform(
  tf_keys(arr), lambda k: {'key': k, 'value': tf_value(tf_first(arr, k))})) AS MAP(VARCHAR, VARCHAR));

-- A JSON field read from attribute text that may not be JSON (NULL then, never an error).
CREATE OR REPLACE TEMP MACRO tf_json_field(s, path) AS
  CASE WHEN json_valid(s) THEN json_extract_string(s, path) END;

-- One row per log record / span. A line that isn't a JSON object yields no rows, never an error.
CREATE OR REPLACE TEMP TABLE new_rows AS
WITH docs AS (
  SELECT replace(filename, '\', '/') AS src_path, json AS doc
  FROM read_ndjson_objects(coalesce(getvariable('new_files'), []) || [getvariable('empty')],
                           filename = true, ignore_errors = true, maximum_object_size = 268435456)
  WHERE json_type(json) = 'OBJECT'
),
parts AS (
  SELECT src_path, string_split(src_path, '/') AS seg,
    -- the agent folder directly under the telemetry root (an email folder may contain =)
    regexp_extract(substr(src_path, length(getvariable('troot')) + 1), '^agent=([^/]+)/', 1) AS agent,
    CASE WHEN tf_has(doc, '$.resourceLogs') THEN 'log' ELSE 'span' END AS signal,
    CASE WHEN tf_has(doc, '$.resourceLogs') THEN tf_list(doc, '$.resourceLogs')
         ELSE tf_list(doc, '$.resourceSpans') END AS blocks
  FROM docs
),
blk AS MATERIALIZED (
  SELECT src_path, agent, signal,
    seg[-1] AS fname, seg[-2] AS path_session_raw, seg[-3] AS path_account, seg[-4] AS path_serial,
    tf_upload_ts(seg[-1]) AS upload_ts,
    tf_attr_map(tf_list(b, '$.resource.attributes')) AS res,
    CASE WHEN tf_has(b, '$.scopeLogs') THEN tf_list(b, '$.scopeLogs')
         ELSE tf_list(b, '$.scopeSpans') END AS scopes
  FROM (SELECT *, unnest(coalesce(blocks, CAST([] AS JSON[]))) AS b FROM parts)
),
scoped AS (
  SELECT * EXCLUDE (scopes), unnest(coalesce(scopes, CAST([] AS JSON[]))) AS s FROM blk
),
records AS MATERIALIZED (
  SELECT * EXCLUDE (s, recs), rec, tf_attr_map(tf_list(rec, '$.attributes')) AS a
  FROM (
    SELECT *, CASE WHEN tf_has(s, '$.logRecords') THEN tf_list(s, '$.logRecords')
                   ELSE tf_list(s, '$.spans') END AS recs
    FROM scoped
  ), unnest(coalesce(recs, CAST([] AS JSON[]))) AS u(rec)
),
flat AS (
  SELECT
    agent,
    lower(regexp_replace(agent, '^AGENT_IDENTITY_', ''))                     AS agent_type,
    coalesce(res['traceforce.device.native_id'], path_serial)              AS device_native_id,
    res['traceforce.device.uuid']                                            AS device_uuid,
    res['traceforce.sandbox.native_id']                                      AS sandbox_native_id,
    CASE WHEN path_account = 'unknown-account' THEN NULL
         ELSE regexp_replace(path_account, '_[0-9a-f-]{36}$', '') END        AS path_email,
    nullif(regexp_extract(path_account, '_([0-9a-f-]{36})$', 1), '')         AS path_org,
    CASE WHEN path_session_raw = 'unknown-session' THEN NULL
         ELSE path_session_raw END                                           AS path_session,
    upload_ts,
    src_path                                                                 AS source_object,
    signal,
    a['user.email']                                                          AS user_email,
    a['organization.id']                                                     AS agent_org_id,
    a['user.id']                                                             AS user_id,
    coalesce(a['gen_ai.conversation.id'], a['session.id'], res['session.id'],
             CASE WHEN path_session_raw = 'unknown-session' THEN NULL ELSE path_session_raw END)
                                                                             AS session_id,
    res['session.id']                                                        AS resource_session_id,
    -- ts is required: record time, else start time (spans), else observed time, else the upload
    -- time from the filename. Each field is converted on its own, so a 0 falls through.
    coalesce(tf_ns_ts(json_extract_string(rec, '$.timeUnixNano')),
             tf_ns_ts(json_extract_string(rec, '$.startTimeUnixNano')),
             tf_ns_ts(json_extract_string(rec, '$.observedTimeUnixNano')),
             upload_ts)                                                      AS ts,
    tf_ns_ts(json_extract_string(rec, '$.endTimeUnixNano'))                  AS end_ts,
    a['event.name']                                                          AS event_name,
    CASE WHEN signal = 'span' THEN json_extract_string(rec, '$.name') END     AS span_name,
    a['gen_ai.operation.name']                                               AS operation,
    a['prompt.id']                                                           AS prompt_id,
    a['generation.id']                                                       AS generation_id,
    a['gen_ai.tool.name']                                                    AS tool_name,
    a['gen_ai.tool.type']                                                    AS tool_type,
    a['gen_ai.tool.call.id']                                                 AS tool_call_id,
    coalesce(a['mcp.server.name'],
             -- Claude family connection events carry the server under a bare key
             CASE WHEN a['event.name'] = 'mcp_server_connection' THEN a['server_name'] END,
             tf_json_field(a['gen_ai.tool.call.arguments'], '$.mcp_server_name'),
             tf_json_field(a['tool_parameters'], '$.mcp_server_name'),
             a['github.copilot.tool.parameters.mcp_server_name'])            AS mcp_server_name,
    a['gen_ai.tool.call.arguments']                                          AS tool_args,
    a['gen_ai.tool.call.result']                                             AS tool_result,
    coalesce(a['decision'], a['github.copilot.permission.result'],
             a['hook.result.permission'])                                    AS decision,
    a['traceforce.sd_enforcement']                                           AS sd_enforcement,
    a['traceforce.containment_enforcement']                                  AS containment_enforcement,
    coalesce(a['error.type'], a['error_type'])                               AS error_type,
    a['gen_ai.request.model']                                                AS model,
    -- input_tokens is uncached input for every agent. Claude's own input_tokens already is;
    -- GenAI semconv input (Codex, Copilot) includes cache reads and writes, so they are subtracted.
    CASE WHEN a['input_tokens'] IS NOT NULL
         THEN tf_bigint(a['gen_ai.usage.input_tokens'])
         ELSE tf_bigint(a['gen_ai.usage.input_tokens'])
              - coalesce(tf_bigint(coalesce(a['gen_ai.usage.cache_read.input_tokens'],
                                            a['cached_token_count'])), 0)
              - coalesce(tf_bigint(coalesce(a['gen_ai.usage.cache_write.input_tokens'],
                                            a['gen_ai.usage.cache_creation.input_tokens'],
                                            a['cache_write_token_count'])), 0)
    END                                                                      AS input_tokens,
    tf_bigint(a['gen_ai.usage.output_tokens'])                               AS output_tokens,
    tf_bigint(coalesce(a['cache_read_tokens'], a['gen_ai.usage.cache_read.input_tokens'],
                       a['cached_token_count']))                             AS cache_read_tokens,
    -- the agent's own figure; the agent_events view adds the estimate
    TRY_CAST(a['cost_usd'] AS DOUBLE)                                        AS cost_usd,
    a['gen_ai.input.messages']                                               AS content_input,
    a['gen_ai.output.messages']                                              AS content_output,
    res['service.name']                                                      AS service_name,
    res['service.version']                                                   AS service_version,
    res['os.type']                                                           AS os_type,
    -- everything else, minus the four big content keys already in their own columns
    CAST(to_json(map_from_entries(list_filter(map_entries(a), lambda e: e.key NOT IN
      ('gen_ai.input.messages', 'gen_ai.output.messages',
       'gen_ai.tool.call.arguments', 'gen_ai.tool.call.result')))) AS VARCHAR) AS attrs_json,
    CAST(to_json(res) AS VARCHAR)                                            AS resource_json,
    make_timestamp(epoch_us(get_current_timestamp()))                        AS ingested_at,
    tf_bigint(coalesce(a['cache_creation_tokens'], a['gen_ai.usage.cache_write.input_tokens'],
                       a['gen_ai.usage.cache_creation.input_tokens'],
                       a['cache_write_token_count']))                        AS cache_write_tokens
  FROM records
)
SELECT * FROM flat;

CREATE TABLE IF NOT EXISTS agent_events_base AS FROM new_rows LIMIT 0;

-- cost_usd: the agent's own figure, else an estimate at list price (exact model match), as the
-- cloud ingest computes it. invoke_agent repeats its children's usage, so it is never priced;
-- Copilot bills in AI credits, so its cost is reported or NULL, never estimated.
CREATE OR REPLACE VIEW agent_events AS
SELECT e.* EXCLUDE (cache_write_tokens) REPLACE (coalesce(e.cost_usd,
  CASE WHEN e.operation IS DISTINCT FROM 'invoke_agent' AND e.agent_type != 'github_copilot'
       AND e.input_tokens IS NOT NULL THEN
    (e.input_tokens * p.input_usd_per_mtok
     + coalesce(e.cache_read_tokens, 0) * coalesce(p.cache_read_usd_per_mtok, p.input_usd_per_mtok)
     + coalesce(e.cache_write_tokens, 0) * coalesce(p.cache_write_usd_per_mtok, p.input_usd_per_mtok)
     + coalesce(e.output_tokens, 0) * p.output_usd_per_mtok) / 1e6
  END) AS cost_usd)
FROM agent_events_base e LEFT JOIN llm_model_prices p ON p.model_key = e.model;

-- One transaction: rows and their files are recorded together, so no file loads twice.
BEGIN TRANSACTION;
INSERT INTO agent_events_base FROM new_rows;
INSERT INTO loaded_files SELECT path FROM files;
DELETE FROM agent_events_base WHERE upload_ts < getvariable('cutoff');
DELETE FROM loaded_files WHERE tf_upload_ts(parse_filename(path)) < getvariable('cutoff');
COMMIT;

SELECT len(coalesce(getvariable('new_files'), [])); -- files loaded, for duckdb_sync.sh's summary
