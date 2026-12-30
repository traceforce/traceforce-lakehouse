"""Execute the published prevention-count example on synthetic ledger rows."""
import json
from pathlib import Path
import sqlite3
import unittest


class ModelSelectionRecipe(unittest.TestCase):
    def test_two_denials_in_one_chat_are_distinct(self):
        repo = Path(__file__).resolve().parents[2]
        schema = json.loads((repo / "terraform/schema/columns.json").read_text(encoding="utf-8"))
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        for table in ("devices", "enforcement_events", "agent_events"):
            if table == "agent_events":
                columns = [item["name"] for item in schema[table]]
            else:
                columns = [field.partition(":")[0] for field in schema["export_tables"][table]]
            db.execute(f"CREATE TABLE {table} ({', '.join(columns)})")
        db.create_function("concat", -1, lambda *parts: "".join(map(str, parts)))
        db.create_function("json_extract_scalar", 2, lambda *_: None)
        doc = (repo / "skills/traceforce-lakehouse/reference/enforcement.md").read_text(encoding="utf-8")
        sql = doc.split("```sql", 1)[1].split("```", 1)[0]
        # Use seconds from the start of the requested period for SQLite timestamps.
        sql = sql.replace("current_timestamp - INTERVAL '30' DAY", "0")
        sql = sql.replace("INTERVAL '60' MINUTE", "3600").replace("INTERVAL '3' SECOND", "3")
        db.executemany("""
            INSERT INTO enforcement_events
              (id, org_id, device_id, agent_type, conversation_external_id, control,
               surface, mode, action, detected_at, created_at)
            VALUES (?, 'org', 'device', 'claude', 'same-chat', ?, ?, 'block', 'deny', 10, 11)
        """, [
            ("e1", "model_selection", "model_request"),
            ("e2", "model_selection", "model_request"),
            ("e3", "containment", "tool_call"),
            ("e4", "containment", "tool_call"),
        ])
        # Two real model requests plus one double-fired, ID-less tool hook.
        self.assertEqual(db.execute(sql).fetchone()[0], 3)


if __name__ == "__main__":
    unittest.main()
