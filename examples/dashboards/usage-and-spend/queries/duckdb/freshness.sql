-- DuckDB SQL version of ../freshness.sql.
SELECT strftime(max(ingested_at), '%Y-%m-%d %H:%M:%S.%f') AS ingested_through,
       strftime(max(ts), '%Y-%m-%d %H:%M:%S.%f') AS events_through
FROM agent_events
