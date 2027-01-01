use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};

use adeck_agent_core::checklist::{ChecklistStepStatus, parse_checklist_for_session};
use adeck_agent_core::cursor_store::{
    load_context_usage_from_db, load_messages_from_db, parse_root_blob_context_usage,
};
use adeck_agent_core::diffs::{parse_codex_apply_patch, parse_diffs, unified_diff};
use adeck_agent_core::drivers::AgentRegistry;
use adeck_agent_core::incremental::IncrementalSessionState;
use adeck_agent_core::ir::CanonicalEvent;
use adeck_agent_core::launch_flags::{
    deduplicate_arguments, extract_from_argv, extract_from_shell_command, merging_permission_mode,
};
use adeck_agent_core::subagents::{
    agy_subagent_count, extract_cursor_timestamp_tag, parse_agy_invoke_subagent_metadata,
    parse_claude_subagent_jsonl_stats, parse_claude_subagent_meta,
    parse_codex_rollout_stats, parse_codex_rollout_subagent_meta_prefix,
    parse_cursor_parent_task_calls, parse_cursor_subagent_jsonl,
};
use adeck_agent_core::tools::parse_tool_uses;
use adeck_agent_core::transcript_paths::locate_underlying_cli_transcript;
use adeck_agent_core::transcript_signals::{
    extract_codex_first_line_cwd, extract_transcript_title, load_live_model_catalog,
    parse_latest_claude_signals, parse_latest_codex_signals, scan_codex_first_line_cwd_bytes,
};
use rusqlite::Connection;

static TEST_COUNTER: AtomicU64 = AtomicU64::new(1);

fn temp_dir(label: &str) -> PathBuf {
    let n = TEST_COUNTER.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!(
        "adeck-agent-core-test-{}-{}-{}",
        std::process::id(),
        n,
        label
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).expect("create temp dir");
    dir
}

fn encode_varint(mut v: u64, out: &mut Vec<u8>) {
    while v >= 0x80 {
        out.push(((v as u8) & 0x7f) | 0x80);
        v >>= 7;
    }
    out.push(v as u8);
}

fn encode_pb_varint_field(field_num: u64, val: u64, out: &mut Vec<u8>) {
    encode_varint((field_num << 3) | 0, out);
    encode_varint(val, out);
}

fn encode_pb_bytes_field(field_num: u64, payload: &[u8], out: &mut Vec<u8>) {
    encode_varint((field_num << 3) | 2, out);
    encode_varint(payload.len() as u64, out);
    out.extend_from_slice(payload);
}

// MARK: - Tool Use Golden Fixtures

#[test]
fn golden_tool_uses_claude_cursor_codex_gemini_agy_opencode() {
    let dir = temp_dir("tools");

    // 1. Claude JSONL
    let claude_path = dir.join("claude.jsonl");
    fs::write(
        &claude_path,
        concat!(
            r#"{"type":"user","uuid":"u1","message":{"role":"user","content":"Inspect README"}}"#,
            "\n",
            r#"{"type":"assistant","timestamp":"2026-04-01T10:00:00Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"tu_1","name":"Read","input":{"file_path":"/repo/README.md"}}]}}"#,
            "\n",
            r##"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_1","content":"# Hello","is_error":false}]}}"##,
            "\n"
        ),
    )
    .unwrap();
    let claude_tools = parse_tool_uses("claude", &claude_path);
    assert_eq!(claude_tools.len(), 1);
    assert_eq!(claude_tools[0].name, "Read");
    assert_eq!(claude_tools[0].turn_id.as_deref(), Some("u1"));
    assert_eq!(claude_tools[0].output.as_deref(), Some("# Hello"));
    assert_eq!(claude_tools[0].status, "completed");

    // 2. Codex / TraeCli JSONL
    let codex_path = dir.join("codex.jsonl");
    fs::write(
        &codex_path,
        concat!(
            r#"{"type":"turn_context","payload":{"turn_id":"turn-9"}}"#,
            "\n",
            r#"{"type":"response_item","payload":{"type":"function_call","call_id":"call_1","name":"exec_command","arguments":"{\"cmd\":\"git status\"}"}}"#,
            "\n",
            r#"{"type":"response_item","payload":{"type":"function_call_output","call_id":"call_1","output":"On branch main"}}"#,
            "\n"
        ),
    )
    .unwrap();
    let codex_tools = parse_tool_uses("codex", &codex_path);
    assert_eq!(codex_tools.len(), 1);
    assert_eq!(codex_tools[0].name, "exec_command");
    assert_eq!(codex_tools[0].turn_id.as_deref(), Some("turn-9"));
    assert_eq!(codex_tools[0].output.as_deref(), Some("On branch main"));

    // 3. Gemini JSON (functionCall / functionResponse in content blocks)
    let gemini_path = dir.join("gemini.json");
    fs::write(
        &gemini_path,
        r#"{
          "messages": [
            {"id":"m1","type":"user","content":"Check files"},
            {"id":"m2","type":"gemini","content":[
              {"functionCall":{"id":"g1","name":"read_file","args":{"path":"Cargo.toml"}}},
              {"functionResponse":{"id":"g1","response":{"output":"[package]"}}}
            ]}
          ]
        }"#,
    )
    .unwrap();
    let gemini_tools = parse_tool_uses("gemini", &gemini_path);
    assert_eq!(gemini_tools.len(), 1);
    assert_eq!(gemini_tools[0].name, "read_file");
    assert!(gemini_tools[0]
        .output
        .as_deref()
        .unwrap_or("")
        .contains("[package]"));

    // 4. Antigravity JSONL (JSON-encoded string args + FIFO GENERIC output)
    let agy_path = dir.join("agy.jsonl");
    fs::write(
        &agy_path,
        concat!(
            r#"{"type":"USER_INPUT","step_index":1,"content":"Read main.rs"}"#,
            "\n",
            r#"{"type":"PLANNER_RESPONSE","created_at":"2026-04-01T10:00:00Z","tool_calls":[{"name":"view_file","args":{"AbsolutePath":"\"/repo/src/main.rs\""}}]}"#,
            "\n",
            r#"{"type":"GENERIC","content":"fn main() {}"}"#,
            "\n"
        ),
    )
    .unwrap();
    let agy_tools = parse_tool_uses("agy", &agy_path);
    assert_eq!(agy_tools.len(), 1);
    assert_eq!(agy_tools[0].name, "view_file");
    assert_eq!(agy_tools[0].turn_id.as_deref(), Some("agy-step-1"));
    assert_eq!(agy_tools[0].output.as_deref(), Some("fn main() {}"));

    // 5. OpenCode SQLite (`db#session_id`)
    let oc_db = dir.join("opencode.db");
    let conn = Connection::open(&oc_db).unwrap();
    conn.execute_batch(
        "CREATE TABLE message (id TEXT, session_id TEXT, time_created INTEGER, data TEXT);
         CREATE TABLE part (id TEXT, message_id TEXT, session_id TEXT, time_created INTEGER, data TEXT);",
    )
    .unwrap();
    conn.execute(
        "INSERT INTO message VALUES ('m1', 'ses_1', 1000, '{\"role\":\"user\"}')",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO part VALUES ('p1', 'm1', 'ses_1', 1001, '{\"type\":\"tool\",\"tool\":\"bash\",\"state\":{\"status\":\"completed\",\"input\":{\"command\":\"ls\"},\"output\":\"README.md\"}}')",
        [],
    )
    .unwrap();
    drop(conn);
    let oc_spec = PathBuf::from(format!("{}#ses_1", oc_db.display()));
    let oc_tools = parse_tool_uses("opencode", &oc_spec);
    assert_eq!(oc_tools.len(), 1);
    assert_eq!(oc_tools[0].name, "bash");
    assert_eq!(oc_tools[0].output.as_deref(), Some("README.md"));

    let _ = fs::remove_dir_all(&dir);
}

