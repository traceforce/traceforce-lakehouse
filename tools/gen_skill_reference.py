#!/usr/bin/env python3
"""Generate the skill's schema reference from the canonical column lists.

Single source of truth for column names/types is terraform/schema/columns.json, consumed by the
cloud modules (terraform/aws/athena, terraform/gcp, terraform/snowflake/core, terraform/azure/databricks) and this script. This script adds meaning: per-column
notes and join rules, and writes skills/traceforce-lakehouse/reference/*.md. Re-run after editing
columns.json; commit the output.

Enum columns are decoded to human-readable text at export time (decode-at-export), so the
mirror already stores strings (e.g. op = 'delete', category = 'credentials',
finding_status = 'awaiting_review'); there is no integer-decode ring here. The only code
left is the join key mcp_server_type, resolved via the catalogs.
"""
import json, pathlib, sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCHEMA = ROOT / "terraform" / "schema" / "columns.json"
OUT = ROOT / "skills" / "traceforce-lakehouse" / "reference"

# ----------------------------------------------------------------------------- tables

# Postgres unique constraints (informational: Iceberg/Athena enforce nothing; the mirror is keyed by id).
UNIQUE = {
    "devices": ["(org_id, coalesce(device_uuid, device_native_id)): one row per device; a Windows device keyed by GUID may share its serial with others"],
    "sandboxes": ["(org_id, parent_device_id, sandbox_native_id)"],
    "agent_accounts": ["(org_id, device_id, sandbox_id, agent_type, agent_email, agent_org_id), NULLs compared as equal: the same email can have one row per device, per agent, per vendor org"],
    "agent_instances": ["(org_id, device_id, sandbox_id, tenant, agent_type, agent_deployment): one install per form factor and OS user (browser: per web domain)"],
    "agent_instances_accounts": ["(org_id, device_id, sandbox_id, agent_instance_id, agent_account_id)"],
    "device_owner_mappings": ["(org_id, device_native_id): at most one owner per serial"],
    "agent_catalog": ["agent_type", "agent_name", "website"],
    "llm_model_prices": ["model_key"],
    "sensitive_data_findings": ["(org_id, conversation_id, message_external_id, file_id, part_index, start_offset, end_offset, start_line, end_line, rule_id): one row per match location"],
    "org_sensitive_data_custom_types": ["(org_id, type)", "(org_id, lower(trim(name)))"],
    "connector_containment_findings": ["(org_id, conversation_id, tool_use_id): one row per tool call"],
    "prompt_injection_findings": ["(org_id, conversation_id, message_external_id, description), NULLs compared as equal: one row per flagged message per distinct description"],
    "agent_conversations": ["(org_id, agent_account_id, conversation_external_id): the SAME external id can exist under two accounts, so a join on conversation_external_id alone may fan out; match the account too when you can"],
    "agent_conversation_files": ["(org_id, conversation_id, message_external_id, file_external_id, archive_inner_path)"],
    "mcp_server_instances": ["(org_id, device_id, sandbox_id, agent_account_id, mcp_server_location, mcp_native_id, project_path): the same server name can appear once per project path"],
    "mcp_server_agent_instances": ["(org_id, device_id, sandbox_id, agent_instance_id, mcp_server_instance_id)"],
    "mcp_servers": ["(org_id, mcp_server_type): one rollup per product per org"],
    "mcp_catalog": ["mcp_server_type", "mcp_server_name"],
    "org_mcp_catalog": ["(org_id, mcp_server_type)", "(org_id, mcp_server_name)"],
    "mcp_categories": ["id only"],
    "agents": ["(org_id, agent_type, plan): one rollup per agent and plan per org"],
    "agent_issues": ["(org_id, device_id, sandbox_id, agent_instance_id, agent_account_id, issue_type_control_id), NULLs compared as equal", "(org_id, cloud_agent_id, issue_type_control_id) when cloud_agent_id is set"],
    "mcp_server_issues": ["(org_id, device_id, sandbox_id, mcp_server_instance_id, issue_type_control_id), NULLs compared as equal"],
    "issue_type_controls": ["(org_id, issue_type_id)"],
    "issue_types": ["(issue_detail, applicable_to): one issue_detail can have an 'instance' and a 'global' row"],
    "user_groups": ["(org_id, idp_integration_id, external_id) for synced groups"],
    "user_group_members": ["(org_id, user_group_id, member_email), including removed (deleted_at set) rows"],
    "user_group_devices": ["(org_id, device_id, user_group_id)"],
    "idp_directory_users": ["(idp_integration_id, external_user_id): the same person appears once per directory; email is not unique"],
    "device_component_versions": ["(org_id, device_id, component, instance_id), NULLs compared as equal"],
    "enforcement_events": ["(org_id, record_id): the ledger's dedup key (a redelivered upload no-ops), NOT one prevention per action. Scout mints a fresh record_id in every PROCESS, so a double-registered hook (an exec-form and a shell-form copy of one PreToolUse fire for the same command) emits TWO deny/ask rows for ONE action. Count prevention by ATTEMPT, never by raw record_id row: the rule and its SQL are in reference/enforcement.md.", "(org_id, correlation_id) WHERE action = 'allowed_after_warn': one override per warning episode; a fresh warning after the deny-once marker expires gets a new correlation_id and its own override row"],
}
COMMON = {
    "id": "Primary key (uuid as text).",
    "org_id": "Your TraceForce org id. Constant within this lakehouse.",
    "created_at": "Row created (UTC).",
    "updated_at": "Row last updated (UTC).",
    "last_seen_at": "Most recent check-in that observed this row (UTC).",
    "last_active_at": "Most recent activity (UTC); NULL if never active.",
    "deleted_at": "Soft delete. NULL = live. Filter `deleted_at IS NULL` for the current inventory.",
    "device_id": "→ devices.id",
    "sandbox_id": "→ sandboxes.id; NULL when the row is about the host device itself.",
    "customer_storage": "JSON text: a pointer into the customer's BYO storage bucket; provider is 'gcs', 's3' or 'azure_blob'. On conversations it locates the session's uploaded activity objects; on findings it locates the evidence object holding the verbatim matched value / tool input; on enforcement_events it locates the verbatim blocked prompt / tool input. NULL when BYO storage is unconfigured or the source object is empty. Evidence is not in the lake by design; see reference/redaction.md.",
    "conversation_storage": "JSON text: a pointer into the customer's BYO storage bucket to the conversation or activity object the finding came from. Not a join key: reach the finding's events through the joins above. NULL when BYO storage is unconfigured or that object is empty.",
    # AI finding review, on the three findings tables.
    "review_verdict": "The AI review's verdict as text: 'true_positive', 'inconclusive', 'false_positive' or 'benign_positive'; NULL = no verdict (no AI review, or reviewed without one: see review_reason). 'false_positive' and 'benign_positive' mean the AI review judged the finding not a real risk; the finding stays in the table. Independent of finding_status, which is the human triage state.",
    "review_reason": "The AI review's reason code as text (the proto FindingReviewReasonCode name without its prefix, lowercased, e.g. 'real_action'); NULL = no AI review: not yet, or never (AI review is off for the org, or the finding was closed or has no stored evidence). Without a verdict it says why: 'not_reviewed_no_evidence' or 'not_reviewed_no_session' (never reviewed), or 'failed' (a try failed: with reviewed_at NULL another try is pending; with reviewed_at set it was the last try). SELECT DISTINCT review_reason for the current list.",
    "reviewed_at": "When the AI review became final (UTC), with or without a verdict; NULL = no final AI review (see review_reason).",
    "review_facts": "JSON text: the facts the AI review established, a key only when known: environment ('prod' / 'non_prod'), user_asked and injection_followed ('yes' / 'no'), injection_source ('file' / 'web_page' / 'tool_output'), went_somewhere ('external' / 'git' / 'file' / 'none_seen'). On sensitive_data_findings also bulk ('yes': TraceForce counted 10 or more findings of the same type in the same message). NULL without a verdict. Read with json_extract_scalar(review_facts, '$.environment').",
    "review_detail_storage": "JSON text: a pointer into the customer's BYO storage bucket to the AI review's explanation file, same shape as customer_storage (provider 'gcs', 's3' or 'azure_blob'). NULL when the review left no explanation.",
    "description": "Catalog description.",
    "website": "Vendor website.",
    "logo_url": "Logo URL.",
}

