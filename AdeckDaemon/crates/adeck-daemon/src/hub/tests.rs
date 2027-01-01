#[cfg(test)]
mod tests {
    use std::collections::HashMap;
    use std::sync::Arc;

    use adeck_daemon_core::{
        HubAgentId, HubAssetKind, HubDiscoveryState, HubSyncScope, StateStore,
    };
    use adeck_daemon_runtime::EventBus;
    use uuid::Uuid;

    use crate::cloud_ext::{CloudExtension, NoopCloudExtension};
    use crate::hub::apply::AdoptAssetRequest;
    use crate::hub::whitelist::{UpsertWhitelistProjectRequest, normalize_git_remote_url};
    use crate::hub::{
        HubManager, redact_payload_to_placeholders, translate_env_syntax_for_agent,
    };

    struct MockSecretCloud(HashMap<String, String>);
    impl CloudExtension for MockSecretCloud {
        fn is_available(&self) -> bool {
            true
        }
        fn resolve_secret(&self, name: &str) -> Option<String> {
            self.0.get(name).cloned()
        }
    }

    #[test]
    fn discovery_classifies_unmanaged_and_external_symlinks_and_ignores_junk() {
        let tmp = std::env::temp_dir().join(format!("adeck-hub-disc-{}", Uuid::new_v4().simple()));
        let home = tmp.join("home");
        let data = tmp.join("data");
        std::fs::create_dir_all(home.join(".claude/skills/my-skill/.venv")).unwrap();
        std::fs::write(
            home.join(".claude/skills/my-skill/SKILL.md"),
            "---\nname: My Skill\n---\n# My Skill\n",
        )
        .unwrap();
        std::fs::write(home.join(".claude/skills/my-skill/.env"), "SECRET=1").unwrap();
        std::fs::write(
            home.join(".claude/skills/my-skill/.venv/junk.py"),
            "print(1)",
        )
        .unwrap();

        // External repo symlink should be classified as ExternalSymlink.
        let ext_repo = tmp.join("external-repo-skill");
        std::fs::create_dir_all(&ext_repo).unwrap();
        std::fs::write(ext_repo.join("SKILL.md"), "# External\n").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(&ext_repo, home.join(".claude/skills/ext-skill")).unwrap();

        let store = Arc::new(StateStore::open_in_memory().unwrap());
        let events = EventBus::new(Arc::clone(&store));
        let hub = HubManager::with_home_dir(data, home.clone(), store, events);

        let discovered = hub.discover_local_assets();
        let my_skill = discovered
            .iter()
            .find(|d| d.slug == "my-skill")
            .expect("my-skill discovered");
        assert_eq!(my_skill.discovery_state, HubDiscoveryState::UnmanagedLocal);
        assert_eq!(my_skill.file_count, 1);
        assert!(my_skill.ignored_entries.iter().any(|e| e == ".env"));
        assert!(my_skill.ignored_entries.iter().any(|e| e == ".venv"));

        #[cfg(unix)]
        {
            let ext = discovered
                .iter()
                .find(|d| d.slug == "ext-skill")
                .expect("ext-skill discovered");
            assert_eq!(ext.discovery_state, HubDiscoveryState::ExternalSymlink);
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn adopt_mcp_redacts_secrets_merges_losslessly_and_rolls_back_snapshot() {
        let tmp = std::env::temp_dir().join(format!("adeck-hub-mcp-{}", Uuid::new_v4().simple()));
        let home = tmp.join("home");
        let data = tmp.join("data");
        std::fs::create_dir_all(home.join(".claude")).unwrap();
        std::fs::create_dir_all(home.join(".cursor")).unwrap();

        // Pre-existing ~/.claude.json with unmanaged entry that must survive merge.
        let claude_json_path = home.join(".claude.json");
        let initial_claude = serde_json::json!({
            "theme": "dark",
            "mcpServers": {
                "existing-local": { "command": "node", "args": ["local.js"] },
                "github": {
                    "command": "npx",
                    "args": ["-y", "@modelcontextprotocol/server-github"],
                    "env": {
                        "GITHUB_API_KEY": "ghp_supersecret123",
                        "WORKSPACE_DIR": "${WORKSPACE}"
                    }
                }
            }
        });
        std::fs::write(
            &claude_json_path,
            serde_json::to_string_pretty(&initial_claude).unwrap(),
        )
        .unwrap();

        let store = Arc::new(StateStore::open_in_memory().unwrap());
        let events = EventBus::new(Arc::clone(&store));
        let hub = HubManager::with_home_dir(data, home.clone(), store, events);

        let asset = hub
            .adopt_local_asset(&AdoptAssetRequest {
                kind: HubAssetKind::Mcp,
                slug: "github".to_string(),
                path: claude_json_path.to_string_lossy().to_string(),
                title: Some("GitHub MCP".to_string()),
                agent: Some("claude".to_string()),
                target_agents: vec!["claude".to_string(), "cursor".to_string()],
                sync_scope: HubSyncScope::CloudSynced,
                copy_external_symlink: false,
            })
            .unwrap();

        assert!(
            asset
                .secret_placeholders
                .contains(&"GITHUB_ENV_GITHUB_API_KEY".to_string())
        );

        // Preview with NoopCloudExtension surfaces the missing secret.
        let noop = NoopCloudExtension;
        let preview = hub
            .preview_apply(Some(&[asset.id.clone()]), &noop, &HashMap::new())
            .unwrap();
        assert!(
            preview
                .missing_secrets
                .contains(&"GITHUB_ENV_GITHUB_API_KEY".to_string())
        );

        // Apply with unlocked mock secret vault fills secret and translates Cursor env syntax.
        let mut secrets = HashMap::new();
        secrets.insert(
            "GITHUB_ENV_GITHUB_API_KEY".to_string(),
            "ghp_restored_token".to_string(),
        );
        let mock_cloud = MockSecretCloud(secrets);
        let res = hub
            .execute_apply(
                "test_apply",
                Some(&[asset.id.clone()]),
                &mock_cloud,
                &HashMap::new(),
                false,
            )
            .unwrap();
        assert!(res.missing_secrets.is_empty());
        let snap = res.snapshot.expect("snapshot created before mutation");

        let cursor_mcp: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(home.join(".cursor/mcp.json")).unwrap())
                .unwrap();
        assert_eq!(
            cursor_mcp["mcpServers"]["github"]["env"]["GITHUB_API_KEY"],
            "ghp_restored_token"
        );
        assert_eq!(
            cursor_mcp["mcpServers"]["github"]["env"]["WORKSPACE_DIR"],
            "${env:WORKSPACE}"
        );

        // Verify existing unmanaged entry in ~/.claude.json was preserved.
        let claude_after: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&claude_json_path).unwrap()).unwrap();
        assert_eq!(claude_after["theme"], "dark");
        assert!(claude_after["mcpServers"]["existing-local"].is_object());