// MARK: - Code Diff Golden Fixtures

#[test]
fn golden_code_diffs_claude_codex_cursor_gemini_agy() {
    let dir = temp_dir("diffs");

    // 1. Codex apply_patch
    let patch_records = parse_codex_apply_patch(
        concat!(
            "*** Begin Patch\n",
            "*** Update File: src/lib.rs\n",
            "@@ -1,2 +1,2 @@\n",
            "-let x = 1;\n",
            "+let x = 2;\n",
            "*** Add File: src/new.rs\n",
            "+pub fn hello() {}\n",
            "*** End Patch\n"
        ),
        "p",
        "apply_patch",
        None,
        None,
    );
    assert_eq!(patch_records.len(), 2);
    assert_eq!(patch_records[0].file_path, "src/lib.rs");
    assert_eq!(patch_records[0].additions, 1);
    assert_eq!(patch_records[0].deletions, 1);
    assert_eq!(patch_records[1].file_path, "src/new.rs");
    assert_eq!(patch_records[1].additions, 1);
    assert_eq!(patch_records[1].deletions, 0);

    // 2. Claude Edit + tool_result confirmation
    let claude_path = dir.join("claude-diff.jsonl");
    fs::write(
        &claude_path,
        concat!(
            r#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"e1","name":"Edit","input":{"file_path":"/repo/a.swift","old_string":"let a = 1","new_string":"let a = 2"}}]}}"#,
            "\n",
            r#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"e1","content":"OK","is_error":false}]}}"#,
            "\n"
        ),
    )
    .unwrap();
    let claude_diffs = parse_diffs("claude", &claude_path);
    assert_eq!(claude_diffs.len(), 1);
    assert_eq!(claude_diffs[0].file_path, "/repo/a.swift");
    assert_eq!(claude_diffs[0].additions, 1);
    assert_eq!(claude_diffs[0].deletions, 1);

    // 3. Antigravity replace_file_content + GENERIC confirmation
    let agy_path = dir.join("agy-diff.jsonl");
    fs::write(
        &agy_path,
        concat!(
            r#"{"type":"USER_INPUT","step_index":3,"content":"Fix constant"}"#,
            "\n",
            r#"{"type":"PLANNER_RESPONSE","tool_calls":[{"name":"replace_file_content","args":{"TargetFile":"\"/repo/main.rs\"","TargetContent":"\"old\"","ReplacementContent":"\"new\""}}]}"#,
            "\n",
            r#"{"type":"GENERIC","status":"DONE","content":"Made 1 replacement"}"#,
            "\n"
        ),
    )
    .unwrap();
    let agy_diffs = parse_diffs("agy", &agy_path);
    assert_eq!(agy_diffs.len(), 1);
    assert_eq!(agy_diffs[0].file_path, "/repo/main.rs");
    assert_eq!(agy_diffs[0].turn_id.as_deref(), Some("agy-step-3"));

    // 4. Unified diff helper
    let udiff = unified_diff("a.txt", "a\nb\nc\n", "a\nB\nc\n", 3).unwrap();
    assert!(udiff.contains("-b"));
    assert!(udiff.contains("+B"));

    let _ = fs::remove_dir_all(&dir);
}

