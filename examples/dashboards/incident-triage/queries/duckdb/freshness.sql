-- DuckDB SQL version of ../freshness.sql.
SELECT
  strftime((SELECT max(created_at) FROM (
     SELECT created_at FROM sensitive_data_findings
     UNION ALL SELECT created_at FROM connector_containment_findings
     UNION ALL SELECT created_at FROM prompt_injection_findings)), '%Y-%m-%d %H:%M:%S.%f') AS findings_through,
  strftime((SELECT max(ingested_at) FROM agent_events), '%Y-%m-%d %H:%M:%S.%f') AS events_through
