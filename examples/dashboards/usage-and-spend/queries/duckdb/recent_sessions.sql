-- DuckDB SQL version of ../recent_sessions.sql: the 30 most recent sessions started at or after {{since}}.
-- min(device_native_id) where Athena has arbitrary(), as the Snowflake version does.
WITH e AS (
  SELECT
    lower(replace(ev.agent, 'AGENT_IDENTITY_', '')) AS agent,
    coalesce(lower(ev.user_email), lower(m.owner_email)) AS person,
    ev.session_id, ev.device_native_id, ev.ts,
    CASE WHEN (ev.input_tokens IS NOT NULL OR ev.cost_usd IS NOT NULL) AND ev.operation IS DISTINCT FROM 'invoke_agent'
      THEN ev.model END AS priced_model,
    ev.prompt_id, ev.generation_id, ev.tool_call_id, ev.signal, ev.operation, ev.input_tokens, ev.output_tokens, ev.cost_usd
  FROM agent_events ev
  LEFT JOIN device_owner_mappings m ON m.device_native_id = ev.device_native_id
  -- A day of slack so a session's events just before its start still count; HAVING drops older starts.
  WHERE ev.ts >= {{since}} - INTERVAL 1 DAY AND ev.session_id IS NOT NULL
    AND ({{agent}} IS NULL OR lower(replace(ev.agent, 'AGENT_IDENTITY_', '')) = {{agent}})
)
SELECT
  agent, person, session_id,
  min(device_native_id) AS device_native_id,
  strftime(min(ts), '%Y-%m-%d %H:%M:%S.%f') AS started_at,
  strftime(max(ts), '%Y-%m-%d %H:%M:%S.%f') AS ended_at,
  string_agg(DISTINCT priced_model, ', ' ORDER BY priced_model) AS models,
  count(DISTINCT coalesce(prompt_id, generation_id)) AS prompts,
  count(DISTINCT CASE WHEN operation = 'execute_tool' THEN tool_call_id END)
    + count(*) FILTER (WHERE operation = 'execute_tool' AND tool_call_id IS NULL AND signal = 'span') AS tool_calls,
  sum(CASE WHEN operation IS DISTINCT FROM 'invoke_agent' THEN input_tokens END) AS input_tokens,
  sum(CASE WHEN operation IS DISTINCT FROM 'invoke_agent' THEN output_tokens END) AS output_tokens,
  sum(cost_usd) AS cost_usd
FROM e
GROUP BY agent, person, session_id
HAVING min(ts) >= {{since}}
ORDER BY min(ts) DESC, session_id, agent, person
LIMIT 30