// MARK: - Cursor `store.db` Protobuf & SQLite Reader

#[test]
fn golden_cursor_store_protobuf_context_and_messages() {
    let dir = temp_dir("cursor-store");

    // Build root blob with field 5 -> field 1 = 42000 (used_tokens), field 2 = 200000 (window_limit)
    // and field 1 -> child hash `aabbccdd`
    let mut sub_usage = Vec::new();
    encode_pb_varint_field(1, 42_000, &mut sub_usage);
    encode_pb_varint_field(2, 200_000, &mut sub_usage);

    let child_id = vec![0xab; 32];
    let child_id_hex: String = child_id.iter().map(|b| format!("{b:02x}")).collect();
    let mut root_blob = Vec::new();
    encode_pb_bytes_field(1, &child_id, &mut root_blob);
    encode_pb_bytes_field(5, &sub_usage, &mut root_blob);

    let (used_tokens, window_limit) =
        parse_root_blob_context_usage(&root_blob).expect("root blob context usage");
    assert_eq!(used_tokens, 42_000);
    assert_eq!(window_limit, 200_000);

    // Populate a store.db SQLite file
    let db_path = dir.join("store.db");
    let conn = Connection::open(&db_path).unwrap();
    conn.execute_batch(
        "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
         CREATE TABLE blobs (id TEXT PRIMARY KEY, data BLOB);",
    )
    .unwrap();
    let meta_json = r#"{"latestRootBlobId":"root1","name":"Test"}"#;
    let hex_meta: String = meta_json.bytes().map(|b| format!("{b:02x}")).collect();
    conn.execute("INSERT INTO meta VALUES ('0', ?1)", [hex_meta])
        .unwrap();
    conn.execute("INSERT INTO blobs VALUES ('root1', ?1)", [&root_blob])
        .unwrap();
    let child_msg = br#"{"role":"user","content":"Fix the parser"}"#;
    conn.execute(
        "INSERT INTO blobs VALUES (?1, ?2)",
        rusqlite::params![child_id_hex, child_msg.as_slice()],
    )
    .unwrap();
    drop(conn);

    let db_ctx = load_context_usage_from_db(&db_path).expect("load context usage from db");
    assert_eq!(db_ctx.used_tokens, 42_000);
    assert_eq!(db_ctx.window_limit, 200_000);

    let msgs = load_messages_from_db(&db_path).expect("load messages from db");
    assert_eq!(msgs.len(), 1);
    assert_eq!(msgs[0].role, "user");
    assert_eq!(msgs[0].content.as_str(), Some("Fix the parser"));

    let _ = fs::remove_dir_all(&dir);
}

// MARK: - Subagents Golden Fixtures