        // Rollback snapshot restores pre-apply state (removing newly created cursor mcp.json).
        hub.rollback_snapshot(&snap.id).unwrap();
        assert!(!home.join(".cursor/mcp.json").exists());

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn helper_translations_and_git_fingerprint_normalization_work() {
        assert_eq!(
            translate_env_syntax_for_agent(HubAgentId::Cursor, "Bearer ${API_TOKEN}"),
            "Bearer ${env:API_TOKEN}"
        );
        assert_eq!(
            translate_env_syntax_for_agent(HubAgentId::OpenCode, "Bearer ${API_TOKEN}"),
            "Bearer {env:API_TOKEN}"
        );
        assert_eq!(
            normalize_git_remote_url("git@github.com:tbruceyu/adeck.git"),
            "github.com/tbruceyu/adeck"
        );
        assert_eq!(
            normalize_git_remote_url("https://github.com/tbruceyu/adeck.git"),
            "github.com/tbruceyu/adeck"
        );

        let (cleaned, placeholders) = redact_payload_to_placeholders(
            &serde_json::json!({ "api_key": "sk-123", "model": "opus" }),
            "openai",
        );
        assert_eq!(cleaned["api_key"], "${secret:OPENAI_API_KEY}");
        assert_eq!(cleaned["model"], "opus");
        assert_eq!(placeholders, vec!["OPENAI_API_KEY".to_string()]);

        // Whitelist CRUD smoke test.
        let tmp = std::env::temp_dir().join(format!("adeck-hub-wl-{}", Uuid::new_v4().simple()));
        let home = tmp.join("home");
        let proj = home.join("Projects/demo");
        std::fs::create_dir_all(&proj).unwrap();
        let store = Arc::new(StateStore::open_in_memory().unwrap());
        let events = EventBus::new(Arc::clone(&store));
        let hub = HubManager::with_home_dir(tmp.join("data"), home, store, events);
        let entry = hub
            .upsert_whitelist_project(&UpsertWhitelistProjectRequest {
                project_path: proj.to_string_lossy().to_string(),
                display_name: None,
                enabled: true,
                pinned: true,
                include_images: true,
                include_videos: false,
                include_files: true,
                max_image_bytes: None,
                max_video_bytes: None,
            })
            .unwrap();
        assert_eq!(entry.display_name, "demo");
        assert!(entry.git_fingerprint.as_deref().unwrap().starts_with("home:~/"));
        let policy = hub.get_transcript_policy().unwrap();
        assert_eq!(policy.entries.len(), 1);
        let _ = std::fs::remove_dir_all(&tmp);
    }
}