# Link lifecycle, shared by agent_instances_accounts and mcp_server_agent_instances.
LINK_LAST_SEEN = ("Most recent scan that reported this link (UTC); older than the install's last_seen_at = "
                  "not in the install's latest scan. Links not reported since the column was added (2026-11-05 or shortly after) carry that one backfill timestamp, not their real last report.")
LINK_DELETED = ("Soft delete. NULL = live. Set once the link is gone (a scan shows it removed, or it stops being "
                "reported). A later report clears it. Also set when its device (or sandbox) is deleted.")
TABLES = {
    "devices": dict(
        purpose="One row per device TraceForce has seen (laptops, workstations).",
        joins=["agent_events.device_uuid = devices.device_uuid when the event has one (Windows), else agent_events.device_native_id = devices.device_native_id"],
        notes={"device_native_id": "OS-reported serial (e.g. C02XXXXXXXXX on macOS). Same value as agent_events.device_native_id. Windows serials can be placeholders shared by many machines.",
               "device_uuid": "Windows per-install GUID; NULL on macOS/Linux. Prefer it over the serial for the device join when present.",
               "friendly_name": "Human-readable name (e.g. Jane's MacBook Pro).", "platform": "darwin / windows / linux.",
               "architecture": "CPU architecture (arm64, amd64).", "os_version": "OS version string.", "chip_model": "Chip model when reported.",
               "account_metadata": "JSON text keyed by OS uid/SID; each value is {username, home_directory}. OS user of an install: reference/identity.md."}),
    "sandboxes": dict(
        purpose="Devcontainers / cloud VMs an agent ran in.",
        joins=["sandboxes.parent_device_id = devices.id", "agent_events.sandbox_native_id = sandboxes.sandbox_native_id (reserved; NULL in events today)"],
        notes={"parent_device_id": "→ devices.id of the host.", "sandbox_native_id": "Sandbox identifier; join key to agent_events.sandbox_native_id.",
               "runtime_type": "Sandbox runtime as text ('devcontainer' / 'unspecified').", "workspace_folder": "Workspace path inside the sandbox.", "friendly_name": "Display name.",
               "os_version": "Guest OS version.", "account_metadata": "JSON text; OS users inside the sandbox, same shape as devices.account_metadata."}),
    "agent_accounts": dict(
        purpose="One row per signed-in account: (device, agent, email, vendor org).",
        joins=["agent_accounts.device_id = devices.id AND agent_accounts.agent_type = agent_events.agent_type AND lower(agent_accounts.agent_email) = lower(agent_events.user_email) (enrichment of an event with plan / vendor org; the person is already user_email)",
               "agent_accounts.agent_org_id = agent_events.agent_org_id when both are non-NULL (Claude family)",
               "When reached by id from agent_conversations.agent_account_id, do NOT filter deleted_at: a signed-out account still owns its past findings"],
        notes={"metadata": "JSON text; how the account was discovered: source_identifier, source_deployment_type, user_id.",
               "agent_type": "Which agent product.", "plan": "Account plan (decoded AgentPlanType text, e.g. 'personal', 'enterprise', 'small_business'; 'unknown' for AgentPlanType 0). Counting agents: reference/identity.md.", "tier": "Vendor plan tier text when known.",
               "agent_email": "Email the user authenticated to the agent with. Stored byte-exact; lower() is a tolerance.",
               "agent_org_id": "The AI vendor's workspace/org id (e.g. the Anthropic org for Claude); NULL or '' when the agent has no workspace/org concept.",
               "agent_id": "→ agents.id (the org-level agent rollup).",
               "security_settings": "JSON text; vendor security settings observed for the account.",
               "models_configuration": "JSON text; models configured for the account."}),
    "agent_instances": dict(
        purpose="Installs: one row per device, agent, form factor and OS user (browser: per web domain). Includes agents that never produce an account.",
        joins=["agent_instances.device_id = devices.id AND agent_instances.agent_type = agent_events.agent_type",
               "agent_instances_accounts links an install to the accounts signed in through it"],
        notes={"metadata": "JSON text; how the install was identified: identifier, store_id, heuristic_match_method, heuristic_url, store_error; uid on browser installs (the OS user key). auth_method and model_host_raw are the raw sign-in method and model provider the agent saved locally; prefer model_host over model_host_raw.",
               "agent_type": "Which agent product.", "agent_deployment": "Form factor of this install, as text ('desktop_app' / 'vscode_extension' / 'cli' / 'browser' / 'ai_browser' / 'service' / 'unknown').",
               "tenant": "OS-level user (uid on macOS/Linux, SID on Windows) the install belongs to; for agent_deployment = 'browser' it is the agent's web domain instead. OS user: reference/identity.md.",
               "unknown_plan_reason": "Why the install's plan is unknown, as text ('not_supported' / 'no_account_found' / 'plan_not_shared' / 'api_key' / 'account_unreadable' / 'org_not_found' / 'no_sign_in' / 'cloud' / 'usage_billed'); never NULL, 'unknown' = no reason reported. Meaningful only where the install's plan is unknown: reference/identity.md.",
               "model_host": "Cloud platform serving the agent's models, as text ('aws_bedrock' / 'gcp_vertex' / 'unknown'); never NULL. Filled only for filesystem installs; browser installs are always 'unknown'.",
               "agent_catalog_id": "→ agent_catalog.id (FK); may be NULL — join agent_catalog on agent_type instead.", "configuration": "JSON text; always '{}'.",
               "installations": "JSON text {installations: [{name, path, version}, …]}; '{}' when agent_deployment = 'browser'."}),
    "agent_instances_accounts": dict(
        purpose="Junction: which account is signed in through which install.",
        joins=["agent_instance_id → agent_instances.id", "agent_account_id → agent_accounts.id",
               "A link is live when its deleted_at IS NULL and both parents are live: agent_instances.deleted_at IS NULL AND agent_accounts.deleted_at IS NULL"],
        notes={"agent_instance_id": "→ agent_instances.id", "agent_account_id": "→ agent_accounts.id", "last_seen_at": LINK_LAST_SEEN + " Not for agent_deployment = 'browser', whose profiles scan separately into one install.",
               "deleted_at": LINK_DELETED + " Set at once, to the install's last_seen_at, when the install's unknown_plan_reason becomes 'cloud' or 'api_key'."}),
    "device_owner_mappings": dict(
        purpose="Device owner from your MDM.",
        joins=["device_owner_mappings.device_native_id = agent_events.device_native_id (or = devices.device_native_id)"],
        notes={"mdm_integration_id": "Which MDM integration produced the mapping.", "device_native_id": "Serial as reported by the MDM.",
               "owner_email": "Owner/assigned-user email from your MDM; NULL for shared or bulk-enrolled devices with no assigned user.", "owner_name": "Owner display name from the MDM."}),
    "agent_catalog": dict(
        purpose="Global reference: agent_type → product name, one row per known agent type.",
        joins=["agent_catalog.agent_type = agent_instances.agent_type (or agent_accounts / agent_events.agent_type)"],
        notes={"agent_name": "Display name (Claude Code, Cursor, GitHub Copilot, ChatGPT, ...).", "agent_type": "Join key.",
               "domain": "Vendor domain.",
               "hosts": "JSON array of the network hosts the agent talks to (e.g. [\"chat.deepseek.com\",\"api.deepseek.com\"]), not the marketing `domain`; a value containing '*' is a glob. '[]' when none are curated yet.",
               "origin_country": "Country of origin (e.g. 'China'); NULL when not curated."}),
    "sensitive_data_findings": dict(
        purpose="One row per sensitive-data match (a credential, PII value, ...) found in a prompt/response or an attached file. A match is in an attachment when file_id is set, and in message text when file_id IS NULL.",
        joins=["person: conversation_id → agent_conversations.agent_account_id → agent_accounts.agent_email (NOT NULL; every finding has one; no deleted_at filter). Agent name: that agent_accounts row's agent_type → agent_catalog (findings carry no agent_type)",
               "device owner (secondary, for display): device_id → devices.device_native_id → device_owner_mappings.owner_email",
               "conversation_id → agent_conversations.id → conversation_external_id = agent_events.session_id",
               "file_id → agent_conversation_files.id (file name, type, size)",
               "type = org_sensitive_data_custom_types.type for an org custom type (its name and category); LEFT JOIN, built-in types have no row"],
        notes={"metadata": "JSON text; reviewer close tracking {statusComment, statusUpdatedAt, statusUpdatedBy}; '{}' or NULL until a reviewer closes the finding.",
               "conversation_id": "→ agent_conversations.id (TraceForce uuid, NOT the agent's session id).",
               "file_id": "→ agent_conversation_files.id when the match is in an attachment; NULL for message findings.",
               "message_external_id": "The agent's own id of the source message (Claude prompt/response id, Cursor generation id).",
               "message_timestamp": "When the message was sent (UTC): the column to bound a period on; created_at is when TraceForce recorded it.", "category": "Coarse sensitive-data class as text (e.g. 'credentials'); never NULL, 'unknown' when the rule mapped no class.", "type": "Specific sensitive-data type as text (e.g. 'ssn', 'email_address'); never NULL, 'unknown' when the rule mapped no type. 'custom_<id>' for an org-defined custom type; join org_sensitive_data_custom_types on type for its name and category.",
               "start_offset": "Character offset of the match start from the start of start_line.", "end_offset": "Character offset of the match end (exclusive) from the start of end_line; may be < start_offset when end_line > start_line.",
               "start_line": "0-indexed first line of the match within the scanned text (message or attachment).", "end_line": "0-indexed last line (inclusive).",
               "part_index": "Index of the message part the match is in.", "rule_id": "Detector rule that fired; 'custom-<id>' for an org custom type.",
               "encoding_type": "Set when the value was encoded (e.g. base64) and decoded before matching.",
               "archive_inner_path": "Path inside a zip/tar when the finding is in an archive entry.",
               "finding_status": "Reviewer triage state (text: awaiting_review, under_review, false_positive, revoked, used_in_tests, wont_fix, acknowledged, unknown). Open, as the API counts it, is finding_status IN ('awaiting_review', 'under_review'). Not the enforcement outcome: see reference/enforcement.md (a blocked prompt never produces a finding row).",
               "issue_detail": "Which issue type this finding counts toward (matches issue_types.issue_detail); NULL when it maps to none. Criticality and the matching issue: reference/joins.md."}),
    "org_sensitive_data_custom_types": dict(
        purpose="Your org's custom sensitive-data types: one row per type an admin defined, with its name and category.",
        joins=["org_sensitive_data_custom_types.type = sensitive_data_findings.type (LEFT JOIN: built-in types have no row)"],
        notes={"type": "'custom_<id>'; the same value sensitive_data_findings.type carries for a finding of this type.",
               "category": "Sensitive-data class as text, same vocabulary as sensitive_data_findings.category (e.g. 'credentials').",
               "name": "Display name the admin gave the type."}),
    "connector_containment_findings": dict(
        purpose="One row per risky write/delete a tool attempted through a connector (Bash, Shell, MCP). Denied attempts are NOT stored; only executed/failed ones.",
        joins=["person: conversation_id → agent_conversations.agent_account_id → agent_accounts (no deleted_at filter); device owner via device_id → devices → device_owner_mappings",
               "tool_use_id = agent_events.tool_call_id (same session); the tool_decision row carries the approval source. Cursor rows carry no tool_decision, so join tool_use_id to its postToolUse row instead",
               "conversation_id → agent_conversations.id → conversation_external_id = agent_events.session_id"],
        notes={"metadata": "JSON text; reviewer close tracking {statusComment, statusUpdatedAt, statusUpdatedBy}; '{}' or NULL until a reviewer closes the finding.",
               "conversation_id": "→ agent_conversations.id", "op": "Kind of mutation: 'write' or 'delete' (never NULL).", "tool_name": "The agent's shell tool (e.g. `Bash`, `Shell`) or `MCP:<server>`.",
               "operation": "Display-safe subject of the op: an MCP tool's bare name, or a file path, redacted and truncated to 512 bytes; '' for shell ops (Bash/Shell); the command itself is in the joined agent_events.tool_args.",
               "tool_use_id": "Agent's tool-call id; equals agent_events.tool_call_id.", "prompt_id": "Always NULL here; take prompt_id from the joined agent_events row (tool_use_id = tool_call_id).",
               "hook_event_name": "The agent's own event name for the record that observed it (varies by agent, e.g. `tool_result`, `postToolUse`).", "detected_at": "When the op was observed (UTC); bound periods on this, not created_at.",
               "finding_status": "Reviewer triage state as text (same set as sensitive_data_findings.finding_status); never NULL, starts 'awaiting_review'.", "outcome": "Execution result as text ('executed' / 'failed' / 'unspecified'); never NULL.",
               "risky_action_category": "Grouping of the risky action, as text: 'company_data_or_infra_destroyed' / 'company_systems_changed' / 'device_defenses_disabled_or_wiped' / 'device_or_dev_env_changed'; 'unknown' on rows from older scouts.",
               "risky_action_subcategory": "The specific risky action, as text, grouped by category. Destroyed: 'shared_db_destroyed' / 'cloud_infra_destroyed' / 'connector_records_deleted'; changed: 'cloud_resources_changed' / 'shared_db_written' / 'shared_repo_history' / 'connector_records_written' / 'connector_commands_run'; device defenses: 'core_protection_off' / 'device_wiped' / 'downloaded_code_run' / 'protection_loosened' / 'suspicious_package_installed' / 'device_resources_exhausted'; device or dev environment: 'processes_services_stopped' / 'device_settings_changed' / 'software_installed' / 'local_work_discarded' / 'local_db_changed' / 'local_connector_writes'; 'unknown' on rows from older scouts. New values are added over time: SELECT DISTINCT risky_action_subcategory for the current list.",
               "issue_detail": "Which issue type this finding counts toward (matches issue_types.issue_detail); NULL when it maps to none. Criticality and the matching issue: reference/joins.md."}),
    "prompt_injection_findings": dict(
        purpose="One row per distinct prompt-injection attempt (assistant reply + sanitized description) the agent flagged. A detection record only: nothing was denied or blocked.",
        joins=["person: conversation_id → agent_conversations.agent_account_id → agent_accounts.agent_email (NOT NULL; every finding has one; no deleted_at filter). Agent name: that agent_accounts row's agent_type → agent_catalog (findings carry no agent_type)",
               "device owner (secondary, for display): device_id → devices.device_native_id → device_owner_mappings.owner_email",
               "conversation_id → agent_conversations.id → conversation_external_id = agent_events.session_id; the flagged reply is that session's row with json_extract_scalar(attrs_json, '$[\"gen_ai.response.id\"]') = message_external_id"],
        notes={"metadata": "JSON text; reviewer close tracking {statusComment, statusUpdatedAt, statusUpdatedBy}; '{}' or NULL until a reviewer closes the finding.",
               "conversation_id": "→ agent_conversations.id (TraceForce uuid, NOT the agent's session id).",
               "message_external_id": "The agent's own id of the assistant reply that carried the flag.",
               "description": "Sanitized summary of the attack pattern; NULL when the flag carried none. The origin and quoted instruction are in the flagged reply's leading [PI_DETECTED source=… instruction=… description=…] line(s) in agent_events.content_output; customer_storage holds the same text as an evidence object.",
               "detected_at": "When the flagged reply was sent (UTC): the column to bound a period on; created_at is when TraceForce recorded it.",
               "finding_status": "Reviewer triage state (text: awaiting_review, under_review, false_positive, revoked, used_in_tests, wont_fix, acknowledged, unknown). Open, as the API counts it, is finding_status IN ('awaiting_review', 'under_review').",
               "issue_detail": "Which issue type this finding counts toward (matches issue_types.issue_detail); NULL when it maps to none. Criticality and the matching issue: reference/joins.md."}),
    "agent_conversations": dict(
        purpose="One row per agent session/conversation TraceForce has scanned; created on scan whether or not anything was found. Count findings from the findings tables, not from here.",
        joins=["agent_conversations.conversation_external_id = agent_events.session_id", "agent_account_id → agent_accounts.id", "device_id → devices.id",
               "customer_storage is not a join key to agent_events; use conversation_external_id."],
        notes={"agent_account_id": "→ agent_accounts.id", "conversation_external_id": "The agent's session/conversation id; equals agent_events.session_id.",
               "name": "Conversation title as shown in the agent UI; NULL if untitled.", "is_archived": "Archived in the agent UI.",
               "conversation_create_time": "Agent-reported creation time (UTC).", "conversation_update_time": "Agent-reported last update (UTC)."}),
    "agent_conversation_files": dict(
        purpose="Files attached to conversations (uploads, and long pastes the agent stored as attachments).",
        joins=["agent_conversation_files.id = sensitive_data_findings.file_id", "conversation_id → agent_conversations.id"],
        notes={"conversation_id": "→ agent_conversations.id", "file_external_id": "Agent's own file id.", "file_name": "Original filename.",
               "mime_type": "MIME type or file extension, as the agent reports it; may be empty.", "size_bytes": "Attachment size in bytes as reported; NULL for a zero-byte or unreported attachment (never 0).", "message_external_id": "Agent's id of the message the file was attached to.",
               "message_timestamp": "When it was attached (UTC).", "archive_inner_path": "Entry path when the file is an archive member; '' (never NULL) for a plain file."}),
    "mcp_server_instances": dict(
        purpose="MCP servers configured on a device for an agent.",
        joins=["lower(mcp_server_instances.mcp_native_id) = lower(agent_events.mcp_server_name) AND mcp_server_instances.agent_type = agent_events.agent_type, on the same device via mcp_server_instances.device_id → devices.device_native_id = agent_events.device_native_id. Not a key: the same server name can have several live rows per device (one per project_path or location), so aggregate or SELECT DISTINCT",
               "account: agent_account_id when set; else mcp_server_agent_instances → agent_instances_accounts → agent_accounts, taking the greatest agent_accounts.last_seen_at when several match (the console's rule). For a live instance, use only live links to live installs and live accounts.",
               "mcp_server_id → mcp_servers.id", "mcp_server_type → mcp_catalog.mcp_server_type or org_mcp_catalog.mcp_server_type (product name)",
               "mcp_server_agent_instances links a filesystem MCP to the install it is configured in; browser connectors have no link"],
        notes={"metadata": "JSON text; detection details for filesystem MCPs: matched_pattern, auth_matched_pattern, config_type, uid, version, agent_identity (same labels as agent_type), agent_deployment. uid is the OS user key of the matched config: reference/identity.md.",
               "agent_account_id": "→ agent_accounts.id (browser connectors); NULL for filesystem MCPs — see Joins.", "mcp_server_id": "→ mcp_servers.id (org rollup).",
               "mcp_server_type": "Integer product code; LEFT JOIN the catalogs for the name (0 = unknown, no catalog row).",
               "mcp_server_location": "Where it was found: the config file path (e.g. mcp.json) for filesystem MCPs, the agent's web domain (e.g. .claude.ai) for browser connectors.",
               "mcp_native_id": "The server's key in the host config (mcp.json). Equals agent_events.mcp_server_name (case-insensitive), except for browser connectors: they are listed by display name while their calls may carry the connector's id.",
               "transport_type": "Transport protocol as text ('stdio' / 'http' / 'sse' / 'websocket' / 'unknown'); never NULL, 'unknown' = unclassified.", "deployment_model": "Where the server runs, as text ('local_process' / 'local_container' / 'local_service' / 'remote' / 'unknown'); never NULL, 'unknown' = unclassified.", "auth_type": "Authentication method as text ('oauth' / 'token' / 'basic_auth' / 'no_auth' / 'unknown'); never NULL, 'unknown' = no method detected.",
               "transport_security_type": "Transport encryption as text ('none' / 'tls' / 'unknown'); never NULL, 'unknown' = unclassified.", "distribution_channel": "Who provisioned it, as text ('platform' / 'tenant' / 'user' / 'unknown'); never NULL, filesystem MCPs are 'user', 'unknown' = unmatched.", "agent_type": "Agent it is configured for. A config several agents read is one row naming one of them; the other agents that read it are not recorded.",
               "project_path": "Project/workspace path the MCP is scoped to; NULL for global-scope configs and browser connectors.", "linked_plans": "JSON array of AgentPlanType text the instance is reachable through — its direct account plus junction-linked installs (e.g. [\"personal\",\"enterprise\"]). NULL or '[]' when it has neither a direct account nor an active junction link. Attribute an instance to agents as agent_type x each element: CROSS JOIN UNNEST(CAST(json_parse(linked_plans) AS array(varchar))) AS t(plan).",
               "security_findings": "JSON text; TraceForce's security observations for this instance.",
               "tools": "JSON object: '{}' until tools are discovered; '{\"tools\": [...]}' once they are ('[]' when none). Elements (json_extract(tools, '$.tools')) carry name, description, tool_status ('enabled' / 'disabled'), hitl_setting ('allow_unsupervised' / 'always_ask' / 'blocked') and permission_type ('read' / 'write' / 'delete'); 'unknown' when unset.",
               "found_via": "Which TraceForce collector found the server, as text ('filesystem_scan' = a device's config files, 'browser_agent_scan' = a browser connector, 'cloud_inventory' = a cloud connection, 'unspecified' = not labeled)."}),
    "mcp_server_agent_instances": dict(
        purpose="Junction: which install a filesystem MCP server instance is configured in (browser connectors have no link, so LEFT JOIN it).",
        joins=["agent_instance_id → agent_instances.id", "mcp_server_instance_id → mcp_server_instances.id",
               "A link is live when its deleted_at IS NULL and both parents are live: agent_instances.deleted_at IS NULL AND mcp_server_instances.deleted_at IS NULL"],
        notes={"agent_instance_id": "→ agent_instances.id", "mcp_server_instance_id": "→ mcp_server_instances.id", "last_seen_at": LINK_LAST_SEEN, "deleted_at": LINK_DELETED}),
    "mcp_servers": dict(
        purpose="Org-level rollup per MCP product: counts and scores. One row per product per org.",
        joins=["mcp_catalog_id → mcp_catalog.id; for org-private products resolve by mcp_server_type against both catalogs",
               "mcp_server_instances.mcp_server_id = mcp_servers.id", "The console's MCP list shows only live rollups with active_users > 0 and mcp_catalog_id NOT NULL"],
        notes={"mcp_catalog_id": "→ mcp_catalog.id (FK); NULL for products without a global catalog row.", "mcp_server_type": "Product code; same as the catalogs' mcp_server_type.",
               "active_users": "Distinct active devices (not users) running this type; 0 or NULL when none.", "total_incidents": "Count of open issue rows for this type (not deduped by type); 0 or NULL when none are open.",
               "active_issues": "Count of distinct open issue types; 0 or NULL when none are open.", "affected_devices": "Count of distinct devices with an open issue of this type; 0 or NULL when none.", "base_score": "Baseline risk score (0-100) for the product; NULL (not 0) when no baseline scores exist yet.",
               "actual_score": "Risk score (0-100) from your org's usage; NULL (not 0) when no scores for this org+type yet.", "agent_names": "JSON array of agent display names with an active instance of this type; '[]' or NULL when there are none.",
               "distribution_channels": "JSON array of the distinct distribution_channel values of active instances of this type, same vocabulary as mcp_server_instances.distribution_channel ('platform' / 'tenant' / 'user' / 'unknown'); '[]' when none.",
               "auth_types": "JSON array of the distinct auth_type values of active instances of this type, same vocabulary as mcp_server_instances.auth_type ('oauth' / 'token' / 'basic_auth' / 'no_auth' / 'unknown'); '[]' when none.",
               "sandbox_runtime_types": "JSON array of the distinct runtime types of the sandboxes active instances run in, same vocabulary as sandboxes.runtime_type ('devcontainer' / 'unspecified'); '[]' when none run in a sandbox.",
               "instance_count": "Count of distinct active instances of this type; 0 or NULL when none.",
               "has_host_instances": "Any instance on a host (not only sandboxes).", "first_seen_at": "First observed (UTC).", "last_reviewed": "Last reviewed (UTC). Always NULL."}),
    "mcp_catalog": dict(
        purpose="Global reference: MCP products TraceForce knows.",
        joins=["mcp_catalog.mcp_server_type = mcp_server_instances.mcp_server_type", "category_id → mcp_categories.id"],
        notes={"mcp_server_name": "Product display name (Slack, Notion, Supabase, ...).", "mcp_server_type": "Product code used by instances and rollups.",
               "category_id": "→ mcp_categories.id; NULL until a category is assigned.", "source_type": "Publisher/provenance as text ('official' / 'community' / 'reference' / 'archived' / 'openai' / 'anthropic' / 'unknown'); never NULL, 'unknown' = unset.",
               "execution_environment": "JSON array of where the product runs, same vocabulary as mcp_server_instances.deployment_model ('local_process' / 'local_container' / 'local_service' / 'remote' / 'unknown'); '[]' when unset.",
               "authentication_methods": "JSON array of the auth methods the product supports, same vocabulary as mcp_server_instances.auth_type ('oauth' / 'token' / 'basic_auth' / 'no_auth' / 'unknown'); '[]' when unset.", "detection_patterns": "JSON text; how TraceForce recognizes it in configs."}),
    "org_mcp_catalog": dict(
        purpose="Same shape as mcp_catalog, for private/custom MCP servers specific to your org.",
        joins=["org_mcp_catalog.mcp_server_type = mcp_server_instances.mcp_server_type", "category_id → mcp_categories.id"],
        notes={"mcp_server_name": "Product display name.", "mcp_server_type": "Product code.", "category_id": "→ mcp_categories.id; NULL until a category is assigned.", "source_type": "Publisher/provenance as text ('official' / 'community' / 'reference' / 'archived' / 'openai' / 'anthropic' / 'unknown'); never NULL, 'unknown' = unset.",
               "execution_environment": "JSON array of where the product runs, same vocabulary as mcp_server_instances.deployment_model ('local_process' / 'local_container' / 'local_service' / 'remote' / 'unknown'); '[]' when unset.",
               "authentication_methods": "JSON array of the auth methods the product supports, same vocabulary as mcp_server_instances.auth_type ('oauth' / 'token' / 'basic_auth' / 'no_auth' / 'unknown'); '[]' when unset.", "detection_patterns": "JSON text."}),
    "mcp_categories": dict(
        purpose="Global reference: MCP product categories (Databases & Data Storage, OS and Local File Systems, Security Tools, ...).",
        joins=["mcp_categories.id = mcp_catalog.category_id"],
        notes={"name": "Category name.", "description": "Category description.", "resource_type": "Sensitivity class of what servers in this category reach, as text ('public' / 'internal_apps' / 'dev_tools' / 'database_infrastructure' / 'local_system')."}),
    "agents": dict(
        purpose="Org-level rollup per agent and plan: counts and scores. One row per (agent_type, plan) per org.",
        joins=["agents.agent_type = agent_catalog.agent_type (product name; agent_catalog_id may be NULL)", "agent_accounts.agent_id = agents.id",
               "Its counts are over agent_issues with the same agent_type and plan",
               "The console's Agents list shows only live rollups with active_users > 0 and agent_catalog_id NOT NULL"],
        notes={"agent_catalog_id": "→ agent_catalog.id (FK); may be NULL, join agent_catalog on agent_type instead.", "agent_type": "Which agent product.",
               "plan": "Account plan as text, same vocabulary as agent_accounts.plan; 'unknown' = no account or plan not known; why: reference/identity.md.",
               "active_users": "Distinct active devices (not users) with this agent and plan; 0 or NULL when none.",
               "total_incidents": "Count of open agent_issues rows for this agent and plan (not deduped by type); 0 or NULL when none are open.",
               "active_issues": "Count of distinct open issue types; 0 or NULL when none are open.", "affected_devices": "Count of distinct devices with an open issue; 0 or NULL when none.",
               "base_score": "Baseline risk score (0-100) for the agent and plan; NULL (not 0) when no baseline scores exist yet.",
               "actual_score": "Risk score (0-100) from your org's usage; NULL (not 0) when no scores for this org, agent and plan yet.",
               "deployment_types": "JSON array of the distinct agent_deployment values of live installs, same vocabulary as agent_instances.agent_deployment; NULL when none.",
               "sandbox_runtime_types": "JSON array of the distinct runtime types of the sandboxes live installs run in, same vocabulary as sandboxes.runtime_type; '[]' when none run in a sandbox.",
               "instance_count": "Count of distinct live installs; 0 or NULL when none.", "has_host_instances": "Any install on a host (not only sandboxes).",
               "first_seen_at": "First observed (UTC).", "last_reviewed": "Last reviewed (UTC). Always NULL.",
               "deleted_at": "Set when no live install remains. NULL = live."}),
    "agent_issues": dict(
        purpose="One row per agent issue: an issue type raised on one install, account or cloud agent, open or closed.",
        joins=["issue_type_control_id → issue_type_controls.id → issue_type_controls.issue_type_id → issue_types.id (name, score, criticality); see reference/joins.md",
               "agent_instance_id → agent_instances.id, agent_account_id → agent_accounts.id, device_id → devices.id (no deleted_at filter: a removed install still owns its past issues)",
               "The console's issue lists show issues that have a device_id and whose issue type has applicable_to = 'instance'"],
        notes={"agent_instance_id": "→ agent_instances.id; NULL when the issue is not about one install.", "agent_account_id": "→ agent_accounts.id; NULL when the issue is not about one account.",
               "cloud_agent_id": "The cloud agent the issue is about (that table is not in the lake); set only on cloud-agent issues, which have no device_id.",
               "issue_type_control_id": "→ issue_type_controls.id", "agent_type": "Which agent product.", "plan": "Account plan as text, same vocabulary as agent_accounts.plan.",
               "issue_status": "'active' / 'resolved' / 'dismissed' ('unknown' = unset). Open, as the console counts it, is 'active'.",
               "metadata": "JSON text, camelCase keys set as the issue changes: resolutionReason ('issue_resolved' / 'entity_deleted' / 'expired', meaning an incident with no new findings or account activity for 30 days) and resolvedAt; dismissalReason ('false_positive' / 'risk_accepted' / 'other'), dismissalComment, dismissedBy (the console user's email) and dismissedAt; reopenedBy and reopenedAt. '{}' or NULL before any of these.",
               "last_seen_at": "Most recent scan that still raised the issue (UTC)."}),
    "mcp_server_issues": dict(
        purpose="One row per MCP server issue: an issue type raised on one MCP server instance, open or closed.",
        joins=["issue_type_control_id → issue_type_controls.id → issue_types.id, as for agent_issues",
               "mcp_server_instance_id → mcp_server_instances.id (no deleted_at filter)", "mcp_server_type → mcp_catalog.mcp_server_type or org_mcp_catalog.mcp_server_type (product name)",
               "The console's issue lists show issues that have a device_id and whose issue type has applicable_to = 'instance'"],
        notes={"mcp_server_instance_id": "→ mcp_server_instances.id", "issue_type_control_id": "→ issue_type_controls.id",
               "mcp_server_type": "Integer product code; LEFT JOIN the catalogs for the name.",
               "issue_status": "'active' / 'resolved' / 'dismissed' ('unknown' = unset). Open, as the console counts it, is 'active'.",
               "metadata": "JSON text, same keys as agent_issues.metadata.", "last_seen_at": "Most recent scan that still raised the issue (UTC)."}),
    "issue_type_controls": dict(
        purpose="Your org's link from an issue to its issue type: one row per issue type in your org.",
        joins=["agent_issues.issue_type_control_id or mcp_server_issues.issue_type_control_id = issue_type_controls.id", "issue_type_id → issue_types.id"],
        notes={"issue_type_id": "→ issue_types.id"}),
    "issue_types": dict(
        purpose="Global reference: every issue type TraceForce raises, with its risk score and criticality.",
        joins=["issue_types.id = issue_type_controls.issue_type_id",
               "A finding's issue_detail = issue_types.issue_detail AND issue_types.applicable_to = 'instance' (one row per issue_detail and applicable_to, so pin it)",
               "Identity Federation: enforcement_events.issue_detail = issue_types.issue_detail AND issue_types.applicable_to = 'instance' (LEFT JOIN to keep unclassified events)"],
        notes={"risk_rule_id": "The risk rule the type belongs to (that table is not in the lake).", "entity_type": "Which issues use it: 'agent' (agent_issues) or 'mcp' (mcp_server_issues).",
               "issue_detail": "The specific condition, as text. Findings and classified Identity Federation events carry the same value in their issue_detail column.",
               "applicable_to": "'instance': a controllable issue raised from what scout detects on an install; findings map only to these. 'global': a baseline issue raised because the agent is present at all, not tied to findings (acknowledgment-only in the console, which lists 'instance' types).",
               "trigger_score": "Risk score (0-100) an issue of this type carries; drives the console's risk badge.",
               "criticality": "trigger_score in the console's risk-badge bands: 'low' (below 40), 'medium' (below 60), 'high' (below 80), else 'critical'.",
               "name": "Display name.", "description": "What the issue means; NULL when none.", "remediation_text": "How to fix it, as shown in the console; '' when none.",
               "expected_value": "The setting that avoids the issue, as display text (e.g. 'On (Prompt Injection Detection)'); NULL when none.", "display_order": "Console sort order; NULL when unset."}),
    "llm_model_prices": dict(
        purpose="Global reference: public list prices per model (USD per million tokens), from the LiteLLM price map; the ingest uses it to estimate agent_events.cost_usd.",
        joins=["llm_model_prices.model_key = agent_events.model (exact match; the ingest joins the same way)"],
        notes={"model_key": "Model id as the price map names it.",
               "provider": "The price map's provider (e.g. 'openai', 'anthropic', 'bedrock').", "mode": "'chat', 'responses' or 'completion'.",
               "input_usd_per_mtok": "Uncached input price.", "cache_read_usd_per_mtok": "Cache-read price; NULL when the map has none (the ingest then uses the input price).",
               "cache_write_usd_per_mtok": "Cache-write price; NULL when the map has none (the ingest then uses the input price).",
               "output_usd_per_mtok": "Output price."}),
    "user_groups": dict(
        purpose="User groups: manual groups of devices, and groups synced from your identity provider (IdP).",
        joins=["Manual groups (user_group_source = 'manual') list devices in user_group_devices; IdP groups list people in user_group_members. Group to devices: reference/joins.md",
               "idp_integration_id = idp_directory_users.idp_integration_id (people of the same directory)"],
        notes={"name": "Group name.",
               "user_group_source": "Where the group comes from, as text: 'manual', or the IdP ('okta' / 'entra' / 'onelogin' / 'gsuite' / 'cyberark' / 'jumpcloud' / 'pingfederate' / 'rippling' / 'sailpoint').",
               "idp_integration_id": "The IdP directory a synced group comes from (that table is not in the lake); NULL for manual groups.",
               "external_id": "The directory sync's group id; changes when the directory is reconnected. NULL for manual groups.",
               "external_idp_id": "The IdP's own group id; survives a reconnect (for some IdPs it is the group name). NULL for manual groups.",
               "last_modified_at": "When the group was created or last renamed in the console (UTC).", "external_updated_at": "The IdP's last update of the group (UTC).",
               "last_seen_at": "Last directory sync that saw the group (UTC)."}),
    "user_group_members": dict(
        purpose="Members (people, by email) of groups synced from your identity provider.",
        joins=["user_group_id → user_groups.id", "idp_directory_user_id → idp_directory_users.id",
               "A member reaches devices through the MDM owner: member_email = lower(device_owner_mappings.owner_email); see reference/joins.md"],
        notes={"user_group_id": "→ user_groups.id", "member_email": "Member's email, lowercase.", "external_user_id": "The directory sync's user id.",
               "idp_directory_user_id": "→ idp_directory_users.id; NULL when the member has no directory user row.",
               "state": "The person's directory state as text ('active' / 'suspended' / 'inactive' / 'unknown'), copied from idp_directory_users.state. Only 'active' members resolve to devices.",
               "external_updated_at": "The IdP's last update (UTC).", "last_seen_at": "Last directory sync that saw the membership (UTC)."}),
    "user_group_devices": dict(
        purpose="Devices in manual user groups.",
        joins=["user_group_id → user_groups.id", "device_id → devices.id", "No deleted_at: a device removed from a group leaves this table"],
        notes={"user_group_id": "→ user_groups.id"}),
    "idp_directory_users": dict(
        purpose="People in your identity provider's directory, as synced to TraceForce.",
        joins=["idp_directory_users.id = user_group_members.idp_directory_user_id",
               "Their devices: lower(device_owner_mappings.owner_email) = idp_directory_users.email",
               "IdP: idp_integration_id = user_groups.idp_integration_id, then user_groups.user_group_source"],
        notes={"idp_integration_id": "The directory the person was synced from (that table is not in the lake).",
               "external_user_id": "The directory sync's user id; changes when the directory is reconnected.",
               "external_idp_id": "The IdP's own user id; survives a reconnect. NULL when the IdP gives none.",
               "email": "Email, lowercase. The same person can have one row per directory.", "first_name": "First name.", "last_name": "Last name.", "display_name": "Display name.",
               "state": "Directory state as text ('active' / 'suspended' / 'inactive' / 'unknown').",
               "external_updated_at": "The IdP's last update of the person (UTC).", "last_seen_at": "Last directory sync that saw the person (UTC)."}),
    "device_component_versions": dict(
        purpose="Versions of TraceForce's own components on each device (scout, updater, proxy, browser extensions): one row per component, and per browser profile for extensions.",
        joins=["device_id → devices.id",
               "No deleted_at: rows for a removed component or browser profile stay, so judge freshness by updated_at"],
        notes={"component": "'scout' / 'updater' / 'proxy' / 'chrome-extension' / 'edge-extension' / 'safari-extension'.",
               "instance_id": "The extension's per-browser-profile id; NULL for scout, updater and proxy.",
               "version": "Reported version: dotted numbers, though scout and updater can report a commit hash or 'unknown'. Compare part by part as numbers, never as text ('1.0.9' sorts above '1.0.52').",
               "request_id": "Id of the check-in that last reported it.",
               "metadata": "JSON text; on scout's row, proxy status {proxy: {certInstalled, pacURL}}; NULL otherwise.",
               "updated_at": "Last check-in that reported this component (UTC)."}),
    "enforcement_events": dict(
        purpose="One row per thing TraceForce enforced on a prompt, a tool call or a sign-in (block/warn), recorded authoritatively at the decision by Scout's hook (or, for an Identity Federation sign-in block, by Scout's proxy or browser extension, and for a Claude or ChatGPT prompt refused for its plan, by Scout's proxy), plus 'ask_approved' rows the collector writes later from the agent's own telemetry when the user approves an ask (see `action`; exclude them from any raw count or GROUP BY control/mode). Append-only audit ledger, NOT a finding and NOT an incident; it never feeds the incidents pipeline. Use it for enforcement effectiveness ('what did we prevent'), not detection counts. A blocked prompt never produces a sensitive_data_findings row; this is where it is recorded. Feature-flagged (enable_enforcement_events, default OFF): coverage, what counts as prevented or pending, and the per-attempt count are in reference/enforcement.md — read it before counting.",
        joins=["person: account_email when it is set (check account_email_inferred to distinguish device discovery from a direct observation). Otherwise (identity enrichment, may be unresolved) LEFT JOIN agent_conversations on (org_id, device_id, conversation_external_id) — but resolve identity ONLY when exactly one row matches. The same conversation_external_id can exist under two agent_account_id on a device (agent_conversations is unique on (org_id, agent_account_id, conversation_external_id)), so match via a scalar/aggregated subquery (or a GROUP BY that keeps one enforcement row) to avoid fanning out and double-counting enforcement, and leave the person NULL when >1 candidate matches or the conversation row is absent. Then agent_conversations.agent_account_id → agent_accounts.agent_email",
               "device owner (for display): device_id → devices.device_native_id → device_owner_mappings.owner_email",
               "agent name: agent_type → agent_catalog.agent_type (the ledger's agent_type is the AgentIdentity decoded to text, same vocabulary as agent_catalog.agent_type)",
               "Identity Federation: enforcement_events.issue_detail = issue_types.issue_detail AND issue_types.applicable_to = 'instance' (LEFT JOIN to keep unclassified events)",
               "the enforced tool call: tool_use_id = agent_events.tool_call_id (same session) on tool-call surfaces; for prompt surfaces the turn is message_external_id (see its note)"],
        notes={"conversation_external_id": "The agent's own session id the hook stamped; equals agent_events.session_id and agent_conversations.conversation_external_id. Stored as text, NOT a foreign key: the ledger records the attempt whether or not the conversation row exists yet. NULL only on a sign-in row (surface 'sign_in'), which belongs to no session.",
               "record_id": "The per-enforcement id Scout's hook, proxy or browser extension mints; the ledger's dedup key (unique per (org_id, record_id)). A redelivered upload no-ops.",
               "agent_type": "Which agent product the enforcement was for (decoded AgentIdentity text, e.g. 'claude_code').",
               "control": "Which control decided, as text: 'containment' / 'sensitive_data' / 'mcp_access' / 'mcp_tool_permission' / 'identity_federation'. 'identity_federation' is always mode 'block', action 'deny'; on surface 'sign_in' a sign-in with an email whose domain the policy does not allow was stopped; on surface 'prompt' a prompt was refused because the agent is signed in to an account on a plan the policy blocks (see reference/enforcement.md for which agents).",
               "surface": "What it applied to, as text: 'tool_call' / 'file_read' / 'prompt' / 'prompt_file' / 'sign_in'. 'sign_in' rows (Identity Federation) have no session, tool or message id.",
               "mode": "The policy mode, as text: 'block' or 'warn'. An allowed_after_warn override is also mode = 'warn', so counting warnings by mode double-counts an overridden warning (its deny_once plus the override); count warnings as action IN ('ask', 'deny_once') instead.",
               "action": "What actually happened, as text: 'deny' (block: denied), 'ask' (warn: the agent's own approval dialog asked the user), 'deny_once' (warn: withheld until the user re-submitted), 'allowed_after_warn' (warn: re-submitted, so let through), 'ask_approved' (NOT an enforcement: the user approved an 'ask', recorded later by the collector from the agent's own telemetry. Only conversation_external_id, tool_use_id, tool_name, agent_type, device_id and detected_at are set; control, surface and mode export as 'unspecified', and there is no description or evidence. Exclude action = 'ask_approved' from raw counts and from any GROUP BY control or mode). Which of these count as prevented (an overridden deny_once and an approved ask do not; allowed_after_warn and ask_approved rows are never attempts) is in reference/enforcement.md.",
               "tool_name": "The tool the call used (e.g. 'Bash'); '' for a prompt enforcement. An MCP call names its server too, as 'MCP:<server>/<tool>' when the server is known and the agent's raw tool name otherwise, so the spelling varies (SELECT DISTINCT tool_name). Any control can deny an MCP call (containment and sensitive_data too, not only mcp_access / mcp_tool_permission).",
               "tool_use_id": "The agent's tool-call id for a tool enforcement; equals agent_events.tool_call_id. NULL for prompt enforcements and for hook callbacks that carry no per-call id — Cursor's generic preToolUse (and its shell callback on cursor-agent >= 2026.10.01) DO carry one, but its file-read and MCP-execution callbacks do not; those rows cannot be matched to agent_events on tool_use_id.",
               "message_external_id": "The agent's prompt/turn id (Claude prompt id, Codex turn id, Cursor generation id) — present on TOOL-CALL rows too (they carry the turn's id), not only prompts. NULL only for agents that emit no prompt/turn id (Copilot).",
               "correlation_id": "Session-salted per-warning-episode key on the WARN-PATH records only — a deny_once and the allowed_after_warn that overrode it; deny and ask carry NONE (NOT content-based — not guessable or linkable across sessions/orgs). Identical on a deny_once and its allowed_after_warn, so a deny_once is overridden when an allowed_after_warn shares its (org_id, correlation_id). A warned call's same-turn retries reuse the key under new tool_use_ids, and a prompt naming several flagged files writes one row per file (each its own key) under one message id: count attempts as reference/enforcement.md says, never by raw row or by correlation_id alone. Both single-op and file warns RENEW it when the deny-once marker expires — a single-op warn keys on the episode's marker generation, a file warn on THAT file's own marker generation (per file, rotating per TTL). NULL on deny/ask and when there is no session or hashable operation.",
               "risky_action_subcategory": "The containment risky-action subcategory, as text (same vocabulary as connector_containment_findings.risky_action_subcategory); 'unknown' on sensitive-data rows.",
               "sensitive_data_category": "The sensitive-data category, as text (same vocabulary as sensitive_data_findings.category, e.g. 'credentials'); 'unknown' on containment rows. Only the DOMINANT category is stored (credentials, then identity/financial PII, then contact PII), so a prompt or file carrying several keeps the lowest-numbered one — a prompt with an AWS key and an SSN is stored as 'credentials' only, and a filter on this column misses the others; description names every type.",
               "rule_id": "The detector that fired, such as a gitleaks or custom regex rule. NULL for Identity Federation, which uses issue_detail.",
               "description": "A short reason composed by scout from structured fields, never cut from the message the user saw: the [Traceforce - Blocked] / [Traceforce - Action Required] tag, the control and what it did, the surface for sensitive data, and what it acted on — the data-type labels (plus a workspace-relative path and lines for a file), the MCP server, or the risky-action kind. An Identity Federation row's is the reason alone, with no tag: the domain and the allowlist for a sign-in ('gmail.com is not an allowed domain (allowed: acme.com)'), the plan for a plan block ('Personal plan not allowed'). Never a secret value, a command or an absolute home path; older scout builds wrote the user-facing reason with those stripped. NULL on an 'allowed_after_warn' override (nothing was prevented).",
               "account_email": "The blocked sign-in email or the account used for a plan-blocked prompt. Scout can read the email from the sign-in or, for Claude, from the same session's bootstrap reply for that workspace. If a record has a workspace but no email, the binary processor fills it only when one distinct email matches the agent and workspace through a live account link on that device. This includes Cowork plan blocks. Claude desktop's Code tab sends no workspace or email. Unknown emails stay NULL. The row holds the evidence and has no customer_storage.",
               "account_email_inferred": "True only when the binary processor filled a missing email from device discovery. False when Scout supplied the email or the email is unknown.",
               "issue_detail": "The account's Agent Issues classification on an Identity Federation row. The binary processor stores the numeric IssueDetail at ingestion using the organization's email domains then. The exporter decodes it as text. To find the issue name, LEFT JOIN issue_types it ON it.issue_detail = e.issue_detail AND it.applicable_to = 'instance', where e is enforcement_events. NULL when unclassified. The original reason remains in description.",
               "account_plan": "That account's plan as text (same vocabulary as agent_accounts.plan, e.g. 'personal', 'small_business'). NULL when unknown, when equally relevant known observations disagree, or for a sign-in. Only Identity Federation plan blocks (surface 'prompt') have a plan.",
               "detected_at": "When Scout's hook, proxy or browser extension enforced the attempt (UTC); bound periods on this, not created_at."}),
}