#[test]
fn golden_subagent_parsers_all_engines() {
    let dir = temp_dir("subagents");

    // 1. Codex rollout subagent meta (truncated huge first line prefix)
    let prefix = r#"{"type":"session_meta","payload":{"id":"child-1","source":{"subagent":{"thread_spawn":{"parent_thread_id":"parent-1","depth":2,"agent_role":"explorer","agent_nickname":"Scout"}}},"base_instructions":"HUGE..."#;
    let meta = parse_codex_rollout_subagent_meta_prefix(prefix, "fallback").expect("prefix meta");
    assert_eq!(meta.thread_id, "child-1");
    assert_eq!(meta.parent_thread_id, "parent-1");
    assert_eq!(meta.depth, 2);
    assert_eq!(meta.agent_role.as_deref(), Some("explorer"));
    assert_eq!(meta.agent_nickname.as_deref(), Some("Scout"));

    // 2. Claude subagent meta + JSONL stats
    let claude_meta_path = dir.join("agent-sub1.meta.json");
    fs::write(
        &claude_meta_path,
        r#"{"agentType":"Explore","name":"finder","description":"Scan repo","parentAgentId":"agent-root","spawnDepth":2,"finished":true}"#,
    )
    .unwrap();
    let claude_meta = parse_claude_subagent_meta(&claude_meta_path).unwrap();
    assert_eq!(claude_meta.agent_type.as_deref(), Some("Explore"));
    assert_eq!(claude_meta.spawn_depth, Some(2));
    assert!(claude_meta.finished);

    let claude_jsonl = dir.join("agent-sub1.jsonl");
    fs::write(
        &claude_jsonl,
        concat!(
            r#"{"type":"user","timestamp":"2026-04-01T10:00:00Z","message":{"content":"Find usages"}}"#,
            "\n",
            r#"{"type":"assistant","timestamp":"2026-04-01T10:00:05Z","message":{"id":"m1","stop_reason":"end_turn","usage":{"input_tokens":100,"cache_read_input_tokens":50,"output_tokens":20},"content":[{"type":"tool_use","name":"Grep","input":{"pattern":"Foo"}}]}}"#,
            "\n"
        ),
    )
    .unwrap();
    let c_stats = parse_claude_subagent_jsonl_stats(&claude_jsonl);
    assert_eq!(c_stats.input_tokens, 150);
    assert_eq!(c_stats.output_tokens, 20);
    assert_eq!(c_stats.first_prompt.as_deref(), Some("Find usages"));
    assert_eq!(c_stats.latest_tool_activity.as_deref(), Some("Searching Foo"));

    // 3. Codex rollout stats
    let codex_jsonl = dir.join("rollout-sub.jsonl");
    fs::write(
        &codex_jsonl,
        concat!(
            r#"{"type":"event_msg","timestamp":"2026-04-01T10:00:00Z","payload":{"type":"task_started"}}"#,
            "\n",
            r#"{"type":"event_msg","timestamp":"2026-04-01T10:00:01Z","payload":{"type":"user_message","message":"Audit tests"}}"#,
            "\n",
            r#"{"type":"event_msg","timestamp":"2026-04-01T10:00:05Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":500,"output_tokens":75}}}}"#,
            "\n",
            r#"{"type":"event_msg","timestamp":"2026-04-01T10:00:06Z","payload":{"type":"task_complete"}}"#,
            "\n"
        ),
    )
    .unwrap();
    let cx_stats = parse_codex_rollout_stats(&codex_jsonl);
    assert_eq!(cx_stats.input_tokens, 500);
    assert_eq!(cx_stats.output_tokens, 75);
    assert_eq!(cx_stats.terminal_status.as_deref(), Some("completed"));

    // 4. Cursor parent Task calls + subagent JSONL + timestamp tag
    let cursor_parent = dir.join("cursor-parent.jsonl");
    fs::write(
        &cursor_parent,
        r#"{"role":"assistant","message":{"content":[{"type":"tool_use","name":"Task","input":{"subagent_type":"explore","description":"Search Swift files","prompt":"Inspect all Swift files under Features/Terminal"}}]}}"#,
    )
    .unwrap();
    let parent_calls = parse_cursor_parent_task_calls(&cursor_parent);
    assert_eq!(parent_calls.len(), 1);
    assert_eq!(parent_calls[0].subagent_type.as_deref(), Some("explore"));

    let cursor_sub = dir.join("cursor-sub.jsonl");
    fs::write(
        &cursor_sub,
        concat!(
            r#"{"role":"user","message":{"content":"<timestamp>Wednesday, Nov 25, 2026, 10:31 AM (UTC+8)</timestamp><user_query>Inspect all Swift files under Features/Terminal</user_query>"}}"#,
            "\n",
            r#"{"type":"turn_ended","status":"completed"}"#,
            "\n"
        ),
    )
    .unwrap();
    let cur_stats = parse_cursor_subagent_jsonl(&cursor_sub);
    assert!(cur_stats.parsed_start_secs.is_some());
    assert_eq!(cur_stats.turn_ended_status.as_deref(), Some("completed"));
    assert!(extract_cursor_timestamp_tag(
        "<timestamp>Wednesday, Nov 25, 2026, 10:31 AM (UTC+8)</timestamp>"
    )
    .is_some());

    // 5. Antigravity invoke_subagent metadata + SQLite count
    let brain_dir = dir.join("brain/parent-conv/.system_generated/logs");
    fs::create_dir_all(&brain_dir).unwrap();
    let agy_parent = brain_dir.join("transcript.jsonl");
    fs::write(
        &agy_parent,
        concat!(
            r#"{"type":"PLANNER_RESPONSE","created_at":"2026-04-01T10:00:00Z","tool_calls":[{"name":"invoke_subagent","args":{"Role":"\"Researcher\"","TypeName":"\"research\"","Prompt":"\"Audit parsers\""}}]}"#,
            "\n",
            r#"{"type":"GENERIC","content":"Subagent launched: {\"conversationId\":\"child-conv-1\"}"}"#,
            "\n"
        ),
    )
    .unwrap();
    let agy_meta = parse_agy_invoke_subagent_metadata(&agy_parent);
    assert_eq!(
        agy_meta.get("child-conv-1").and_then(|m| m.role.as_deref()),
        Some("Researcher")
    );
    let agy_db = dir.join("conversation_summaries.db");
    let conn = Connection::open(&agy_db).unwrap();
    conn.execute_batch(
        "CREATE TABLE conversation_summaries (conversation_id TEXT, parent_conversation_id TEXT);
         INSERT INTO conversation_summaries VALUES ('child-conv-1', 'parent-conv');",
    )
    .unwrap();
    drop(conn);
    assert_eq!(agy_subagent_count("parent-conv", &agy_parent), 1);

    let _ = fs::remove_dir_all(&dir);
}

// MARK: - Live Transcript Signals, First-Line CWD, Titles & Catalogs

