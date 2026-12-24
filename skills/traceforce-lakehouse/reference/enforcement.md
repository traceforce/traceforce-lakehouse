# Enforcement outcomes

Was an action actually blocked (vs just warned)? The findings tables record only what was
*detected*, and denied attempts are not stored as findings. As of ENG-654 the outcome is
recorded directly — see the authoritative source below. Historically it had to be reconstructed
from the agent_events logs per agent using the literals further down; that path is now the
fallback, not the primary answer.

**Authoritative source (ENG-654): the `enforcement_events` table.** Scout's hooks now record what
they enforce (and Scout's proxy and browser extension record the Identity Federation sign-ins they
block, and the proxy the Claude and ChatGPT prompts it refuses for their plan) — block/warn × deny/ask/deny_once/allowed_after_warn, per control and surface, plus
the user's approval of an ask (`ask_approved`, written by the collector) — as a
structured, append-only ledger, mirrored to the lakehouse as `enforcement_events` (see
`tables/enforcement_events.md`). Prefer it for "what did TraceForce prevent" — **when it has
coverage**: the ledger is feature-flagged (`enable_enforcement_events`, default OFF) and newer than
the activity it audits, so an EMPTY table, or a question about a period before the ledger's own
`MIN(detected_at)` **or after its newest row (`MAX(created_at)`)**, means "not recorded", never
"nothing prevented". The upper bound matters daily: the ledger mirrors once a day (12:30 UTC, from
the ~11:00 export) while `agent_events` loads hourly, so "today" / "last 24h" questions sit mostly
ahead of the ledger. In those cases fall back to the per-agent `agent_events` heuristics below and
say so: the answer's coverage is partial. **Covered is not complete:** inside those bounds a device
that was offline (its records upload later), an org that toggled the flag, or a device on a scout
build older than the ledger writes no rows for that time, and the bounds cannot show it — when
completeness matters, say so and check the devices' scout versions in `device_component_versions`
(`component = 'scout'`, judged by `updated_at`). (The ledger is the only structured enforcement
record: scout consumes the hook's enforcement records into it and does NOT store them as telemetry,
so `agent_events` has no `traceforce.enforcement` rows to fall back to.)

What counts as **prevented** (the incident-triage tile applies the same rule):

- `deny` — always.
- `deny_once` — unless an `allowed_after_warn` shares its `(org_id, correlation_id)`: the hook stamps
  the same `correlation_id` on a warn and its later override, so an overridden warn is not a
  prevention.
- `ask` — the agent's own approval dialog. It counts as prevented **unless there is proof the user
  approved it**: an `ask_approved` row in the ledger on the same session, `tool_use_id`,
  `agent_type` and device (or where either device is unknown; newer scout records it, ENG-1179), or, for asks from older collectors, `agent_events`
  on the same session, `tool_call_id` and device (the telemetry's device resolved as
  `reference/identity.md` says, `device_uuid` first; or where either device is unknown): Claude-family on the `tool_decision`
  (`decision = 'accept'` = approved), Copilot on its `execute_tool` span (a clean span = approved;
  `error_type` `denied`/`cancelled` = refused — its permission span has no call id, so key on the
  `execute_tool` span). Check both: a newer collector's approval is in the ledger, an older one's
  only in `agent_events`. An unanswered or unresolved ask stays prevented. One
  exception: a `tool_decision` reject whose `json_extract_scalar(attrs_json, '$.source') = 'hook'`
  is a user-installed hook refusing what TraceForce only asked (see ENG-1213 below) — the user's
  prevention, not TraceForce's, so it is not counted.
- `allowed_after_warn` — never (the user went ahead).
- `ask_approved` — never: it is not an attempt but the approval of an `ask` (see above). The
  collector writes it only for an ask TraceForce raised, from the agent's own telemetry (a Claude
  Code `tool_decision` accept, or the Copilot `execute_tool` span of the call ending without a
  `denied`/`cancelled` error). A declined or unanswered ask has no such row.
