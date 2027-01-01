use std::ffi::{CStr, CString};
use std::path::PathBuf;

use adeck_agent_core::ffi::*;
use adeck_agent_core::{
    AgentRegistry, CanonicalEvent, DriverProtocol, StreamFinishResult, THINKING_ACTIVITY_NAME,
    TokenUsage,
};

fn fixture_for_protocol(protocol: DriverProtocol) -> &'static str {
    match protocol {
        DriverProtocol::Claude => include_str!("fixtures/claude_stream.ndjson"),
        DriverProtocol::Cursor => include_str!("fixtures/cursor_stream.ndjson"),
        DriverProtocol::Codex | DriverProtocol::Traecli => {
            include_str!("fixtures/codex_stream.ndjson")
        }
        DriverProtocol::Antigravity => include_str!("fixtures/antigravity_stream.ndjson"),
        DriverProtocol::Gemini => include_str!("fixtures/gemini_stream.ndjson"),
        DriverProtocol::Opencode => include_str!("fixtures/opencode_stream.ndjson"),
        DriverProtocol::Acp => include_str!("fixtures/acp_stream.ndjson"),
        DriverProtocol::PlainText => include_str!("fixtures/plain_text_stream.txt"),
    }
}

#[test]
fn golden_contract_enforces_declared_capabilities_for_every_registered_driver() {
    let reg = AgentRegistry::load_embedded().expect("manifest must load");
    assert!(reg.all_drivers().len() >= 15);

    for driver in reg.adeck_daemon_drivers() {
        let id = driver.id();
        let caps = driver.capabilities();
        let protocol = driver
            .descriptor()
            .cli
            .as_ref()
            .expect("adeck-daemon driver must declare cli contract")
            .protocol;

        let fixture = fixture_for_protocol(protocol);
        let mut decoder = driver.create_stream_decoder();
        let mut all_events = Vec::new();
        for line in fixture.lines() {
            all_events.extend(decoder.push_line(line));
        }
        let finished = decoder.finish("");

        assert!(
            finished.unknown_event_types.is_empty(),
            "driver '{id}' reported unexpected unknown events on golden fixture: {:?}",
            finished.unknown_event_types
        );

        if caps.streaming_deltas {
            assert!(
                all_events
                    .iter()
                    .any(|ev| matches!(ev, CanonicalEvent::Delta { text } if !text.is_empty())),
                "driver '{id}' declares streaming_deltas=true but emitted no Delta event"
            );
            assert!(
                !finished.reply.trim().is_empty(),
                "driver '{id}' returned empty reply"
            );
        }

        if caps.resume {
            assert!(
                finished.cli_session_id.is_some(),
                "driver '{id}' declares resume=true but captured no cli_session_id"
            );
            assert!(
                all_events
                    .iter()
                    .any(|ev| matches!(ev, CanonicalEvent::SessionId { .. })),
                "driver '{id}' declares resume=true but emitted no SessionId event"
            );
        }

        if caps.tool_activities {
            let tool_acts: Vec<_> = finished
                .activities
                .iter()
                .filter(|a| !a.is_thinking())
                .collect();
            assert!(
                !tool_acts.is_empty(),
                "driver '{id}' declares tool_activities=true but produced no tool activity"
            );
            assert!(
                tool_acts.iter().any(|a| a.status == "completed"),
                "driver '{id}' had no completed tool activity: {:?}",
                tool_acts
            );
        }

        if caps.thinking {
            assert!(
                all_events
                    .iter()
                    .any(|ev| matches!(ev, CanonicalEvent::Thinking { text, .. } if !text.is_empty())),
                "driver '{id}' declares thinking=true but emitted no Thinking event"
            );
            assert!(
                finished
                    .activities
                    .iter()
                    .any(|a| a.name == THINKING_ACTIVITY_NAME && !a.input.is_empty()),
                "driver '{id}' declares thinking=true but recorded no __thinking__ activity"
            );
        }

        if caps.usage {
            let usage = finished
                .usage
                .as_ref()
                .unwrap_or_else(|| panic!("driver '{id}' declares usage=true but usage is None"));
            assert!(
                usage.has_data(),
                "driver '{id}' emitted empty usage: {usage:?}"
            );
            assert!(
                all_events
                    .iter()
                    .any(|ev| matches!(ev, CanonicalEvent::Usage { .. })),
                "driver '{id}' declares usage=true but emitted no Usage event"
            );
        }

        if caps.subagent {
            assert!(
                !finished.subagents.is_empty(),
                "driver '{id}' declares subagent=true but emitted no SubagentEvent"
            );
        }

        // CLI argv safety invariant: never place `--model` immediately after `-p`.
        let argv = driver.build_coordinator_argv(Some("test-model"), None, "--dash-prompt");
        for pair in argv.windows(2) {
            assert!(
                !(pair[0] == "-p" && pair[1] == "--model"),
                "driver '{id}' placed --model directly after -p: {argv:?}"
            );
        }
    }
}