#[test]
fn golden_signals_cwd_titles_and_catalogs() {
    let dir = temp_dir("signals");

    // 1. Codex live signals
    let codex_sig = parse_latest_codex_signals(concat!(
        r#"{"type":"turn_context","payload":{"model":"gpt-5.4","effort":"high","approval_policy":"never","sandbox_policy":{"type":"danger-full-access"}}}"#,
        "\n",
        r#"{"type":"turn_context","payload":{"collaboration_mode":{"mode":"plan","settings":{"model":"gpt-5.4","reasoning_effort":"xhigh"}}}}"#,
        "\n"
    ))
    .unwrap();
    assert_eq!(codex_sig.model_id.as_deref(), Some("gpt-5.4"));
    assert_eq!(codex_sig.effort.as_deref(), Some("xhigh"));
    assert_eq!(codex_sig.permission_mode.as_deref(), Some("plan"));

    // 2. Claude live signals
    let claude_sig = parse_latest_claude_signals(concat!(
        r#"{"type":"permission-mode","permissionMode":"acceptEdits"}"#,
        "\n",
        r#"{"type":"user","message":{"content":"<command-name>/model</command-name><command-args>opus[1m]</command-args>"}}"#,
        "\n",
        r#"{"type":"user","message":{"content":"<local-command-stdout>Set model to Opus (1M) for this session</local-command-stdout>"}}"#,
        "\n",
        r#"{"type":"user","message":{"content":"<local-command-stdout>Set effort level to max</local-command-stdout>"}}"#,
        "\n"
    ))
    .unwrap();
    assert_eq!(claude_sig.model_id.as_deref(), Some("opus[1m]"));
    assert_eq!(claude_sig.display_label.as_deref(), Some("Opus (1M)"));
    assert_eq!(claude_sig.effort.as_deref(), Some("max"));
    assert_eq!(claude_sig.permission_mode.as_deref(), Some("acceptEdits"));

    // 3. Codex streaming first-line CWD scanner (with huge prefix before cwd)
    let huge_padding = "x".repeat(64 * 1024);
    let rollout_line = format!(
        r#"{{"type":"session_meta","payload":{{"base_instructions":"{huge_padding}","cwd":"/Users/dev/project-a"}}}}"#
    );
    assert_eq!(
        scan_codex_first_line_cwd_bytes(rollout_line.as_bytes()).as_deref(),
        Some("/Users/dev/project-a")
    );
    let rollout_file = dir.join("rollout-cwd.jsonl");
    fs::write(&rollout_file, format!("{rollout_line}\n")).unwrap();
    assert_eq!(
        extract_codex_first_line_cwd(&rollout_file).as_deref(),
        Some("/Users/dev/project-a")
    );

    // 4. Transcript titles
    let claude_t = dir.join("title-claude.jsonl");
    fs::write(
        &claude_t,
        r#"{"type":"user","message":{"role":"user","content":"<command-name>/plan</command-name><command-args>Refactor agent core</command-args>"}}"#,
    )
    .unwrap();
    assert_eq!(
        extract_transcript_title("claude", &claude_t).as_deref(),
        Some("/plan Refactor agent core")
    );

    // 4b. TraeCli history_mutation skips # AGENTS.md and <turn_aborted> injected context
    let trae_injected = dir.join("title-trae-injected.jsonl");
    fs::write(
        &trae_injected,
        concat!(
            "{\"type\":\"session_meta\",\"payload\":{\"id\":\"t1\",\"cwd\":\"/repo\"}}\n",
            "{\"type\":\"history_mutation\",\"payload\":{\"items\":[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"# AGENTS.md instructions for /repo\\n\\n<INSTRUCTIONS>...\"}]}]}}\n",
            "{\"type\":\"history_mutation\",\"payload\":{\"items\":[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"<turn_aborted>\\nThe user interrupted the previous turn on purpose.\"}]}]}}\n",
            "{\"type\":\"history_mutation\",\"payload\":{\"display_completions\":[{\"item\":{\"type\":\"UserMessage\",\"content\":[{\"type\":\"text\",\"text\":\"Fix live replay title parsing\"}]}}],\"items\":[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"Fix live replay title parsing\"}]}]}}\n"
        ),
    )
    .unwrap();
    assert_eq!(
        extract_transcript_title("traecli", &trae_injected).as_deref(),
        Some("Fix live replay title parsing")
    );

    // 4c. Codex / TraeCli rollout with >256 KiB system preamble before first real user turn
    let codex_large_preamble = dir.join("title-codex-large-preamble.jsonl");
    let big_world_state = "x".repeat(300 * 1024);
    let large_content = format!(
        "{{\"type\":\"session_meta\",\"payload\":{{\"id\":\"cx-big\",\"cwd\":\"/repo\"}}}}\n\
         {{\"type\":\"response_item\",\"payload\":{{\"type\":\"message\",\"role\":\"user\",\"content\":[{{\"type\":\"input_text\",\"text\":\"# AGENTS.md instructions for /repo\"}}]}}}}\n\
         {{\"type\":\"world_state\",\"payload\":{{\"blob\":\"{big_world_state}\"}}}}\n\
         {{\"type\":\"response_item\",\"payload\":{{\"type\":\"message\",\"role\":\"user\",\"content\":[{{\"type\":\"input_text\",\"text\":\"Actual prompt past 300KB\"}}]}}}}\n"
    );
    fs::write(&codex_large_preamble, large_content).unwrap();
    assert_eq!(
        extract_transcript_title("codex", &codex_large_preamble).as_deref(),
        Some("Actual prompt past 300KB")
    );

    // 5. Live model catalog loader (Codex config.toml + models_cache.json)
    let fake_home = dir.join("home");
    fs::create_dir_all(fake_home.join(".codex")).unwrap();
    fs::write(
        fake_home.join(".codex/config.toml"),
        "model = \"gpt-5.4\"\nmodel_reasoning_effort = \"high\"\n",
    )
    .unwrap();
    fs::write(
        fake_home.join(".codex/models_cache.json"),
        r#"{"models":[{"slug":"gpt-5.4","display_name":"GPT-5.4","supported_reasoning_levels":[{"effort":"medium"},{"effort":"high"}]}]}"#,
    )
    .unwrap();
    let catalog = load_live_model_catalog("codex", None, &fake_home);
    assert_eq!(catalog.configured_model_id.as_deref(), Some("gpt-5.4"));
    assert_eq!(catalog.configured_effort.as_deref(), Some("high"));
    assert_eq!(catalog.options.len(), 1);

    // 5b. Antigravity live model catalog separates base models from reasoning effort
    fs::create_dir_all(fake_home.join(".gemini/antigravity-cli")).unwrap();
    fs::write(
        fake_home.join(".gemini/antigravity-cli/settings.json"),
        r#"{"model":"Gemini Neon (XHigh)"}"#,
    )
    .unwrap();
    let agy_catalog = load_live_model_catalog("agy", None, &fake_home);
    assert_eq!(
        agy_catalog.configured_model_id.as_deref(),
        Some("gemini-4-neon")
    );
    assert_eq!(
        agy_catalog.configured_display_name.as_deref(),
        Some("Gemini 4 Neon")
    );
    assert_eq!(agy_catalog.configured_effort.as_deref(), Some("xhigh"));
    assert!(
        !agy_catalog.options.iter().any(|o| o.id.ends_with("-high") || o.id.ends_with("-xhigh")),
        "Antigravity presets must not bake reasoning effort into model IDs: {:?}",
        agy_catalog.options
    );
    let neon = agy_catalog
        .options
        .iter()
        .find(|o| o.id == "gemini-4-neon")
        .expect("gemini-4-neon preset present");
    assert_eq!(
        neon.supported_efforts.as_deref(),
        Some(&["low".to_string(), "medium".to_string(), "high".to_string(), "xhigh".to_string()][..])
    );
    let opus = agy_catalog
        .options
        .iter()
        .find(|o| o.id == "claude-opus-5-5")
        .expect("claude-opus-5-5 preset present");
    assert_eq!(
        opus.supported_efforts.as_deref(),
        Some(&["low".to_string(), "medium".to_string(), "high".to_string()][..])
    );

    let _ = fs::remove_dir_all(&dir);
}

