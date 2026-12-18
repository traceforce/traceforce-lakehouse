-- Every finding from the last 90 days, one row each, in one shape across the three findings tables. As the console
-- does by default, it leaves out findings the AI review dismissed (review_verdict false_positive or benign_positive).
-- The page groups them into incidents (one per session) and ranks those by severity: the criticality of each
-- finding's issue type, pinned to applicable_to = 'instance' because issue_types can also have a 'global' row.
-- Person is the conversation's signed-in account (no deleted_at filter: a signed-out account still owns its
-- past findings). Agent is that account's agent_type as a key like 'claude_code'; when agent_type is empty (older
-- lakehouses) or a number (an agent newer than the exporter), it falls back to the catalog name as a key, then
-- to the agent the session's events name, else NULL.
WITH f AS (
  SELECT id, 'sensitive_data' AS kind, conversation_id, device_id, message_timestamp AS at, finding_status AS status,
         category, type, NULL AS outcome,
         -- Where the match is; the matched value itself is never in the lake.
         CASE WHEN file_id IS NOT NULL THEN 'in an attached file' ELSE 'in a message' END
           || CASE WHEN encoding_type IS NOT NULL THEN ' (' || encoding_type || ' encoded)' ELSE '' END AS detail,
         message_external_id, NULL AS tool_use_id, issue_detail
  FROM sensitive_data_findings
  WHERE message_timestamp >= date_add('day', -90, current_date)
    AND (review_verdict IS NULL OR review_verdict NOT IN ('false_positive', 'benign_positive'))
  UNION ALL
  SELECT id, 'risky_action', conversation_id, device_id, detected_at, finding_status,
         risky_action_category, risky_action_subcategory, outcome,
         op || ' via ' || tool_name || CASE WHEN operation <> '' THEN ': ' || operation ELSE '' END,
         NULL, tool_use_id, issue_detail
  FROM connector_containment_findings
  WHERE detected_at >= date_add('day', -90, current_date)
    AND (review_verdict IS NULL OR review_verdict NOT IN ('false_positive', 'benign_positive'))
  UNION ALL
  SELECT id, 'prompt_injection', conversation_id, device_id, detected_at, finding_status,
         'prompt_injection', 'prompt_injection', NULL, description, message_external_id, NULL, issue_detail
  FROM prompt_injection_findings
  WHERE detected_at >= date_add('day', -90, current_date)
    AND (review_verdict IS NULL OR review_verdict NOT IN ('false_positive', 'benign_positive'))
),
ev AS (
  SELECT session_id, arbitrary(lower(replace(agent, 'AGENT_IDENTITY_', ''))) AS agent
  FROM agent_events
  WHERE ts >= date_add('day', -91, current_date) AND session_id IS NOT NULL
  GROUP BY session_id
)
SELECT
  f.id, f.kind, cast(f.at AS varchar) AS at, cast(date(f.at) AS varchar) AS day, f.status,
  f.category, f.type, sdt.name AS type_name, f.outcome, substr(f.detail, 1, 600) AS detail, f.message_external_id, f.tool_use_id, it.criticality,
  lower(a.agent_email) AS person,
  coalesce(CASE WHEN regexp_like(a.agent_type, '^[0-9]*$') THEN NULL ELSE lower(a.agent_type) END,
           regexp_replace(lower(ct.agent_name), '[^a-z0-9]+', '_'), ev.agent) AS agent,
  c.conversation_external_id AS session_id, c.name AS session_name,
  coalesce(d.friendly_name, d.device_native_id) AS device
FROM f
JOIN agent_conversations c ON c.id = f.conversation_id
JOIN agent_accounts a ON a.id = c.agent_account_id
LEFT JOIN agent_catalog ct ON ct.agent_type = a.agent_type
LEFT JOIN ev ON ev.session_id = c.conversation_external_id
LEFT JOIN devices d ON d.id = f.device_id
LEFT JOIN issue_types it ON it.issue_detail = f.issue_detail AND it.applicable_to = 'instance'
LEFT JOIN org_sensitive_data_custom_types sdt ON sdt.type = f.type
ORDER BY f.at