# ----------------------------------------------------------------------------- agent_events

# agent_events column meanings (hand-maintained; the generator asserts every column has one).
EVENT_NOTES = {
    "agent": "The agent's proto AgentIdentity name, e.g. AGENT_IDENTITY_CLAUDE_CODE, AGENT_IDENTITY_CLAUDE, AGENT_IDENTITY_CURSOR, AGENT_IDENTITY_GITHUB_COPILOT, AGENT_IDENTITY_CHATGPT.",
    "agent_type": "`agent` lowercased without the AGENT_IDENTITY_ prefix (e.g. `claude_code`, `cursor`). Join on this, not on `agent`.",
    "device_native_id": "Device serial. Joins devices.device_native_id.",
    "device_uuid": "A stable per-install device GUID; NULL when the agent doesn't provide one. Prefer it over the serial when present.",
    "sandbox_native_id": "Always NULL today; joins sandboxes.sandbox_native_id.",
    "path_email": "Account email associated with the source object; NULL when unknown. Independent of `user_email`.",
    "path_org": "Vendor org id associated with the source object; NULL when absent.",
    "path_session": "Session id associated with the source object; NULL when unknown.",
    "upload_ts": "When the source object was uploaded, UTC.",
    "source_object": "Storage path of the raw object this row came from.",
    "signal": "Whether the row is an OTLP `log` record or a `span`.",
    "user_email": "End-user email as reported by the agent; NULL when the agent reports none (see identity.md).",
    "agent_org_id": "The AI vendor's org id for the user (e.g. the Anthropic org for Claude); NULL when the agent reports none.",
    "user_id": "The AI vendor's user id; NULL when the agent reports none.",
    "session_id": "The conversation/session identifier. Joins agent_conversations.conversation_external_id.",
    "resource_session_id": "OTLP resource attribute `session.id`, a fallback source for `session_id`. Always NULL today.",
    "ts": "Event time, UTC.",
    "end_ts": "Span end time, UTC; NULL on logs.",
    "event_name": "Agent-specific event name (user_prompt, tool_decision, tool_result, api_request, api_error, preToolUse, ...). Vocabularies differ per agent.",
    "span_name": "Span name (spans only).",
    "operation": "Operation type per GenAI semconv (`chat`, `execute_tool`, `invoke_agent`); the cross-agent grouping key. NULL on non-GenAI rows (e.g. connection/session-lifecycle events).",
    "prompt_id": "Per-turn (request/response) identifier; NULL when the agent emits none.",
    "generation_id": "Per-turn identifier for agents that emit one instead of `prompt_id` (e.g. Cursor); NULL otherwise.",
    "tool_name": "The tool invoked. Claude Code MCP calls: the decision/result rows say `mcp_tool`, the span row of the same `tool_call_id` carries the MCP tool's name; the server is in `mcp_server_name`.",
    "tool_type": "Tool type (function, ...).",
    "tool_call_id": "Per-call id; equals connector_containment_findings.tool_use_id (join key). NULL when the agent emits none.",
    "mcp_server_name": "MCP server as configured on the device; joins lower(mcp_server_instances.mcp_native_id). Also set on Claude Code's `mcp_server_connection` rows (`operation` NULL), which are connections, not calls: filter `operation = 'execute_tool'` for calls.",
    "tool_args": "Tool input, JSON text; occasionally plain text (e.g. a raw shell command). Large.",
    "tool_result": "Tool output; NULL when the agent doesn't emit it. Some agents (e.g. Claude Code) put it on the span row only, not the `tool_result` log row. Large.",
    "decision": "Permission decision as the agent recorded it (e.g. `accept`/`reject`, `approved`/`denied-interactively-by-user`); NULL when the agent records none.",
    "sd_enforcement": "TraceForce sensitive-data policy mode in force on the prompt (`warn`, `block` or `redact`), not the outcome; NULL when no policy applied.",
    "containment_enforcement": "TraceForce containment policy mode in force on the tool call (`warn` or `block`), not the outcome; NULL when no policy applied.",
    "error_type": "Error class/type on error rows (e.g. `permission_denied`, `403`); NULL otherwise.",
    "model": "The model requested for the turn; selector values such as `default` or `auto` mean auto-select, not a model name.",
    "input_tokens": "Uncached input tokens for the request (cache reads and writes are not included); NULL when the agent reports no token counts.",
    "output_tokens": "Output tokens for the request; NULL when the agent reports no token counts.",
    "cache_read_tokens": "Cache-read tokens for the request; NULL when the agent reports no token counts.",
    "cost_usd": "Request cost in USD: the agent's own figure, else an estimate at public list price from `llm_model_prices` (exact `model` match). Not an invoice: discounts, plan allowances and priority pricing are not reflected. NULL when the agent reports none and no estimate applies (`invoke_agent` rows, agents billed in credits, models without a list price).",
    "content_input": "Prompt as a JSON message array; masked per matched value when the org redacts. Large.",
    "content_output": "Response as a JSON message array; masked per matched value when the org redacts. Large.",
    "service_name": "The emitting service's name (OTLP resource attribute); may name the collector rather than the agent. One agent can have rows from more than one source (for example its web chat history and its app's own telemetry); service_name tells them apart.",
    "service_version": "Version string of the emitter — the agent, or the collector when it emits on the agent's behalf.",
    "os_type": "Operating system of the device; NULL when not reported.",
    "attrs_json": "Every other record attribute as JSON text: json_extract_scalar(attrs_json, '$[\"cursor.version\"]'). The decision source lives here: $.source. Where present, $[\"traceforce.record.id\"] with any trailing '#meta' removed is the same in every copy of a record; dedupe on that, preferring a copy without '#meta' (a '#meta' copy has no file text), then the newest upload_ts. Read it with JSON functions, not as text: its escaping, key order and number format differ by cloud.",
    "resource_json": "Every resource attribute as JSON text. Read it with JSON functions, not as text: its escaping, key order and number format differ by cloud.",
    "ingested_at": "When the row was loaded, UTC.",
}

