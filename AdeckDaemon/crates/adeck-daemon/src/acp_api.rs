use std::collections::{BTreeMap, HashSet};

use adeck_daemon_core::{
    AcpAgentConfig, AcpAgentSummary, DriverProtocol, resolve_command_binary,
};
use axum::extract::{Path, State};
use axum::routing::{delete, get};
use axum::{Json, Router};
use chrono::Utc;
use serde::Deserialize;

use crate::api::ApiError;
use crate::state::AppContext;

type ApiResult<T> = Result<Json<T>, ApiError>;

pub fn router() -> Router<AppContext> {
    Router::new()
        .route("/v1/acp/agents", get(list_acp_agents).post(upsert_acp_agent))
        .route("/v1/acp/agents/{id}", delete(delete_acp_agent))
}

/// Return all locally installed executor IDs: built-in manifest adapters
/// (primary native drivers + built-in ACP adapters) plus enabled & installed
/// custom SQLite-registered ACP agents.
pub fn discover_all_local_executors(ctx: &AppContext) -> Vec<String> {
    let mut out = ctx.broker.adapters().discover_local_installed();
    let mut seen: HashSet<String> = out.iter().cloned().collect();
    if let Ok(customs) = ctx.store.list_acp_agents() {
        for cfg in customs {
            if cfg.enabled
                && resolve_command_binary(&cfg.command).is_some()
                && seen.insert(cfg.id.clone())
            {
                out.push(cfg.id);
            }
        }
    }
    out
}

fn summarize_builtin_acp_agents(ctx: &AppContext) -> Vec<AcpAgentSummary> {
    ctx.broker
        .adapters()
        .all()
        .iter()
        .filter(|a| a.protocol == DriverProtocol::Acp)
        .map(|a| {
            let resolved = a
                .binaries
                .iter()
                .find_map(|b| resolve_command_binary(b))
                .map(|p| p.to_string_lossy().to_string());
            let args = if !a.coordinator_args.is_empty() {
                a.coordinator_args.clone()
            } else {
                a.headless_args.clone()
            };
            AcpAgentSummary {
                id: a.id.clone(),
                display_name: a.display_name.clone(),
                source: "builtin".to_string(),
                command: a.binaries.first().cloned().unwrap_or_default(),
                args,
                env: BTreeMap::new(),
                runtime_home_env: (!a.runtime_home_env.is_empty())
                    .then(|| a.runtime_home_env.clone()),
                enabled: true,
                installed: resolved.is_some(),
                resolved_binary: resolved,
            }
        })
        .collect()
}

fn summarize_custom_acp_agent(cfg: &AcpAgentConfig) -> AcpAgentSummary {
    let resolved = resolve_command_binary(&cfg.command).map(|p| p.to_string_lossy().to_string());
    AcpAgentSummary {
        id: cfg.id.clone(),
        display_name: cfg.display_name.clone(),
        source: "custom".to_string(),
        command: cfg.command.clone(),
        args: cfg.args.clone(),
        env: cfg.env.clone(),
        runtime_home_env: cfg.runtime_home_env.clone(),
        enabled: cfg.enabled,
        installed: resolved.is_some(),
        resolved_binary: resolved,
    }
}

async fn list_acp_agents(State(ctx): State<AppContext>) -> ApiResult<serde_json::Value> {
    let mut agents = summarize_builtin_acp_agents(&ctx);
    let custom_cfgs = ctx.store.list_acp_agents().map_err(ApiError::internal)?;
    for cfg in custom_cfgs {
        agents.push(summarize_custom_acp_agent(&cfg));
    }
    Ok(Json(serde_json::json!({
        "ok": true,
        "agents": agents,
    })))
}

#[derive(Debug, Deserialize)]
struct UpsertAcpAgentBody {
    id: String,
    #[serde(default)]
    display_name: String,
    command: String,
    #[serde(default)]
    args: Vec<String>,
    #[serde(default)]
    env: BTreeMap<String, String>,
    #[serde(default)]
    runtime_home_env: Option<String>,
    #[serde(default = "default_true")]
    enabled: bool,
}

fn default_true() -> bool {
    true
}