// MARK: - Launch Flags, Transcript Path Locator & Stream AvailableTools

#[test]
fn golden_launch_flags_locator_and_stream_tools() {
    let registry = AgentRegistry::load_embedded().unwrap();

    // 1. Shell command extraction with env prefix + secret config filtering
    let extracted = extract_from_shell_command(
        "FOO=1 codex --model gpt-5.4 -c api_key=secret -c model_reasoning_effort=high --yolo resume sess-1",
    )
    .unwrap();
    assert_eq!(extracted.agent_id, "codex");
    assert_eq!(extracted.session_id_from_argv.as_deref(), Some("sess-1"));
    assert_eq!(extracted.permission_mode.as_deref(), Some("fullAccess"));
    assert!(extracted.safe_arguments.contains(&"--yolo".to_string()));
    assert!(!extracted.safe_arguments.iter().any(|a| a.contains("secret")));

    // 2. Agy orthogonal `--dangerously-skip-permissions` + `--mode plan`
    let merged = merging_permission_mode(
        Some("plan"),
        "agy",
        &["--dangerously-skip-permissions".to_string()],
        true,
        &registry,
    );
    assert_eq!(
        merged,
        vec![
            "--dangerously-skip-permissions".to_string(),
            "--mode".to_string(),
            "plan".to_string()
        ]
    );

    // 3. Deduplicate single-value flags (last wins) while preserving repeatable `--add-dir`
    let deduped = deduplicate_arguments(&[
        "--model".into(),
        "sonnet".into(),
        "--add-dir".into(),
        "/a".into(),
        "--add-dir".into(),
        "/b".into(),
        "--model".into(),
        "opus".into(),
    ]);
    assert_eq!(
        deduped,
        vec!["--add-dir", "/a", "--add-dir", "/b", "--model", "opus"]
    );

    // 4. Node wrapper argv identification
    let node_claude = extract_from_argv(
        Some("/opt/homebrew/bin/node"),
        &[
            "node".into(),
            "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js".into(),
            "--permission-mode".into(),
            "plan".into(),
        ],
    )
    .unwrap();
    assert_eq!(node_claude.agent_id, "claude");
    assert_eq!(node_claude.permission_mode.as_deref(), Some("plan"));

    // 5. Transcript path locator prefers isolated AdeckDaemon runtime-homes over default HOME
    let dir = temp_dir("locator");
    let data_dir = dir.join("adeck-daemon-data");
    let home_dir = dir.join("home");
    let isolated = data_dir
        .join("runtime-homes/abc123/coord-claude/state/projects/-repo")
        .join("sess-42.jsonl");
    fs::create_dir_all(isolated.parent().unwrap()).unwrap();
    fs::write(&isolated, "{}\n").unwrap();
    let fallback = home_dir
        .join(".claude/projects/-repo")
        .join("sess-42.jsonl");
    fs::create_dir_all(fallback.parent().unwrap()).unwrap();
    fs::write(&fallback, "{}\n").unwrap();

    let located = locate_underlying_cli_transcript(
        "claude",
        "sess-42",
        Some("/repo"),
        &data_dir,
        &home_dir,
    )
    .unwrap();
    assert_eq!(located, isolated.to_string_lossy());

    // 6. StreamDecoder emits AvailableTools & errors array
    let mut claude_dec = registry.driver("claude").unwrap().create_stream_decoder();
    let init_evs = claude_dec.push_line(
        r#"{"type":"system","subtype":"init","tools":["Read","Edit"],"session_id":"s1"}"#,
    );
    assert!(init_evs.iter().any(|e| matches!(
        e,
        CanonicalEvent::AvailableTools { tools } if tools == &vec!["Read".to_string(), "Edit".to_string()]
    )));
    let err_evs = claude_dec.push_line(
        r#"{"type":"result","is_error":true,"errors":["Auth failed","Bad model"]}"#,
    );
    assert!(err_evs.iter().any(|e| matches!(
        e,
        CanonicalEvent::Error { message } if message == "Auth failed\nBad model"
    )));

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn golden_checklists_cover_agy_truncation_codex_plan_update_opencode_sqlite_and_incremental() {
    use std::io::Write;

    let dir = temp_dir("checklists");

    // 1. Antigravity transcript.jsonl with truncated tool_calls recovers full update_steps from transcript_full.jsonl
    let agy_compact = dir.join("transcript.jsonl");
    let agy_full = dir.join("transcript_full.jsonl");
    fs::write(
        &agy_compact,
        concat!(
            r#"{"type":"USER_INPUT","step_index":1,"content":"Ship checklists"}"#,
            "\n",
            r#"{"type":"PLANNER_RESPONSE","step_index":2,"created_at":"2026-04-01T10:00:00Z","truncated_fields":["tool_calls"],"tool_calls":[{"name":"default_api:update_steps","args":{"steps":"[{\"title\":\"Step A\",\"status\":\"done\"},{\"title\":\"Step B\",\"status\":\"in_pro... [truncated]"}}]}"#,
            "\n"
        ),
    )
    .unwrap();
    fs::write(
        &agy_full,
        concat!(
            r#"{"type":"USER_INPUT","step_index":1,"content":"Ship checklists"}"#,
            "\n",
            r#"{"type":"PLANNER_RESPONSE","step_index":2,"created_at":"2026-04-01T10:00:00Z","tool_calls":[{"name":"default_api:update_steps","args":{"steps":[{"title":"Step A","status":"done"},{"title":"Step B","status":"in_progress"},{"title":"Step C","status":"pending"}]}}]}"#,
            "\n"
        ),
    )
    .unwrap();

    let agy_tools = parse_tool_uses("agy", &agy_compact);
    let agy_checklist = parse_checklist_for_session("agy", &agy_compact, &agy_tools)
        .expect("expected recovered Antigravity checklist");
    assert_eq!(agy_checklist.steps.len(), 3);
    assert_eq!(agy_checklist.steps[0].status, ChecklistStepStatus::Completed);
    assert_eq!(agy_checklist.steps[1].status, ChecklistStepStatus::InProgress);
    assert_eq!(agy_checklist.steps[2].status, ChecklistStepStatus::Pending);
    assert_eq!(agy_checklist.turn_id.as_deref(), Some("agy-step-1"));

    // IncrementalSessionState also exposes the same checklist and refreshes on append.
    let mut inc = IncrementalSessionState::new("agy".into(), agy_compact.clone());
    inc.advance_from_disk();
    let inc_initial = inc.ensure_checklist().expect("incremental checklist");
    assert_eq!(inc_initial.steps.len(), 3);
    assert_eq!(inc_initial.steps[1].status, ChecklistStepStatus::InProgress);

    let mut append = fs::OpenOptions::new().append(true).open(&agy_compact).unwrap();
    writeln!(
        append,
        r#"{{"type":"PLANNER_RESPONSE","step_index":3,"created_at":"2026-04-01T10:01:00Z","tool_calls":[{{"name":"update_steps","args":{{"steps":[{{"title":"Step A","status":"done"}},{{"title":"Step B","status":"done"}},{{"title":"Step C","status":"done"}}]}}}}]}}"#
    )
    .unwrap();
    inc.advance_from_disk();
    let inc_updated = inc.ensure_checklist().expect("updated checklist");
    assert!(inc_updated
        .steps
        .iter()
        .all(|s| s.status == ChecklistStepStatus::Completed));

    // 2. Codex rollout parses event_msg(plan_update) and deduplicates identical preceding update_plan tool call
    let codex_path = dir.join("codex-plan.jsonl");
    fs::write(
        &codex_path,
        concat!(
            r#"{"type":"response_item","timestamp":"2026-04-01T10:00:01Z","payload":{"type":"function_call","name":"update_plan","call_id":"call_1","arguments":"{\"explanation\":\"Working\",\"plan\":[{\"step\":\"Audit\",\"status\":\"completed\"},{\"step\":\"Implement\",\"status\":\"in_progress\"}]}"}}"#,
            "\n",
            r#"{"type":"event_msg","timestamp":"2026-04-01T10:00:01Z","payload":{"type":"plan_update","explanation":"Working","plan":[{"step":"Audit","status":"completed"},{"step":"Implement","status":"in_progress"}]}}"#,
            "\n",
            r#"{"type":"event_msg","timestamp":"2026-04-01T10:00:10Z","payload":{"type":"plan_update","explanation":"Almost done","plan":[{"step":"Audit","status":"completed"},{"step":"Implement","status":"completed"},{"step":"Verify","status":"in_progress"}]}}"#,
            "\n"
        ),
    )
    .unwrap();
    let codex_tools = parse_tool_uses("codex", &codex_path);
    assert_eq!(
        codex_tools.len(),
        2,
        "duplicate event_msg plan_update should be deduplicated"
    );
    let codex_checklist = parse_checklist_for_session("codex", &codex_path, &codex_tools)
        .expect("expected codex checklist");
    assert_eq!(codex_checklist.steps.len(), 3);
    assert_eq!(codex_checklist.explanation.as_deref(), Some("Almost done"));
    assert_eq!(codex_checklist.steps[2].title, "Verify");
    assert_eq!(codex_checklist.steps[2].status, ChecklistStepStatus::InProgress);

    // 3. OpenCode SQLite todo table fallback when no todowrite tool parts are present
    let oc_db = dir.join("opencode-todo.db");
    let conn = Connection::open(&oc_db).unwrap();
    conn.execute_batch(
        "CREATE TABLE todo (session_id TEXT, content TEXT, status TEXT, priority TEXT, position INTEGER, time_updated INTEGER);",
    )
    .unwrap();
    conn.execute(
        "INSERT INTO todo VALUES ('ses_todo', 'Second task', 'in_progress', 'high', 2, 2000)",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO todo VALUES ('ses_todo', 'First task', 'completed', 'medium', 1, 1500)",
        [],
    )
    .unwrap();
    drop(conn);
    let oc_spec = PathBuf::from(format!("{}#ses_todo", oc_db.display()));
    let oc_checklist = parse_checklist_for_session("opencode", &oc_spec, &[])
        .expect("expected opencode SQLite todo checklist");
    assert_eq!(oc_checklist.steps.len(), 2);
    assert_eq!(oc_checklist.steps[0].title, "First task");
    assert_eq!(oc_checklist.steps[0].status, ChecklistStepStatus::Completed);
    assert_eq!(oc_checklist.steps[1].title, "Second task");
    assert_eq!(oc_checklist.steps[1].status, ChecklistStepStatus::InProgress);
    assert_eq!(oc_checklist.steps[1].priority.as_deref(), Some("high"));

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn golden_agy_recovers_truncated_messages_thinking_tools_diffs_and_delayed_full_flush() {
    let dir = temp_dir("agy-truncation-recovery");
    let compact = dir.join("transcript.jsonl");
    let full = dir.join("transcript_full.jsonl");

    let compact_payload = concat!(
        r#"{"step_index":0,"type":"USER_INPUT","created_at":"2026-04-02T10:00:00Z","content":"<USER_REQUEST>\nRefactor module\n</USER_REQUEST>"}"#,
        "\n",
        r#"{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-04-02T10:00:02Z","truncated_fields":["thinking","tool_calls"],"thinking":"Thinking <truncated 500 bytes> end","tool_calls":[{"name":"edit_file","args":{"Path":"\"/tmp/demo.rs\"","Target":"\"fn old() {}\"","Replacement":"\"<truncated 400 bytes>\""}}]}"#,
        "\n",
        r#"{"step_index":2,"type":"GENERIC","status":"DONE","created_at":"2026-04-02T10:00:03Z","truncated_fields":["content"],"content":"Output <truncated 900 bytes>"}"#,
        "\n",
        r#"{"step_index":3,"type":"PLANNER_RESPONSE","created_at":"2026-04-02T10:00:05Z","truncated_fields":["content"],"content":"| Col A | Col B |\n| --- | --- |\n<truncated 1938 bytes>\n| End | Row |"}"#,
        "\n"
    );
    fs::write(&compact, compact_payload).unwrap();

    // Simulate a delayed flush race: compact transcript arrives first while transcript_full.jsonl
    // is not yet written. IncrementalSessionState parses compact content initially.
    let reg = AgentRegistry::load_embedded().unwrap();
    let mut state = IncrementalSessionState::new("agy".into(), compact.clone());
    state.advance_from_disk();
    let before_messages = state.ensure_messages(&reg);
    assert_eq!(before_messages.len(), 2);
    assert!(before_messages[1].text.contains("<truncated 1938 bytes>"));
    let rev_before = state.revision();

    // Now Antigravity flushes transcript_full.jsonl without modifying transcript.jsonl.
    let full_table = "| Col A | Col B |\n| --- | --- |\n| Mid 1 | Full value 1 |\n| Mid 2 | Full value 2 |\n| End | Row |";
    let full_payload = format!(
        "{}\n{}\n{}\n{}\n",
        serde_json::json!({
            "step_index": 0,
            "type": "USER_INPUT",
            "created_at": "2026-04-02T10:00:00Z",
            "content": "<USER_REQUEST>\nRefactor module\n</USER_REQUEST>"
        }),
        serde_json::json!({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "created_at": "2026-04-02T10:00:02Z",
            "thinking": "Complete untruncated chain of thought for refactoring.",
            "tool_calls": [{
                "name": "edit_file",
                "args": {
                    "Path": "\"/tmp/demo.rs\"",
                    "Target": "\"fn old() {}\"",
                    "Replacement": "\"fn new_impl() {\\n    println!(\\\"ready\\\");\\n}\""
                }
            }]
        }),
        serde_json::json!({
            "step_index": 2,
            "type": "GENERIC",
            "status": "DONE",
            "created_at": "2026-04-02T10:00:03Z",
            "content": "Made 1 replacement in /tmp/demo.rs with full verification output."
        }),
        serde_json::json!({
            "step_index": 3,
            "type": "PLANNER_RESPONSE",
            "created_at": "2026-04-02T10:00:05Z",
            "content": full_table
        })
    );
    fs::write(&full, full_payload).unwrap();

    // Companion fingerprint detects transcript_full.jsonl and refreshes all cached fields.
    state.advance_from_disk();
    assert!(state.revision() > rev_before);

    let messages = state.ensure_messages(&reg);
    assert_eq!(messages.len(), 2);
    assert_eq!(messages[1].text, full_table);
    assert!(!messages[1].text.contains("<truncated"));

    let tools = state.ensure_tools();
    assert_eq!(tools.len(), 2);
    assert_eq!(
        tools[0].input,
        "Complete untruncated chain of thought for refactoring."
    );
    assert!(tools[1].input.contains("fn new_impl()"));
    assert_eq!(
        tools[1].output.as_deref(),
        Some("Made 1 replacement in /tmp/demo.rs with full verification output.")
    );

    let diffs = state.ensure_diffs();
    assert_eq!(diffs.len(), 1);
    assert_eq!(diffs[0].file_path, "/tmp/demo.rs");
    assert!(diffs[0].patch.contains("fn new_impl()"));

    let _ = fs::remove_dir_all(&dir);
}