#[test]
fn cursor_driver_parses_live_recorded_tool_calls_thinking_and_usage() {
    let reg = AgentRegistry::load_embedded().unwrap();
    let cursor = reg.driver("cursor-agent").expect("cursor alias must resolve");
    assert_eq!(cursor.id(), "cursor");

    let mut decoder = cursor.create_stream_decoder();
    let mut events = Vec::new();
    for line in include_str!("fixtures/cursor_stream.ndjson").lines() {
        events.extend(decoder.push_line(line));
    }
    let res = decoder.finish("");

    assert_eq!(res.reply, "OK");
    assert_eq!(
        res.cli_session_id.as_deref(),
        Some("ac988b91-c02f-46d9-82f5-94e4d1477f97")
    );

    // Thinking + Bash tool call + Subagent tool call
    assert!(
        res.activities
            .iter()
            .any(|a| a.name == THINKING_ACTIVITY_NAME && a.input.contains("echo hello_cursor_probe"))
    );
    let shell = res
        .activities
        .iter()
        .find(|a| a.name == "Bash")
        .expect("cursor shellToolCall must map to Bash activity");
    assert!(shell.input.contains("echo hello_cursor_probe"));
    assert_eq!(shell.output.as_deref(), Some("hello_cursor_probe"));
    assert_eq!(shell.status, "completed");

    let usage = res.usage.expect("cursor result usage must be captured");
    assert_eq!(usage.model.as_deref(), Some("Gemini Neon 300K High"));
    assert_eq!(usage.input_tokens, 22_024 + 27_125);
    assert_eq!(usage.cached_input_tokens, 27_125);
    assert_eq!(usage.output_tokens, 77);
    assert_eq!(usage.reasoning_tokens, 41);
    assert!(usage.reports_cache);
}

