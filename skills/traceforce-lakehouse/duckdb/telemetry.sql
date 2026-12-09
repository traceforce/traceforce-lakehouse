-- Load Scout's raw OTLP-JSON telemetry files into agent_events_base (the local lakehouse).
-- DuckDB port of terraform/azure/databricks/sql/ingest_agent_events.sql.tftpl: the same rows and
-- the same values, checked by tests/golden/run_duckdb.py. Run by duckdb_sync.sh after schema.sql.
-- Variables (SET VARIABLE): root (Scout's lakehouse folder, / separators, no trailing /), days (the
-- load window and retention, in upload days), empty (an empty file, so the read never gets an
-- empty file list), skip (files DuckDB couldn't read on an earlier try of this sync: recorded as
-- loaded with no rows, so one bad file can't block the rest).
-- Reads only <root>/telemetry/agent=<agent>/dt=<YYYYMMDD>/... Each file loads once (loaded_files,
-- keyed by path): Scout writes every file complete (temp + rename), so a path seen is a file done.
-- Window: upload days from today - (days - 1) to tomorrow (fast device clocks), UTC, as the cloud
-- ingest's lookback; a file dated later loads once its day is in the window. Rows uploaded before
-- the window, and their loaded_files entries, are deleted on every run.
-- cost_usd here is only the agent's own figure: the agent_events view (schema.sql) adds the
-- list-price estimate at query time.
-- Each line of a file is one document. One row per log record / span. Attribute values keep their
-- OTLP encoding for arrays and kvlists; scalars are decoded to text as AWS does (a JSON number with
-- a fraction or exponent as Java prints a double). Attribute maps are built with sorted keys (first
-- value wins on a duplicate key), so the JSON text matches AWS's CAST(MAP AS JSON).
-- One transaction: a failed run changes nothing and loads the same files next time.
BEGIN TRANSACTION;

-- "Now" and today in UTC, without the session time zone.
SET VARIABLE now_utc = make_timestamp(epoch_us(get_current_timestamp()));
SET VARIABLE first_day = CAST(getvariable('now_utc') AS DATE) - CAST(getvariable('days') AS INTEGER) + 1;
SET VARIABLE last_day = CAST(getvariable('now_utc') AS DATE) + 1;
SET VARIABLE troot = getvariable('root') || '/telemetry/';

-- OTLP nanoseconds (JSON text) to UTC TIMESTAMP: 0 (OTLP's "unknown") and non-integers become
-- NULL; rounds to the nearest microsecond, as AWS's timestamp(6) cast does.
CREATE OR REPLACE TEMP MACRO tf_ns_ts(ns) AS CASE
  WHEN regexp_full_match(ns, '[+-]?[0-9]+') AND TRY_CAST(ns AS BIGINT) <> 0
  THEN make_timestamp(CAST((CAST(TRY_CAST(ns AS BIGINT) AS HUGEINT) + 500) // 1000 AS BIGINT)) END;

-- Integer text to BIGINT, NULL for anything else (1.5, 42.0, 1e3, out of range), as AWS's TRY_CAST.
CREATE OR REPLACE TEMP MACRO tf_bigint(s) AS
  CASE WHEN regexp_full_match(s, '[+-]?[0-9]+') THEN TRY_CAST(s AS BIGINT) END;

-- A double as Java's Double.toString prints it (AWS's JSON functions): plain between 1e-3 and 1e7
-- (always with a fraction, 1.0), else d.dddE<n>. Built from DuckDB's shortest round-trip text:
-- tf_jd_digits are its significant digits, tf_jd_point where the decimal point falls in them.
CREATE OR REPLACE TEMP MACRO tf_jd_mant(s) AS regexp_extract(s, '^[0-9.]+');
CREATE OR REPLACE TEMP MACRO tf_jd_digits(s) AS rtrim(ltrim(replace(tf_jd_mant(s), '.', ''), '0'), '0');
CREATE OR REPLACE TEMP MACRO tf_jd_point(s) AS
  length(split_part(tf_jd_mant(s), '.', 1))
  + coalesce(TRY_CAST(regexp_extract(s, 'e([-+]?[0-9]+)$', 1) AS INTEGER), 0)
  - (length(replace(tf_jd_mant(s), '.', '')) - length(ltrim(replace(tf_jd_mant(s), '.', ''), '0')));
CREATE OR REPLACE TEMP MACRO tf_jd_fmt(dg, p, plain) AS CASE
  WHEN plain AND p <= 0 THEN '0.' || repeat('0', -p) || dg
  WHEN plain AND p >= length(dg) THEN dg || repeat('0', p - length(dg)) || '.0'
  WHEN plain THEN left(dg, p) || '.' || substr(dg, p + 1)
  ELSE left(dg, 1) || '.' || CASE WHEN length(dg) = 1 THEN '0' ELSE substr(dg, 2) END
       || 'E' || CAST(p - 1 AS VARCHAR) END;
CREATE OR REPLACE TEMP MACRO tf_java_double(d) AS CASE
  WHEN isnan(d) THEN 'NaN'
  WHEN isinf(d) THEN CASE WHEN d > 0 THEN 'Infinity' ELSE '-Infinity' END
  WHEN d = 0 THEN CASE WHEN CAST(d AS VARCHAR) LIKE '-%' THEN '-0.0' ELSE '0.0' END
  ELSE CASE WHEN d < 0 THEN '-' ELSE '' END
       || tf_jd_fmt(tf_jd_digits(CAST(abs(d) AS VARCHAR)), tf_jd_point(CAST(abs(d) AS VARCHAR)),
                    abs(d) >= 1e-3 AND abs(d) < 1e7) END;

-- One JSON scalar to text, as AWS's json_extract_scalar: strings unquoted, booleans and integers
-- as written, other numbers as Java doubles; null, arrays and objects are NULL.
CREATE OR REPLACE TEMP MACRO tf_scalar(v) AS CASE json_type(v)
  WHEN 'VARCHAR' THEN json_extract_string(v, '$')
  WHEN 'BOOLEAN' THEN json_extract_string(v, '$')
  WHEN 'BIGINT' THEN json_extract_string(v, '$')
  WHEN 'UBIGINT' THEN json_extract_string(v, '$')
  -- an integer too big for 64 bits keeps its digits
  WHEN 'DOUBLE' THEN CASE WHEN regexp_full_match(json_extract_string(v, '$'), '-?[0-9]+')
                          THEN json_extract_string(v, '$') ELSE tf_java_double(CAST(v AS DOUBLE)) END
  END;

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

-- New files in the window: telemetry/agent=<agent>/dt=<YYYYMMDD>/..., not yet loaded. Scout writes
-- <name>.tmp next to the file and then renames it, so *.tmp is never read.
CREATE OR REPLACE TEMP TABLE new_files AS
WITH f AS (
  SELECT file, replace(file, '\', '/') AS path FROM glob(getvariable('troot') || '**')
), r AS (
  SELECT file, path, try_strptime(regexp_extract(substr(path, length(getvariable('troot')) + 1),
                                                 '^agent=[^/]+/dt=([0-9]{8})/', 1), '%Y%m%d') AS dt
  FROM f
  WHERE starts_with(path, getvariable('troot'))
    AND NOT ends_with(path, '.tmp')
)
SELECT file, path, CAST(dt AS DATE) AS dt FROM r
WHERE dt IS NOT NULL AND CAST(dt AS DATE) BETWEEN getvariable('first_day') AND getvariable('last_day')
  AND path NOT IN (SELECT path FROM loaded_files);

SET VARIABLE new_files = (SELECT list(file ORDER BY file) FROM new_files
                          WHERE NOT list_contains(getvariable('skip'), path));

-- One row per line; a line that isn't JSON is NULL and yields no rows, never an error.
CREATE OR REPLACE TEMP TABLE new_docs AS
SELECT replace(filename, '\', '/') AS src_path, json AS doc
FROM read_ndjson_objects(
  list_concat(coalesce(getvariable('new_files'), CAST([] AS VARCHAR[])), [getvariable('empty')]),
  filename = true, ignore_errors = true, maximum_object_size = 268435456)
WHERE replace(filename, '\', '/') <> replace(getvariable('empty'), '\', '/')
  AND json IS NOT NULL AND json_type(json) = 'OBJECT';

INSERT INTO agent_events_base
WITH parts AS (
  SELECT src_path, string_split(src_path, '/') AS seg,
    -- the agent folder directly under the telemetry root (an email folder may contain =)
    regexp_extract(substr(src_path, length(getvariable('troot')) + 1), '^agent=([^/]+)/', 1) AS agent,
    CASE WHEN tf_has(doc, '$.resourceLogs') THEN 'log' ELSE 'span' END AS signal,
    CASE WHEN tf_has(doc, '$.resourceLogs') THEN tf_list(doc, '$.resourceLogs')
         ELSE tf_list(doc, '$.resourceSpans') END AS blocks
  FROM new_docs
),
blk AS MATERIALIZED (
  SELECT src_path, agent, signal,
    seg[-1] AS fname, seg[-2] AS path_session_raw, seg[-3] AS path_account, seg[-4] AS path_serial,
    -- upload time from the filename: <YYYYMMDD_HHMMSS.mmm>_<uuid>_... (minted by our exporter,
    -- UTC); NULL if it isn't a valid time
    TRY_CAST(regexp_replace(
      regexp_extract(seg[-1], '^([0-9]{8}_[0-9]{6}\.[0-9]{3})_', 1),
      '^([0-9]{4})([0-9]{2})([0-9]{2})_([0-9]{2})([0-9]{2})([0-9]{2})', '\1-\2-\3 \4:\5:\6')
      AS TIMESTAMP) AS upload_ts,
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
    getvariable('now_utc')                                                   AS ingested_at,
    tf_bigint(coalesce(a['cache_creation_tokens'], a['gen_ai.usage.cache_write.input_tokens'],
                       a['gen_ai.usage.cache_creation.input_tokens'],
                       a['cache_write_token_count']))                        AS cache_write_tokens
  FROM records
)
SELECT * FROM flat
WHERE ts IS NOT NULL; -- a record with no time and a filename without one is dropped, never given a fabricated time

INSERT INTO loaded_files
SELECT n.path, n.dt, getvariable('now_utc'), count(e.source_object)
FROM new_files n LEFT JOIN agent_events_base e ON e.source_object = n.path
GROUP BY n.path, n.dt;

-- Retention: the load window is all the local lakehouse keeps.
DELETE FROM agent_events_base
WHERE coalesce(upload_ts, ingested_at) < CAST(getvariable('first_day') AS TIMESTAMP);
DELETE FROM loaded_files WHERE dt < getvariable('first_day');

COMMIT;

-- For duckdb_sync.sh's summary: files loaded by this run.
SELECT count(*) FROM new_files;
