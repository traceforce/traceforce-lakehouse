-- DuckDB SQL version of ../timeline.sql: one session's prompts, tool calls and flagged replies.
-- Prompt text is parsed as in ../../../usage-and-spend/queries/duckdb/prompts.sql. json_value reads attrs_json as
-- json_extract_scalar does: NULL for an object or array.
WITH e AS (
  SELECT
    ev.ts, ev.event_name, ev.signal, ev.operation, ev.tool_call_id, ev.tool_name, ev.mcp_server_name,
    ev.tool_args, ev.decision, ev.error_type, ev.prompt_id, ev.generation_id, ev.content_input, ev.content_output,
    try(json_value(ev.attrs_json, '$.source') ->> '$') AS decision_source,
    try(json_value(ev.attrs_json, '$."gen_ai.response.id"') ->> '$') AS response_id,
    lower(replace(ev.agent, 'AGENT_IDENTITY_', '')) AS agent
  FROM agent_events ev
  WHERE ev.session_id = {{session_id}}
    AND ev.ts BETWEEN {{since}} AND {{until}}
    AND ({{person}} IS NULL OR ev.user_email IS NULL OR lower(ev.user_email) = {{person}})
),
prompt_rows AS (
  SELECT ts, content_input, coalesce(prompt_id, generation_id) AS message_id,
    CASE WHEN NOT regexp_matches(content_input, '[\x01-\x03]') THEN
      try(CAST(CAST(replace(regexp_replace(regexp_replace(regexp_replace(replace(content_input, '\\', chr(1)),
        '\\u([dD][89abAB][0-9a-fA-F]{2})\\u([dD][c-fC-F][0-9a-fA-F]{2})', chr(2) || '\1' || chr(3) || '\2', 'g'),
        '\\u[dD][89a-fA-F][0-9a-fA-F]{2}', '?', 'g'),
        chr(2) || '([0-9a-fA-F]{4})' || chr(3) || '([0-9a-fA-F]{4})', '\\u\1\\u\2', 'g'), chr(1), '\\') AS JSON) AS JSON[])) END AS msgs
  FROM e
  WHERE event_name IN ('user_prompt', 'beforeSubmitPrompt') AND content_input IS NOT NULL
),
prompts AS (
  -- DISTINCT: the same prompt can be stored more than once.
  SELECT DISTINCT ts, 'prompt' AS kind, NULL AS tool, NULL AS tool_call_id,
    substr(coalesce(
      -- Text of the last user message in the JSON message array; unparseable content is shown raw.
      try(array_to_string(list_transform(
        CAST(list_filter(msgs, lambda x: x ->> '$.role' = 'user')[-1] -> '$.parts' AS JSON[]),
        lambda p: coalesce(json_value(p, '$.content') ->> '$', '')), chr(10))),
      content_input), 1, 2000) AS text,
    NULL AS decision, NULL AS decision_source, NULL AS error_type, message_id
  FROM prompt_rows
),
calls AS (
  -- A call is 1-3 rows sharing tool_call_id (decision, result, span); take the most specific of each field.
  SELECT min(ts) AS ts, 'tool' AS kind,
    CASE WHEN max(mcp_server_name) IS NOT NULL
      THEN max(mcp_server_name) || '/' || coalesce(max(CASE WHEN tool_name <> 'mcp_tool' THEN tool_name END), max(tool_name))
      ELSE coalesce(max(CASE WHEN tool_name <> 'mcp_tool' THEN tool_name END), max(tool_name), 'tool') END AS tool,
    tool_call_id, substr(max(tool_args), 1, 2000) AS text,
    max(decision) AS decision, max(decision_source) AS decision_source, max(error_type) AS error_type,
    NULL AS message_id
  FROM e
  WHERE tool_call_id IS NOT NULL AND (operation = 'execute_tool' OR event_name IN
    ('tool_decision', 'tool_result', 'preToolUse', 'postToolUse', 'postToolUseFailure'))
  GROUP BY tool_call_id
  UNION ALL
  -- Id-less tool spans (Copilot, Cursor MCP): one row, one call.
  SELECT ts, 'tool', coalesce(CASE WHEN mcp_server_name IS NOT NULL THEN mcp_server_name || '/' END, '') || coalesce(tool_name, 'tool'),
    NULL, substr(tool_args, 1, 2000), decision, decision_source, error_type, NULL
  FROM e
  WHERE tool_call_id IS NULL AND operation = 'execute_tool' AND signal = 'span'
),
flags AS (
  -- Replies that carry the agent's prompt-injection flag: its leading [PI_DETECTED ...] line(s).
  SELECT DISTINCT ts, 'reply', NULL, NULL,
    substr(nullif(regexp_extract(content_output, '\[PI_DETECTED[^\]]*\]'), ''), 1, 2000),
    NULL, NULL, NULL, response_id
  FROM e
  WHERE content_output LIKE '%[PI_DETECTED%'
)
SELECT strftime(ts, '%Y-%m-%d %H:%M:%S.%f') AS ts, kind, tool, tool_call_id, text, decision, decision_source, error_type, message_id
FROM (SELECT * FROM prompts UNION ALL SELECT * FROM calls UNION ALL SELECT * FROM flags)
-- ALL: rows sharing a ts keep one order, so the 500 cut is the same every run.
ORDER BY ALL
LIMIT 500