#[test]
fn unknown_top_level_events_are_tracked_and_deduplicated() {
    let reg = AgentRegistry::load_embedded().unwrap();
    let mut dec = reg.driver("cursor").unwrap().create_stream_decoder();
    let _ = dec.push_line(r#"{"type":"future_cursor_event","payload":1}"#);
    let _ = dec.push_line(r#"{"type":"future_cursor_event","payload":2}"#);
    let _ = dec.push_line(r#"{"type":"another_unknown_event"}"#);
    let res = dec.finish("");
    assert_eq!(
        res.unknown_event_types,
        vec![
            "future_cursor_event".to_string(),
            "another_unknown_event".to_string()
        ]
    );
}

#[test]
fn transcript_parsers_cover_claude_codex_antigravity_gemini_and_opencode() {
    let reg = AgentRegistry::load_embedded().unwrap();
    let tmp = std::env::temp_dir().join(format!(
        "adeck-agent-core-test-{}",
        std::process::id()
    ));
    let _ = std::fs::create_dir_all(&tmp);

    // 1. Claude JSONL
    let claude_path = tmp.join("claude.jsonl");
    std::fs::write(
        &claude_path,
        concat!(
            "{\"type\":\"user\",\"uuid\":\"u1\",\"sessionId\":\"cl-1\",\"timestamp\":\"2026-12-01T10:00:00Z\",\"message\":{\"content\":\"Hello\"}}\n",
            "{\"type\":\"assistant\",\"uuid\":\"a1\",\"timestamp\":\"2026-12-01T10:00:02Z\",\"message\":{\"id\":\"m1\",\"model\":\"claude-sonnet-4\",\"usage\":{\"input_tokens\":100,\"output_tokens\":20,\"cache_read_input_tokens\":400},\"content\":[{\"type\":\"text\",\"text\":\"Hi!\"}]}}\n",
            "{\"type\":\"assistant\",\"uuid\":\"a2\",\"timestamp\":\"2026-12-01T10:00:05Z\",\"message\":{\"id\":\"m1\",\"model\":\"claude-sonnet-4\",\"usage\":{\"input_tokens\":100,\"output_tokens\":45,\"cache_read_input_tokens\":400},\"content\":[{\"type\":\"text\",\"text\":\"Hi there!\"}]}}\n"
        ),
    )
    .unwrap();
    let cl_usage = reg.parse_token_usage("claude", &claude_path).unwrap();
    assert_eq!(cl_usage.input_tokens, 1000);
    assert_eq!(cl_usage.cached_input_tokens, 800);
    let cl_turns = reg.parse_token_usage_turns("claude", &claude_path, 0.0);
    assert_eq!(cl_turns.len(), 1);
    assert_eq!(cl_turns[0].output_tokens, 45);
    let cl_doc = reg.parse_transcript("claude", &claude_path).unwrap();
    assert_eq!(cl_doc.session_id.as_deref(), Some("cl-1"));
    assert_eq!(cl_doc.messages.len(), 3);

    // 2. Codex / TraeCli JSONL
    let codex_path = tmp.join("codex.jsonl");
    std::fs::write(
        &codex_path,
        concat!(
            "{\"type\":\"session_meta\",\"payload\":{\"id\":\"th-1\",\"model\":\"gpt-5.4\"}}\n",
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-01T11:00:05Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":1000,\"output_tokens\":50,\"cached_input_tokens\":400}}}}\n",
            "{\"type\":\"event_msg\",\"timestamp\":\"2026-12-01T11:01:00Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":2500,\"output_tokens\":130,\"cached_input_tokens\":1400}}}}\n"
        ),
    )
    .unwrap();
    let cx_usage = reg.parse_token_usage("codex", &codex_path).unwrap();
    assert_eq!(cx_usage.input_tokens, 2500);
    assert_eq!(cx_usage.output_tokens, 130);
    assert_eq!(cx_usage.model.as_deref(), Some("gpt-5.4"));
    let cx_turns = reg.parse_token_usage_turns("traecli", &codex_path, 0.0);
    assert_eq!(cx_turns.len(), 2);
    assert_eq!(cx_turns[1].input_tokens, 1500);

    // 3. Antigravity JSONL
    let agy_path = tmp.join("agy.jsonl");
    std::fs::write(
        &agy_path,
        "{\"type\":\"PLANNER_RESPONSE\",\"created_at\":\"2026-12-01T12:00:00Z\",\"model\":\"gemini-4-neon\",\"input_tokens\":200,\"cache_read_tokens\":800,\"output_tokens\":60,\"response\":\"Done\"}\n",
    )
    .unwrap();
    let agy_usage = reg.parse_token_usage("agy", &agy_path).unwrap();
    assert_eq!(agy_usage.input_tokens, 1000);
    assert_eq!(agy_usage.cached_input_tokens, 800);
    assert_eq!(agy_usage.output_tokens, 60);

    // 4. Gemini JSON
    let gem_path = tmp.join("gemini.json");
    std::fs::write(
        &gem_path,
        r#"{"model":"gemini-2.5-pro","messages":[{"type":"assistant","usageMetadata":{"promptTokenCount":1200,"candidatesTokenCount":80,"cachedContentTokenCount":900},"content":"Hello"}]}"#,
    )
    .unwrap();
    let gem_usage = reg.parse_token_usage("gemini", &gem_path).unwrap();
    assert_eq!(gem_usage.input_tokens, 1200);
    assert_eq!(gem_usage.cached_input_tokens, 900);
    assert_eq!(gem_usage.output_tokens, 80);

    // 5. OpenCode SQLite
    let oc_db = tmp.join("opencode.db");
    let _ = std::fs::remove_file(&oc_db);
    {
        let conn = rusqlite::Connection::open(&oc_db).unwrap();
        conn.execute_batch(
            "CREATE TABLE message (id TEXT PRIMARY KEY, data TEXT);
             CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, data TEXT, time_created INTEGER);
             INSERT INTO message VALUES ('m1', '{\"role\":\"assistant\",\"model\":\"claude-sonnet-4\"}');
             INSERT INTO part VALUES ('p1', 'm1', 'ses_1', '{\"type\":\"text\",\"text\":\"Hello OC\",\"tokens\":{\"input\":500,\"output\":40,\"cache\":{\"read\":300}}}', 1733050000000);",
        )
        .unwrap();
    }
    let oc_spec = PathBuf::from(format!("{}#ses_1", oc_db.display()));
    let oc_usage = reg.parse_token_usage("opencode", &oc_spec).unwrap();
    assert_eq!(oc_usage.input_tokens, 500);
    assert_eq!(oc_usage.output_tokens, 40);
    assert_eq!(oc_usage.cached_input_tokens, 300);
    let oc_doc = reg.parse_transcript("opencode", &oc_spec).unwrap();
    assert_eq!(oc_doc.messages.len(), 1);
    assert_eq!(oc_doc.messages[0].text, "Hello OC");

    let _ = std::fs::remove_dir_all(&tmp);
}

#[test]
fn c_abi_ffi_round_trips_manifest_canonical_id_and_stream_decoder() {
    unsafe {
        let manifest_ptr = adeck_agent_core_desktop_manifest_json();
        assert!(!manifest_ptr.is_null());
        let manifest_str = CStr::from_ptr(manifest_ptr).to_str().unwrap().to_string();
        adeck_agent_core_string_free(manifest_ptr);
        let parsed: serde_json::Value = serde_json::from_str(&manifest_str).unwrap();
        let agents = parsed.get("agents").and_then(|v| v.as_array()).unwrap();
        assert!(agents.iter().any(|a| a.get("id").and_then(|v| v.as_str()) == Some("agy")));
        assert!(agents.iter().any(|a| a.get("id").and_then(|v| v.as_str()) == Some("cursor")));

        let agy_input = agents
            .iter()
            .find(|a| a.get("id").and_then(|v| v.as_str()) == Some("agy"))
            .and_then(|a| a.get("interactiveInput"))
            .expect("agy interactiveInput exported");
        assert_eq!(agy_input.get("busyQueue").and_then(|v| v.as_str()), Some("enter"));
        assert_eq!(agy_input.get("busySteer").and_then(|v| v.as_str()), Some("alt+m"));

        let codex_input = agents
            .iter()
            .find(|a| a.get("id").and_then(|v| v.as_str()) == Some("codex"))
            .and_then(|a| a.get("interactiveInput"))
            .expect("codex interactiveInput exported");
        assert_eq!(codex_input.get("busyQueue").and_then(|v| v.as_str()), Some("tab"));
        assert_eq!(codex_input.get("busySteer").and_then(|v| v.as_str()), Some("enter"));

        let claude_input = agents
            .iter()
            .find(|a| a.get("id").and_then(|v| v.as_str()) == Some("claude"))
            .and_then(|a| a.get("interactiveInput"))
            .expect("claude interactiveInput exported");
        assert_eq!(claude_input.get("busyQueue").and_then(|v| v.as_str()), Some("enter"));
        assert_eq!(claude_input.get("busySteer").and_then(|v| v.as_str()), Some("none"));

        let raw = CString::new("google-antigravity").unwrap();
        let canon_ptr = adeck_agent_core_canonical_desktop_id(raw.as_ptr());
        let canon = CStr::from_ptr(canon_ptr).to_str().unwrap().to_string();
        adeck_agent_core_string_free(canon_ptr);
        assert_eq!(canon, "agy");

        let cursor_id = CString::new("cursor").unwrap();
        let dec = adeck_stream_decoder_new(cursor_id.as_ptr());
        assert!(!dec.is_null());
        for line in include_str!("fixtures/cursor_stream.ndjson").lines() {
            let c_line = CString::new(line).unwrap();
            let ev_ptr = adeck_stream_decoder_push_line_json(dec, c_line.as_ptr());
            assert!(!ev_ptr.is_null());
            adeck_agent_core_string_free(ev_ptr);
        }
        let empty = CString::new("").unwrap();
        let fin_ptr = adeck_stream_decoder_finish_json(dec, empty.as_ptr());
        let fin_str = CStr::from_ptr(fin_ptr).to_str().unwrap().to_string();
        adeck_agent_core_string_free(fin_ptr);
        adeck_stream_decoder_free(dec);

        let fin: StreamFinishResult = serde_json::from_str(&fin_str).unwrap();
        assert_eq!(fin.reply, "OK");
        assert!(fin.usage.as_ref().is_some_and(TokenUsage::has_data));
    }
}
