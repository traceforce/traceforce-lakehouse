"""Run the documented prevention count locally with sign-ins around the period start."""
import json
import pathlib
import sqlite3
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[2]


class SignInAttempts(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        schema = json.loads((ROOT / "terraform/schema/columns.json").read_text(encoding="utf-8"))
        for table in ("devices", "enforcement_events", "agent_events", "issue_types"):
            if table == "agent_events":
                names = [col["name"] for col in schema[table]]
            else:
                names = [col.split(":")[0] for col in schema["export_tables"][table]]
            self.db.execute(f"CREATE TABLE {table} ({', '.join(names)})")

        # SQLite uses seconds here. Put the start of the 30-day window at zero.
        doc = (ROOT / "skills/traceforce-lakehouse/reference/enforcement.md").read_text(encoding="utf-8")
        sql = doc.split("```sql", 1)[1].split("```", 1)[0]
        self.query = sql.replace("current_timestamp - INTERVAL '30' DAY", "0")
        for interval, seconds in (("'60' MINUTE", 3600), ("'60' SECOND", 60), ("'3' SECOND", 3)):
            self.query = self.query.replace("INTERVAL " + interval, str(seconds))
        self.db.create_function("concat", -1, lambda *args: "".join(str(x) for x in args if x is not None))
        self.db.create_function("json_extract_scalar", 2, lambda *_: None)  # no telemetry in this fixture

    def count(self, *rows):
        self.db.executemany(
            """INSERT INTO enforcement_events
               (id, org_id, agent_type, control, mode, action, surface, detected_at, device_id, account_email)
               VALUES (?, 'org', 'claude', 'identity_federation', 'block', 'deny', 'sign_in', ?, ?, ?)""",
            [(str(i), *row) for i, row in enumerate(rows)],
        )
        return self.db.execute(self.query).fetchone()[0] or 0

    def test_issue_join_keeps_unclassified_events_and_skips_global_types(self):
        doc = (ROOT / "skills/traceforce-lakehouse/reference/joins.md").read_text(encoding="utf-8")
        query = doc.split("## Identity Federation event to its issue type", 1)[1].split("```sql", 1)[1].split("```", 1)[0]
        self.db.execute("""INSERT INTO issue_types (issue_detail, applicable_to, name)
                           VALUES ('email', 'global', 'Baseline'), ('email', 'instance', 'Blocked account')""")
        self.db.execute("""INSERT INTO enforcement_events (id, control, issue_detail)
                           VALUES (1, 'identity_federation', 'email'), (2, 'identity_federation', NULL),
                                  (3, 'identity_federation', 'other'), (4, 'sensitive_data', NULL)""")
        self.assertCountEqual(self.db.execute(query).fetchall(), [
            (1, "email", "Blocked account"), (2, None, None), (3, "other", None),
        ])

    def test_undated_row_does_not_enter_the_period(self):
        self.assertEqual(self.count((None, "device", "one@example.com")), 0)

    def test_deleted_devices_stay_separate(self):
        self.assertEqual(self.count((1, None, "one@example.com"), (41, None, "one@example.com")), 2)

    def test_each_account_starts_its_own_chain_before_the_period_filter(self):
        self.assertEqual(self.count(
            (-1, "d", "one@example.com"), (59, "d", "one@example.com"),
            (60, "d", "two@example.com"), (120, "d", "one@example.com"),
        ), 2)


if __name__ == "__main__":
    unittest.main()