# ----------------------------------------------------------------------------- load schema
def main():
    data = json.loads(SCHEMA.read_text())
    exports = {t: [tuple(c.split(":", 1)) for c in cols] for t, cols in data["export_tables"].items()}
    events = [(c["name"], c["type"], "true" if c["required"] else "false") for c in data["agent_events"]]
    assert events, "no agent_events columns in columns.json"
    missing = [t for t in exports if t not in TABLES]
    if missing:
        print("ERROR: no notes for", missing, file=sys.stderr); sys.exit(1)
    blank = [(t, c) for t, cols in exports.items() for c, _ in cols
             if not (TABLES[t]["notes"].get(c) or COMMON.get(c))]
    if blank:
        print("ERROR: columns without a meaning:", blank, file=sys.stderr); sys.exit(1)
    OUT.mkdir(parents=True, exist_ok=True)

    lines = ["# TraceForce metadata tables", "",
             "Daily snapshots of TraceForce's control plane for this org, in the `traceforce` namespace next to `agent_events`.",
             "Types are Iceberg types; every id is a uuid stored as text; timestamps are UTC; `jsonb`/array columns are JSON text",
             "(`json_extract_scalar(col, '$.key')`). Soft deletes use `deleted_at`. Enum columns are already",
             "human-readable text (e.g. `op` = 'delete', `category` = 'credentials', `finding_status` = 'awaiting_review'),",
             "and so are enum keys inside JSON columns (e.g. `customer_storage` provider = 's3');",
             "the only integer code left is the join key `mcp_server_type` (resolve via the catalogs), also inside",
             "`mcp_server_instances.metadata` as `bridge_proxy_server_type`.",
             "Generated by tools/gen_skill_reference.py from terraform/schema/columns.json; do not edit by hand.", ""]
    tdir = OUT / "tables"; tdir.mkdir(exist_ok=True)
    for old in tdir.glob("*.md"):
        old.unlink()
    lines += ["One file per table under `tables/`; read only the ones a question needs.", "",
              "| table | purpose | file |", "|---|---|---|"]
    for t, cols in exports.items():
        meta = TABLES[t]
        lines.append(f"| `{t}` | {meta['purpose'].split('. ')[0].rstrip('.')} | `tables/{t}.md` |")
        body = [f"# {t}", "", meta["purpose"], ""]
        if meta["joins"]:
            body += ["Joins:"] + [f"- {j}" for j in meta["joins"]] + [""]
        if UNIQUE.get(t):
            body += ["Unique in the source (Iceberg does not enforce it; the mirror is keyed by `id`):"] + [f"- {u}" for u in UNIQUE[t]] + [""]
        body += ["| column | type | meaning |", "|---|---|---|"]
        for name, typ in cols:
            note = meta["notes"].get(name) or COMMON.get(name, "")
            body.append(f"| `{name}` | {typ} | {note} |")
        body.append("")
        (tdir / f"{t}.md").write_text("\n".join(body))
    lines.append("")
    (OUT / "tables.md").write_text("\n".join(lines))

    a = ["# agent_events", "", "One row per OTLP log record or span, flattened from the raw activity objects in your bucket.",
         "Types are Iceberg types; timestamps UTC. Generated by tools/gen_skill_reference.py.", "",
         "No key: a session has many rows, a tool call has 1-3 rows (decision, result, span). Count distinct `session_id`,",
         "`tool_call_id` or `coalesce(prompt_id, generation_id)` rather than rows when the question is about sessions, calls or prompts.",
         "Logs and spans upload independently, so a call may have only its span or only its decision row;",
         "a span with no decision row is a gap, not an unapproved call. Cursor: only `postToolUse` rows carry",
         "`tool_call_id`; its other hook rows (`beforeReadFile`, `afterShellExecution`, ...) are the same calls without one.", "",
         "| column | type | meaning |", "|---|---|---|"]
    unknown = [n for n, _, _ in events if n not in EVENT_NOTES]
    assert not unknown, f"agent_events columns without a meaning: {unknown}"
    a += [f"| `{n}` | {t} | {EVENT_NOTES[n]} |" for n, t, r in events]
    a.append("")
    (OUT / "agent_events.md").write_text("\n".join(a))
    for stale in ("agent_events_columns.md", "enums.md"):
        if (OUT / stale).exists():
            (OUT / stale).unlink()

    print(f"tables.md index + tables/*.md: {len(exports)} tables; agent_events.md: {len(events)} columns")

if __name__ == "__main__":
    main()
