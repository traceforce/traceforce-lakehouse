-- DuckDB SQL version of ../unattributed_devices.sql: what TraceForce knows about each unattributed serial.
WITH serials AS (
  SELECT DISTINCT ev.device_native_id
  FROM agent_events ev
  LEFT JOIN device_owner_mappings m ON m.device_native_id = ev.device_native_id
  WHERE ev.ts >= current_date - 90
    AND ev.user_email IS NULL AND m.owner_email IS NULL AND ev.device_native_id IS NOT NULL
)
SELECT
  s.device_native_id,
  count(DISTINCT d.id) AS live_devices,
  string_agg(DISTINCT d.friendly_name, ', ' ORDER BY d.friendly_name) AS device_names,
  string_agg(DISTINCT d.platform, ', ' ORDER BY d.platform) AS platforms,
  strftime(max(d.last_seen_at), '%Y-%m-%d %H:%M:%S.%f') AS last_seen_at,
  CASE WHEN bool_or(m.device_native_id IS NOT NULL) THEN 'MDM record, no owner' ELSE 'No MDM record' END AS mdm_status,
  string_agg(DISTINCT lower(a.agent_email), ', ' ORDER BY lower(a.agent_email)) AS accounts
FROM serials s
LEFT JOIN devices d ON d.device_native_id = s.device_native_id AND d.deleted_at IS NULL
LEFT JOIN device_owner_mappings m ON m.device_native_id = s.device_native_id
LEFT JOIN agent_accounts a ON a.device_id = d.id AND a.deleted_at IS NULL AND a.agent_email IS NOT NULL AND a.agent_email <> ''
GROUP BY s.device_native_id
ORDER BY 1
