-- DuckDB SQL version of ../prompts.sql: one row per prompt (turn) in one session.
-- Trino turns an unpaired UTF-16 surrogate escape into '?', which DuckDB's JSON parser rejects, so such escapes
-- become '?' before parsing, as in ../snowflake/prompts.sql; text holding a raw CHR(1) to CHR(3), the markers
-- that step uses, isn't valid JSON for Trino either. json_value reads a part's content as json_extract_scalar
-- does: NULL for an object or array. Known difference: of a repeated key, DuckDB reads the first value and Trino
-- the last; agents' JSON has none.
WITH ev AS (
  SELECT
    lower(replace(e.agent, 'AGENT_IDENTITY_', '')) AS agent,
    coalesce(lower(e.user_email), lower(m.owner_email)) AS person,
    e.session_id, e.ts, e.event_name, e.signal, e.operation, e.tool_call_id,
    CASE WHEN (e.input_tokens IS NOT NULL OR e.cost_usd IS NOT NULL) AND e.operation IS DISTINCT FROM 'invoke_agent'
      THEN e.model END AS priced_model,
    e.input_tokens, e.output_tokens, e.cost_usd, e.content_input, e.content_output,
    -- Prompt rows: the agents' prompt events, and Copilot's chat spans (its only carrier of prompt text).
    e.content_input IS NOT NULL AND (e.event_name IN ('user_prompt', 'beforeSubmitPrompt')
      OR (e.signal = 'span' AND e.operation = 'chat')) AS is_prompt,
    e.content_output IS NOT NULL AND (e.event_name IN ('assistant_response', 'afterAgentResponse', 'agent_response')
      OR (e.signal = 'span' AND e.operation = 'chat')) AS is_response
  FROM agent_events e
  LEFT JOIN device_owner_mappings m ON m.device_native_id = e.device_native_id
  WHERE e.ts >= {{since}} AND e.session_id = {{session_id}}
    AND lower(replace(e.agent, 'AGENT_IDENTITY_', '')) = {{agent}}
    AND coalesce(lower(e.user_email), lower(m.owner_email)) IS NOT DISTINCT FROM {{person}}
),
parsed AS (
  -- msgs: [input, output], each as a JSON array, or NULL when it isn't one.
  SELECT ev.*, list_transform([content_input, content_output], lambda s: CASE WHEN NOT regexp_matches(s, '[\x01-\x03]') THEN
    try(CAST(CAST(replace(regexp_replace(regexp_replace(regexp_replace(replace(s, '\\', chr(1)),
      '\\u([dD][89abAB][0-9a-fA-F]{2})\\u([dD][c-fC-F][0-9a-fA-F]{2})', chr(2) || '\1' || chr(3) || '\2', 'g'),
      '\\u[dD][89a-fA-F][0-9a-fA-F]{2}', '?', 'g'),
      chr(2) || '([0-9a-fA-F]{4})' || chr(3) || '([0-9a-fA-F]{4})', '\\u\1\\u\2', 'g'), chr(1), '\\') AS JSON) AS JSON[])) END) AS msgs
  FROM ev
),
txt AS (
  SELECT parsed.*,
    CASE WHEN is_prompt THEN coalesce(
      -- Text of the last user message in the JSON message array.
      try(array_to_string(list_transform(
        CAST(list_filter(msgs[1], lambda x: x ->> '$.role' = 'user')[-1] -> '$.parts' AS JSON[]),
        lambda p: coalesce(json_value(p, '$.content') ->> '$', '')), chr(10))),
      -- Unparseable log content is shown raw; a Copilot span with no user message continues the current turn.
      CASE WHEN signal = 'log' THEN content_input END)
    END AS prompt_text,
    CASE WHEN is_response THEN coalesce(
      try(array_to_string(flatten(list_transform(
        list_filter(msgs[2], lambda x: x ->> '$.role' = 'assistant'),
        lambda x: list_transform(CAST(x -> '$.parts' AS JSON[]), lambda p: coalesce(json_value(p, '$.content') ->> '$', '')))),
        chr(10))),
      content_output)
    END AS response_text
  FROM parsed
),
starts AS (
  SELECT txt.*,
    -- A Copilot tool loop repeats the same user message on every chat span: only a changed message starts a turn.
    prompt_text IS NOT NULL AND (signal = 'log' OR prompt_text IS DISTINCT FROM
      lag(prompt_text) OVER (PARTITION BY agent, person, session_id, prompt_text IS NOT NULL ORDER BY ts)) AS is_start
  FROM txt
),
turns AS (
  SELECT starts.*,
    max(CASE WHEN is_start THEN ts END) OVER (PARTITION BY agent, person, session_id ORDER BY ts
      ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS turn_ts
  FROM starts
)
SELECT
  agent, person, session_id,
  strftime(turn_ts, '%Y-%m-%d %H:%M:%S.%f') AS ts,
  strftime(max(ts), '%Y-%m-%d %H:%M:%S.%f') AS ended_at,
  substr(max(CASE WHEN is_start AND ts = turn_ts THEN prompt_text END), 1, 4000) AS prompt,
  substr(max_by(response_text, CASE WHEN response_text IS NOT NULL THEN ts END), 1, 2000) AS response,
  string_agg(DISTINCT priced_model, ', ' ORDER BY priced_model) AS models,
  count(DISTINCT CASE WHEN operation = 'execute_tool' THEN tool_call_id END)
    + count(*) FILTER (WHERE operation = 'execute_tool' AND tool_call_id IS NULL AND signal = 'span') AS tool_calls,
  sum(CASE WHEN operation IS DISTINCT FROM 'invoke_agent' THEN input_tokens END) AS input_tokens,
  sum(CASE WHEN operation IS DISTINCT FROM 'invoke_agent' THEN output_tokens END) AS output_tokens,
  sum(cost_usd) AS cost_usd
FROM turns
WHERE turn_ts IS NOT NULL
GROUP BY agent, person, session_id, turn_ts
ORDER BY session_id, ts