- **Pending:** a `deny_once` or `ask` not yet resolved as above, detected less than 60 minutes (the
  deny-once window) before the ledger's newest row `MAX(created_at)`, may still get its override in
  the next export, so it is pending, not prevented. The recipe below reports pending separately.

**Count ATTEMPTS — one blocked action = 1.** Each file keeps its own ledger row (audit detail; each
file's override pairs on its own `correlation_id`), but a count is per attempt:

- A row's **attempt id** is `message_external_id` on a prompt surface (`prompt`, `prompt_file`) and
  `tool_use_id` on a tool surface (`tool_call`, `file_read`), within its session on one device and
  agent: call and message ids repeat across devices and agents, so key on `agent_type`,
  `device_id` and the session together.
- Rows that share an attempt id **or** a `correlation_id` are ONE attempt, transitively (connected
  components over both kinds of id): a prompt naming three flagged files writes three rows (one
  `correlation_id` per file) under one message id; a warned call's same-turn retries share one
  `correlation_id` under new `tool_use_id`s. Never fold each `correlation_id` onto its smallest
  attempt id on its own: the result would depend on how the ids sort.
- Scout mints a fresh `record_id` per PROCESS, so a double-registered hook (an exec-form and a
  shell-form copy of one `PreToolUse`) writes TWO rows for ONE call — they share the `tool_use_id`,
  so they fold into one attempt too. Never count raw `record_id` rows.
- A row with no correlation id and no attempt id (Cursor's file-read and MCP callbacks, Copilot's
  prompt blocks, a Claude prompt the proxy refused for its plan) is clustered instead: rows with the
  same session, kind (sensitive data, Identity Federation, or a risky action for the containment and
  MCP controls), prompt-or-tool, tool name, description and mode are
  one attempt when they land within 3 seconds. The tile keeps the first copy and drops any copy within
  3 seconds of the last copy it kept; the SQL below starts a new attempt after any gap over 3 seconds.
  They differ only for a run of copies each under 3 seconds apart that lasts longer than 3 seconds,
  which a double-fired hook does not produce.
- An Identity Federation sign-in row (`surface = 'sign_in'`) has no session or attempt id.
  Before upload, the proxy records one attempt for repeated blocked email steps with the same
  agent, device and email within 60 seconds of the previous step. The extension records each flow
  and account once. For the same Google refusal, the proxy and extension share a record ID, so
  even a later retry on the same Google sign-in page with the same account can remain one row.
  The tile and SQL group the rows they receive by agent, device and account (`account_email`).
  A gap over 60 seconds starts a new attempt. Retries within a minute of the previous row
  stay one attempt. Each email tried is its own attempt, so the
  count matches the rows Policy Enforcement Tracking lists. The tile groups before its day and person
  filters, and the SQL reads sign-ins from before its period, so both pick attempts by their first row.
  Count each sign-in with no device id separately. After a device is deleted, the remaining ledger
  rows cannot prove that two sign-ins came from the same device. Exclude rows without a known
  enforcement time (`detected_at`) from time-bounded counts.
- An attempt is prevented when any of its rows is (a file the user let through leaves the others
  prevented); it is pending only when every row is pending.

The recipe (Athena/Trino; translate as the engine sections of SKILL.md say), for the last 30 days:

```sql
WITH ev AS (
  -- The period you are asking about (bound on detected_at, the enforcement time). Sign-ins are also
  -- read from before it: an attempt that began before the period is not counted in it (below).
  SELECT *,
         CASE WHEN surface IN ('prompt', 'prompt_file') THEN message_external_id ELSE tool_use_id END AS attempt_id,
         NULLIF(correlation_id, '') AS corr,
         CASE WHEN detected_at < current_timestamp - INTERVAL '30' DAY THEN 1 ELSE 0 END AS before_period
  FROM enforcement_events
  WHERE detected_at IS NOT NULL
    AND (detected_at >= current_timestamp - INTERVAL '30' DAY OR surface = 'sign_in')
),
-- A deny_once the user re-submitted past: its allowed_after_warn shares the correlation_id
-- (searched over the whole ledger: an override can land just after the period).
overridden AS (
  SELECT DISTINCT org_id, correlation_id FROM enforcement_events
  WHERE action = 'allowed_after_warn' AND NULLIF(correlation_id, '') IS NOT NULL
),
-- An ask the user approved, recorded in the ledger by newer collectors (ENG-1179).
ledger_approved AS (
  SELECT DISTINCT org_id, conversation_external_id, tool_use_id, agent_type, device_id FROM enforcement_events
  WHERE action = 'ask_approved' AND NULLIF(tool_use_id, '') IS NOT NULL
),
-- The telemetry's device, as devices.id: by device_uuid when the row has one, else by serial (reference/identity.md).
-- A uuid with no single device row stays unresolved (never falls back to the serial), and so does a serial held by
-- more than one device row (a shared Windows placeholder serial).
dev_by_uuid AS (
  SELECT device_uuid, MIN(id) AS id FROM devices
  WHERE NULLIF(device_uuid, '') IS NOT NULL GROUP BY device_uuid HAVING COUNT(*) = 1
),
dev_by_serial AS (
  SELECT device_native_id, MIN(id) AS id FROM devices
  WHERE NULLIF(device_native_id, '') IS NOT NULL GROUP BY device_native_id HAVING COUNT(*) = 1
),
-- Asks from older collectors are resolved from the agent's own telemetry on the same call: approved (Claude accept, or a
-- clean Copilot execute_tool span), or refused by a user-installed hook (Claude reject, source hook). Per device, so
-- one device's answer never settles another device's ask that shares the session and call ids.
ask_outcome AS (
  SELECT session_id, tool_call_id, agent_type, COALESCE(du.id, ds.id) AS device_id,
         MAX(CASE WHEN (event_name = 'tool_decision' AND decision = 'accept')
                    OR (agent = 'AGENT_IDENTITY_GITHUB_COPILOT' AND operation = 'execute_tool' AND signal = 'span'
                        AND COALESCE(error_type, '') NOT IN ('denied', 'cancelled'))
                  THEN 1 ELSE 0 END) AS approved,
         MAX(CASE WHEN event_name = 'tool_decision' AND decision = 'reject'
                   AND json_extract_scalar(attrs_json, '$.source') = 'hook'
                  THEN 1 ELSE 0 END) AS user_hook
  FROM agent_events ae
  LEFT JOIN dev_by_uuid du ON du.device_uuid = ae.device_uuid
  LEFT JOIN dev_by_serial ds ON NULLIF(ae.device_uuid, '') IS NULL AND ds.device_native_id = ae.device_native_id
  WHERE tool_call_id IN (SELECT tool_use_id FROM ev WHERE action = 'ask')
  GROUP BY session_id, tool_call_id, agent_type, COALESCE(du.id, ds.id)
),
-- Each ask's telemetry answer, over the outcomes that can be its device's: the same device, or either side unknown
-- (as the ledger match below). One row per ask, so several matching outcomes never duplicate it.
ask_answer AS (
  SELECT ev.id, MAX(a.approved) AS approved, MAX(a.user_hook) AS user_hook
  FROM ev
  JOIN ask_outcome a ON ev.action = 'ask' AND a.session_id = ev.conversation_external_id
       AND a.tool_call_id = ev.tool_use_id AND a.agent_type = ev.agent_type
       AND (a.device_id IS NULL OR ev.device_id IS NULL OR a.device_id = ev.device_id)
  GROUP BY ev.id
),
-- Counted rows: everything not let through. final = 0 marks a deny_once / ask still inside its
-- 60-minute override window as of the newest exported row (pending).
counted AS (
  SELECT ev.*,
         CASE WHEN ev.action IN ('deny_once', 'ask')
               AND ev.detected_at + INTERVAL '60' MINUTE >= (SELECT MAX(created_at) FROM enforcement_events)
              THEN 0 ELSE 1 END AS final
  FROM ev
  LEFT JOIN overridden o ON o.org_id = ev.org_id AND o.correlation_id = ev.corr
  LEFT JOIN ask_answer a ON a.id = ev.id
  LEFT JOIN ledger_approved la ON ev.action = 'ask' AND la.org_id = ev.org_id
       AND la.conversation_external_id = ev.conversation_external_id
       AND la.tool_use_id = ev.tool_use_id AND la.agent_type = ev.agent_type
       AND (la.device_id IS NULL OR ev.device_id IS NULL OR la.device_id = ev.device_id)
  WHERE ev.action = 'deny'
     OR (ev.action = 'deny_once' AND o.correlation_id IS NULL)
     OR (ev.action = 'ask' AND la.tool_use_id IS NULL AND COALESCE(a.approved, 0) = 0 AND COALESCE(a.user_hook, 0) = 0)
),
keyed AS (
  SELECT counted.*,
         CASE WHEN NULLIF(attempt_id, '') IS NOT NULL
              THEN concat('a|', org_id, '|', agent_type, '|', COALESCE(device_id, ''), '|',
                          conversation_external_id, '|', attempt_id) END AS own_key,
         CASE WHEN corr IS NOT NULL THEN concat('c|', org_id, '|', corr) END AS corr_key
  FROM counted
),
-- Attempts are connected components over shared ids (an attempt id OR a correlation_id, transitively):
-- each round gives every id the smallest label among its neighbours, so the result never depends on
-- how the ids sort. Four rounds join ids up to four links apart; the hook's attempts are one or two.
edges AS (
  SELECT own_key AS a, corr_key AS b FROM keyed WHERE own_key IS NOT NULL AND corr_key IS NOT NULL
  UNION ALL
  SELECT corr_key AS a, own_key AS b FROM keyed WHERE own_key IS NOT NULL AND corr_key IS NOT NULL
),
l0 AS (
  SELECT DISTINCT k AS node, k AS lbl
  FROM (SELECT own_key AS k FROM keyed UNION ALL SELECT corr_key AS k FROM keyed) ids
  WHERE k IS NOT NULL
),
l1 AS (SELECT node, MIN(lbl) AS lbl FROM (SELECT node, lbl FROM l0 UNION ALL
         SELECT e.b AS node, l.lbl FROM edges e JOIN l0 l ON l.node = e.a) t GROUP BY node),
l2 AS (SELECT node, MIN(lbl) AS lbl FROM (SELECT node, lbl FROM l1 UNION ALL
         SELECT e.b AS node, l.lbl FROM edges e JOIN l1 l ON l.node = e.a) t GROUP BY node),
l3 AS (SELECT node, MIN(lbl) AS lbl FROM (SELECT node, lbl FROM l2 UNION ALL
         SELECT e.b AS node, l.lbl FROM edges e JOIN l2 l ON l.node = e.a) t GROUP BY node),
l4 AS (SELECT node, MIN(lbl) AS lbl FROM (SELECT node, lbl FROM l3 UNION ALL
         SELECT e.b AS node, l.lbl FROM edges e JOIN l3 l ON l.node = e.a) t GROUP BY node),
-- Rows with no id at all (Cursor file-read / MCP callbacks, Copilot prompts): copies of one hook
-- fire land within 3 seconds, so cluster them on the tile's id-less identity and time. Identity
-- Federation sign-ins (no session) cluster per agent, device and account within 60 seconds instead.
idless AS (
  SELECT final, before_period, detected_at, surface = 'sign_in' AS sign_in,
         CASE WHEN surface = 'sign_in'
              THEN concat('s|', org_id, '|', agent_type, '|',
                          COALESCE(NULLIF(device_id, ''), concat('row:', id)), '|', COALESCE(account_email, ''))
              ELSE concat('t|', org_id, '|', agent_type, '|', COALESCE(device_id, ''), '|', conversation_external_id, '|',
                CASE control WHEN 'sensitive_data' THEN 'sensitive_data'
                             WHEN 'identity_federation' THEN 'identity_federation' ELSE 'risky_action' END, '|',
                CASE WHEN surface IN ('prompt', 'prompt_file') THEN 'prompt' ELSE 'tool_call' END, '|',
                CASE WHEN control = 'identity_federation' THEN 'prompt on a blocked plan'
                     WHEN surface IN ('prompt', 'prompt_file') THEN 'prompt with sensitive data'
                     ELSE COALESCE(tool_name, 'tool') END, '|',
                COALESCE(substr(description, 1, 600), ''), '|', mode) END AS grp
  FROM keyed WHERE own_key IS NULL AND corr_key IS NULL
),
islands AS (
  SELECT final, before_period, grp,
         SUM(CASE WHEN prev IS NULL
                    OR detected_at > prev + (CASE WHEN sign_in THEN INTERVAL '60' SECOND ELSE INTERVAL '3' SECOND END)
                  THEN 1 ELSE 0 END)
           OVER (PARTITION BY grp ORDER BY detected_at ROWS UNBOUNDED PRECEDING) AS n
  FROM (SELECT final, before_period, grp, sign_in, detected_at,
               LAG(detected_at) OVER (PARTITION BY grp ORDER BY detected_at) AS prev
        FROM idless) t
),
attempts AS (
  SELECT l.lbl AS attempt, k.final, k.before_period FROM keyed k JOIN l4 l ON l.node = COALESCE(k.own_key, k.corr_key)
  UNION ALL
  SELECT concat(grp, '|', CAST(n AS VARCHAR)) AS attempt, final, before_period FROM islands
)
-- An attempt is prevented when any of its rows is final; pending only when none is. A sign-in attempt
-- with a row from before the period began there, so it is that period's (as the tile counts it).
SELECT SUM(CASE WHEN f = 1 THEN 1 ELSE 0 END) AS prevented_attempts,
       SUM(CASE WHEN f = 0 THEN 1 ELSE 0 END) AS pending_attempts
FROM (SELECT attempt, MAX(final) AS f FROM attempts GROUP BY attempt HAVING MAX(before_period) = 0) per_attempt
```

It covers
the hook-enforced agents (Claude Code, ChatGPT Codex, GitHub Copilot CLI, Cursor and Claude for
Cowork plan blocks). Identity Federation's sign-in block (`control = 'identity_federation'`,
`surface = 'sign_in'`) records a sign-in stopped by Scout's proxy (Windows and macOS) or browser
extension for a disallowed email domain. The existing Google lookup path can also record a
Gemini refusal. Other sign-in agents are Claude, ChatGPT, Cursor, Microsoft Copilot and GitHub Copilot (Claude Code
and Codex sign in on Claude's and ChatGPT's pages: such a row is filed under the agent the device
enforces Identity Federation on, and under Claude or ChatGPT when it enforces both, its description
then naming both). It also covers Identity Federation's plan block (`control =
'identity_federation'`, `surface = 'prompt'`): a prompt refused because the agent is signed in to an
account on a plan the policy blocks. Prompt hooks cover Claude Code, Codex and Cursor.
Only Identity Federation plan blocks from Cowork's Claude Code hook go to Claude. Other Cowork
controls, including asks, stay with Claude Code. Scout's proxy covers Claude and ChatGPT on
Windows and macOS. A plan block describes the reason (`Personal plan not allowed`) and counts
like any other prompt row. A sign-in or plan block carries its evidence in `account_email` and,
for plan blocks, `account_plan`. A true `account_email_inferred` means the binary processor
filled the email from device discovery. A conflicting plan is unknown. The numeric issue is
classified at ingestion and exported as `issue_detail`, matching `issue_types.issue_detail`.
These rows contain no prompt or `customer_storage` evidence. The per-agent
heuristics below remain the fallback for activity that predates the ledger (or a lakehouse where it
is not yet populated), and for surfaces the hook does not cover — notably the Cowork inline proxy.

**Telling TraceForce's enforcement apart from the user's own hooks and the agent's native prompts
(ENG-1213).** How a TraceForce *warning* surfaces depends on agent and surface: only Claude Code and
GitHub Copilot CLI **tool-call** warns are delivered *as the agent's own permission prompt* (a native
`ask` / `user_*`). Codex and Cursor warns, and **every** prompt-surface or @-file warn on any agent,
are `deny_once` denials instead. Separately, a TraceForce *block* is a hard deny that on Claude looks
identical to a user-installed hook's `tool_decision` `reject`
(`json_extract_scalar(attrs_json, '$.source') = 'hook'`). So the per-agent heuristics below **cannot**
separate them on their own (a `$.source = 'hook'` reject may be TraceForce's block OR the user's hook; a reject on a native `ask` / `user_*` may be a TraceForce tool-call warn OR
the agent's own prompt). The `enforcement_events` ledger is the only reliable discriminator, joined on
`tool_use_id` = `agent_events.tool_call_id` (see `tables/enforcement_events.md` on `tool_use_id` for
the callbacks that supply no per-call id):

- A `tool_decision` `reject` with `$.source = 'hook'`, or any `ask` / `user_*`, with **no**
  `enforcement_events` row on the same `tool_use_id`, is **unknown** — a missing row does NOT prove it
  wasn't TraceForce. Ledger rows go missing in normal operation: the whole ledger is behind the
  `enable_enforcement_events` feature flag (default OFF — an org not opted in has an EMPTY table while
  TraceForce enforces normally), the hook POSTs the record best-effort with no retry (a collector
  restart drops it), the exporter skips a session with no device GUID or scan credentials, a lambda
  savepoint can roll the insert back, and the ledger mirrors to the lakehouse DAILY while
  `agent_events` loads hourly. So treat absence as unknown, never as "not TraceForce".
- A TraceForce `ask` row **plus** a `$.source = 'hook'` reject on the same `tool_use_id` means a
  **user hook** denied what TraceForce only asked about.
- Newer scout builds also stamp the verdict on Claude Code's own `tool_decision` reject, in
  `json_extract_scalar(attrs_json, '$["traceforce.denied_by"]')`: `traceforce` (TraceForce's
  deny / deny_once, or its ask declined by the person), `user_hook` (TraceForce only asked and a
  hook refused), `not_traceforce` (TraceForce let the call through) or `unknown` (no matching
  enforcement record reached the collector, or a reject from any other source). Rows without the
  key predate it; resolve those from the ledger as above.
- The hook's enforcement records are **not** in `agent_events`: each agent's collector transform
  normalizes the record's ids to the standard `gen_ai.*` keys, scout consumes it into the ledger's
  structured event, and then drops it from the telemetry it stores. So there are no
  `traceforce.enforcement` rows to count, join or exclude, and they never touch usage, activity or
  Unattributed counts. The ledger is the only structured record of what TraceForce enforced; when
  it has no coverage (flag off, or a period outside its bounds), the per-agent literals below are
  all that is left — partial by nature. Count a call as TraceForce's only on a ledger row whose
  action is `deny`, `ask` or `deny_once` (an `allowed_after_warn` row is a call we LET THROUGH, an
  `ask_approved` row an ask the user approved).
  A prompt or @-file enforcement has no tool call, and Cursor's file-read and MCP-execution
  callbacks (and its shell callback before cursor-agent 2026.10.01) supply no per-call id, so
  those ledger rows cannot be joined to `agent_events` on `tool_call_id`.

Caveats: older scout builds write **no** ledger rows (use the heuristics for them), and ledger rows
are **unauthenticated claims** — the loopback receiver accepts any local process's record, so use
them to show what TraceForce enforced, never to suppress a finding or incident.

> These are agent/collector *behavior* literals, not schema generated from the proto or
> Terraform, so they can drift when scout or the collector changes. They are verified against
> scout source; re-verify on a scout/collector upgrade. Scout and the binary-processor now DO
> write a structured enforcement outcome into Supabase (ENG-654: `enforcement_events`); prefer
> it, and use these heuristics only where it is absent (pre-ledger activity, uncovered surfaces).

`sd_enforcement` and `containment_enforcement` are the policy MODE that was configured
(warn, block or redact), never the outcome. Whether something was actually blocked lives in the event:

- Claude Code, `event_name = 'tool_decision'`: `decision = 'reject'` with
  `json_extract_scalar(attrs_json, '$.source') = 'hook'` is a hook denying — TraceForce's OR one the
  user installed (ENG-1213 above); without a ledger row (or a `traceforce.denied_by` stamp) it is
  unknown, never proof of a TraceForce block. `source LIKE 'user_%'` is the person declining a dialog (in warn mode that dialog was
  TraceForce's ask; otherwise Claude's own permission prompt). `source = 'config'` is Claude's
  own permission rules, never TraceForce. Values are `accept` / `reject`. The source lives on
  the `tool_decision` row as `$.source`; a rejected call produces no `tool_result` row, and
  `tool_decision` rows. Cowork tasks run TraceForce's Claude Code hook, so a `hook` source on
  Claude alone cannot identify who installed it. Only Cowork Identity Federation plan blocks go
  to Claude's ledger through that hook. Check the ledger for the control and outcome.
- Cowork: scout's inline proxy blocks with an HTTP 403 whose body is
  `{"error":"access_denied","message":"...blocked because it contains sensitive data."}` — the
  phrase is in `message`, not `error`. That body is not itself a log event: scout emits no
  `api_error`; any `api_error` row is Cowork's own telemetry, and the collector sets only
  `error_type` (from `status_code`), nothing under `$.error`. So a naive
  `$.error LIKE '%blocked...%'` predicate does not hold. Treat a Cowork block as not reliably
  detectable from the lake until a live `api_error` capture confirms the attribute and value.
- Cursor, `event_name = 'postToolUseFailure' AND error_type = 'permission_denied'`: TraceForce
  denied it only when BOTH hold — `json_extract_scalar(attrs_json, '$["cursor.error.message"]')`
  contains `[Traceforce` AND the containment mode stamp is present (`containment_enforcement`
  IN ('warn','block')). The tag alone is not enough; a tagged denial with no stamp stays the
  user's own. Cursor rows have no `decision`.
- Copilot: TraceForce *does* enforce on Copilot (a fail-closed policy hook returning
  deny/ask/block, gated on a Copilot rule being enforced), but Copilot rides a trace-only
  pipeline and its spans carry no outcome stamps — the exporter strips `traceforce.*` off
  spans and leaves outcomes `UNSPECIFIED`. The one exception (newer scout, ENG-1179):
  an `execute_tool` span whose call TraceForce asked about carries
  `traceforce.hook_action = ENFORCEMENT_ACTION_ASK`, which is how the collector records an
  approved ask as an `ask_approved` ledger row; it says nothing about denials. So a Copilot denial cannot be attributed to TraceForce from
  the lake: `decision` (`approved` / `cancelled` / `denied-interactively-by-user`) sits on separate
  `span_name = 'permission'` spans that carry no `tool_call_id`, so it cannot be joined to the
  call, and `error_type` (`cancelled` / `denied`) on its `execute_tool` spans is agent-native;
  both are indistinguishable from the user's own dialog. Do not read them as proof TraceForce
  did or didn't act; a real block on Copilot is not observable from Copilot's OWN telemetry — only
  the `enforcement_events` ledger records it, when it has coverage.
- Claude Code sensitive data (prompt blocks): a blocked prompt still emits `user_prompt`
  stamped `sd_enforcement = 'block'`, with matched values masked. Masking is length-preserving:
  each matched value is overwritten with one `*` per byte (newlines kept), so the `*` run is
  exactly as long as the value — there is no fixed-length marker. Detect the block heuristically
  with `event_name = 'user_prompt' AND sd_enforcement = 'block' AND content_input LIKE '%********%'`;
  the eight-`*` run is only a threshold to skip incidental short `*` runs, so it can miss a
  matched value shorter than eight bytes. Needs redaction on (the default); with redaction off,
  prompt blocks are not observable, and blocked prompts never produce a finding row.
- Redacted prompts: `event_name = 'user_prompt' AND sd_enforcement = 'redact'` (from `agent_events`; `enforcement_events` has no redact rows). Count them as prevented, like blocks.
- Cursor sensitive-data blocks are not observable from Cursor's OWN telemetry (no stamp, no
  event) — only the `enforcement_events` ledger records them. The same goes for Codex, which has
  no per-agent literal here at all.
- On the findings tables, `outcome` is execution status and `finding_status` is reviewer
  triage; denied attempts never reach `connector_containment_findings`.