async fn upsert_acp_agent(
    State(ctx): State<AppContext>,
    Json(body): Json<UpsertAcpAgentBody>,
) -> ApiResult<serde_json::Value> {
    let trimmed_id = body.id.trim().to_ascii_lowercase();
    let bare_id = trimmed_id
        .strip_prefix("acp:")
        .unwrap_or(&trimmed_id)
        .trim();

    // Prevent custom ACP entries from shadowing built-in native CLI drivers.
    if let Some(builtin) = ctx.broker.adapters().get(bare_id)
        && builtin.protocol != DriverProtocol::Acp
    {
        return Err(ApiError::bad_request(format!(
            "cannot register custom ACP agent with built-in native CLI id '{}'; choose a distinct id (e.g. '{}-acp')",
            builtin.id, builtin.id
        )));
    }

    let now = Utc::now();
    let saved = ctx
        .store
        .upsert_acp_agent(&AcpAgentConfig {
            id: body.id,
            display_name: body.display_name,
            command: body.command,
            args: body.args,
            env: body.env,
            runtime_home_env: body.runtime_home_env,
            enabled: body.enabled,
            created_at: now,
            updated_at: now,
        })
        .map_err(|e| ApiError::bad_request(e.to_string()))?;

    let summary = summarize_custom_acp_agent(&saved);
    Ok(Json(serde_json::json!({
        "ok": true,
        "agent": summary,
    })))
}

async fn delete_acp_agent(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let deleted = ctx
        .store
        .delete_acp_agent(&id)
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({
        "ok": true,
        "deleted": deleted,
    })))
}

#[cfg(test)]
mod tests {
    use adeck_daemon_core::EngineConfig;
    use tokio::net::TcpListener;
    use uuid::Uuid;

    use super::*;
    use crate::api::build_router;

    #[tokio::test]
    async fn acp_agents_http_crud_lists_builtins_blocks_native_shadowing_and_persists_custom() {
        let tmp = std::env::temp_dir().join(format!("adeck-acp-api-{}", Uuid::new_v4().simple()));
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        let ctx = AppContext::initialize(cfg).unwrap();
        let app = build_router(ctx.clone());

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        let client = reqwest::Client::new();
        let base = format!("http://{addr}");

        // 1. GET lists built-in supplemental ACP agents (copilot, goose, kimi, kiro, qwen)
        let list_json: serde_json::Value = client
            .get(format!("{base}/v1/acp/agents"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let ids: Vec<&str> = list_json["agents"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|a| a["id"].as_str())
            .collect();
        for expected in ["copilot", "goose", "kimi", "kiro", "qwen"] {
            assert!(
                ids.contains(&expected),
                "missing built-in ACP agent {expected}: {ids:?}"
            );
        }

        // 2. POST rejecting native driver shadowing ("claude")
        let shadow_resp = client
            .post(format!("{base}/v1/acp/agents"))
            .json(&serde_json::json!({
                "id": "claude",
                "display_name": "Shadow Claude",
                "command": "python3"
            }))
            .send()
            .await
            .unwrap();
        assert_eq!(shadow_resp.status(), reqwest::StatusCode::BAD_REQUEST);

        // 3. POST registers a custom ACP agent ("my-python-acp") using `python3`
        let create_resp = client
            .post(format!("{base}/v1/acp/agents"))
            .json(&serde_json::json!({
                "id": "my-python-acp",
                "display_name": "My Python ACP",
                "command": "python3",
                "args": ["-u", "agent.py"]
            }))
            .send()
            .await
            .unwrap();
        assert_eq!(create_resp.status(), reqwest::StatusCode::OK);
        let create_json: serde_json::Value = create_resp.json().await.unwrap();
        assert_eq!(create_json["agent"]["id"], "my-python-acp");
        assert_eq!(create_json["agent"]["source"], "custom");
        assert_eq!(create_json["agent"]["installed"], true);

        // Custom enabled+installed ACP agent appears in local executor discovery & /v1/health
        let discovered = discover_all_local_executors(&ctx);
        assert!(discovered.contains(&"my-python-acp".to_string()));
        let health: serde_json::Value = client
            .get(format!("{base}/v1/health"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let health_clis: Vec<&str> = health["local_clis"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|v| v.as_str())
            .collect();
        assert!(health_clis.contains(&"my-python-acp"));

        // 4. DELETE removes the custom ACP agent
        let del_json: serde_json::Value = client
            .delete(format!("{base}/v1/acp/agents/my-python-acp"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(del_json["deleted"], true);
        assert!(!discover_all_local_executors(&ctx).contains(&"my-python-acp".to_string()));

        server_task.abort();
        ctx.shutdown();
        let _ = std::fs::remove_dir_all(&tmp);
    }
}
