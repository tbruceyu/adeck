use std::collections::HashMap;

use adeck_daemon_core::{
    HubAgentId, HubAssetKind, HubAssetRecord, HubDiscoveryState, HubOverview, HubSyncScope,
    HubTranscriptPolicy,
};
use axum::extract::{Path, Query, State};
use axum::http::StatusCode;
use axum::routing::{delete, get, post, put};
use axum::{Json, Router};
use chrono::Utc;
use serde::Deserialize;
use uuid::Uuid;

use crate::hub::apply::AdoptAssetRequest;
use crate::hub::whitelist::UpsertWhitelistProjectRequest;
use crate::hub::{redact_payload_to_placeholders, sha256_json};
use crate::state::AppContext;

pub fn router() -> Router<AppContext> {
    Router::new()
        .route("/v1/hub/overview", get(hub_overview))
        .route("/v1/hub/agents/health", get(hub_agents_health))
        .route("/v1/hub/agents/{agent}/repair-hooks", post(hub_repair_hooks))
        .route("/v1/hub/discover", get(hub_discover))
        .route("/v1/hub/adopt", post(hub_adopt))
        .route("/v1/hub/assets", get(hub_list_assets).post(hub_upsert_asset))
        .route(
            "/v1/hub/assets/{id}",
            put(hub_update_asset).delete(hub_delete_asset),
        )
        .route("/v1/hub/apply/preview", post(hub_apply_preview))
        .route("/v1/hub/apply", post(hub_apply_execute))
        .route("/v1/hub/snapshots", get(hub_list_snapshots))
        .route(
            "/v1/hub/snapshots/{id}/rollback",
            post(hub_rollback_snapshot),
        )
        .route("/v1/hub/whitelist", get(hub_get_whitelist))
        .route("/v1/hub/whitelist/policy", put(hub_update_whitelist_policy))
        .route("/v1/hub/whitelist/projects", post(hub_add_whitelist_project))
        .route(
            "/v1/hub/whitelist/projects/{id}",
            delete(hub_delete_whitelist_project),
        )
        .route("/v1/hub/restore/preview", post(hub_apply_preview))
        .route("/v1/hub/restore/apply", post(hub_restore_execute))
}

fn err_response(status: StatusCode, msg: impl ToString) -> (StatusCode, Json<serde_json::Value>) {
    (
        status,
        Json(serde_json::json!({ "ok": false, "error": msg.to_string() })),
    )
}

async fn hub_overview(
    State(ctx): State<AppContext>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let hub = ctx.hub.clone();
    let health = tokio::task::spawn_blocking(move || hub.check_agents_health())
        .await
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    let assets = ctx
        .store
        .list_hub_assets(None, false)
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    let snapshots = ctx
        .store
        .list_hub_snapshots(50)
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    let whitelist = ctx
        .store
        .list_hub_whitelist_entries()
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;

    let overview = HubOverview {
        installed_agent_count: health.iter().filter(|h| h.installed).count(),
        total_agent_count: health.len(),
        healthy_hooks_count: health
            .iter()
            .filter(|h| h.hooks_status == adeck_daemon_core::HubHooksStatus::Ok)
            .count(),
        managed_asset_count: assets.len(),
        cloud_synced_asset_count: assets
            .iter()
            .filter(|a| a.sync_scope == HubSyncScope::CloudSynced)
            .count(),
        snapshot_count: snapshots.len(),
        whitelisted_project_count: whitelist.iter().filter(|w| w.enabled).count(),
        cloud_capabilities: ctx.cloud.capabilities(),
    };
    Ok(Json(serde_json::json!({ "ok": true, "overview": overview })))
}

async fn hub_agents_health(
    State(ctx): State<AppContext>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let hub = ctx.hub.clone();
    let agents = tokio::task::spawn_blocking(move || hub.check_agents_health())
        .await
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    Ok(Json(serde_json::json!({ "ok": true, "agents": agents })))
}

async fn hub_repair_hooks(
    State(ctx): State<AppContext>,
    Path(agent): Path<String>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let Some(agent_id) = HubAgentId::parse(&agent) else {
        return Err(err_response(
            StatusCode::BAD_REQUEST,
            format!("unknown agent: {agent}"),
        ));
    };
    let hub = ctx.hub.clone();
    let report = tokio::task::spawn_blocking(move || hub.repair_agent_hooks(agent_id))
        .await
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    Ok(Json(serde_json::json!({ "ok": true, "agent": report })))
}

async fn hub_discover(
    State(ctx): State<AppContext>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let hub = ctx.hub.clone();
    let discovered = tokio::task::spawn_blocking(move || hub.discover_local_assets())
        .await
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    Ok(Json(
        serde_json::json!({ "ok": true, "discovered": discovered }),
    ))
}

async fn hub_adopt(
    State(ctx): State<AppContext>,
    Json(body): Json<AdoptAssetRequest>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let hub = ctx.hub.clone();
    let asset = tokio::task::spawn_blocking(move || hub.adopt_local_asset(&body))
        .await
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?
        .map_err(|e| err_response(StatusCode::BAD_REQUEST, e))?;
    if asset.sync_scope == HubSyncScope::CloudSynced {
        ctx.cloud.trigger_background_sync();
    }
    Ok(Json(serde_json::json!({ "ok": true, "asset": asset })))
}

#[derive(Deserialize)]
struct ListAssetsQuery {
    kind: Option<String>,
    #[serde(default)]
    include_deleted: bool,
}

async fn hub_list_assets(
    State(ctx): State<AppContext>,
    Query(q): Query<ListAssetsQuery>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let kind = q.kind.as_deref().and_then(HubAssetKind::parse);
    let assets = ctx
        .store
        .list_hub_assets(kind, q.include_deleted)
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    Ok(Json(serde_json::json!({ "ok": true, "assets": assets })))
}

#[derive(Deserialize)]
struct UpsertHubAssetBody {
    #[serde(default)]
    id: Option<String>,
    kind: HubAssetKind,
    slug: String,
    title: String,
    #[serde(default)]
    description: String,
    #[serde(default)]
    target_agents: Vec<String>,
    #[serde(default = "default_true")]
    local_enabled: bool,
    #[serde(default)]
    sync_scope: HubSyncScope,
    #[serde(default)]
    payload: serde_json::Value,
}

fn default_true() -> bool {
    true
}

async fn hub_upsert_asset(
    State(ctx): State<AppContext>,
    Json(body): Json<UpsertHubAssetBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    save_hub_asset_inner(&ctx, body.id.clone(), body).await
}

async fn hub_update_asset(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
    Json(body): Json<UpsertHubAssetBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    save_hub_asset_inner(&ctx, Some(id), body).await
}

async fn save_hub_asset_inner(
    ctx: &AppContext,
    id: Option<String>,
    body: UpsertHubAssetBody,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let existing = match id.as_deref() {
        Some(eid) => ctx
            .store
            .get_hub_asset(eid)
            .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?,
        None => ctx
            .store
            .get_hub_asset_by_kind_slug(body.kind, &body.slug)
            .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?,
    };
    let (cleaned_payload, placeholders) = redact_payload_to_placeholders(&body.payload, &body.slug);
    let content_sha256 = sha256_json(&cleaned_payload);
    let now = Utc::now();
    let record = HubAssetRecord {
        id: id
            .or_else(|| existing.as_ref().map(|e| e.id.clone()))
            .unwrap_or_else(|| format!("hub-{}-{}", body.kind.as_str(), Uuid::new_v4().simple())),
        kind: body.kind,
        slug: body.slug,
        title: body.title,
        description: body.description,
        target_agents: body.target_agents,
        local_enabled: body.local_enabled,
        sync_scope: body.sync_scope,
        discovery_state: existing
            .as_ref()
            .map(|e| e.discovery_state)
            .unwrap_or(HubDiscoveryState::Managed),
        source_path: existing.as_ref().and_then(|e| e.source_path.clone()),
        content_sha256,
        base_revision: existing.as_ref().map(|e| e.base_revision).unwrap_or(0),
        base_sha256: existing.as_ref().and_then(|e| e.base_sha256.clone()),
        payload: cleaned_payload,
        secret_placeholders: placeholders,
        created_at: existing.as_ref().map(|e| e.created_at).unwrap_or(now),
        updated_at: now,
        deleted_at: None,
    };
    ctx.store
        .upsert_hub_asset(&record)
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    if record.sync_scope == HubSyncScope::CloudSynced {
        ctx.cloud.trigger_background_sync();
    }
    Ok(Json(serde_json::json!({ "ok": true, "asset": record })))
}

async fn hub_delete_asset(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let deleted = ctx
        .store
        .soft_delete_hub_asset(&id)
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    if !deleted {
        return Err(err_response(StatusCode::NOT_FOUND, "hub asset not found"));
    }
    ctx.cloud.trigger_background_sync();
    Ok(Json(serde_json::json!({ "ok": true, "deleted": true })))
}

#[derive(Deserialize, Default)]
struct ApplyBody {
    #[serde(default)]
    asset_ids: Option<Vec<String>>,
    #[serde(default)]
    reason: Option<String>,
    #[serde(default)]
    secret_overrides: HashMap<String, String>,
    #[serde(default)]
    repair_hooks: bool,
}

async fn hub_apply_preview(
    State(ctx): State<AppContext>,
    Json(body): Json<ApplyBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let hub = ctx.hub.clone();
    let cloud = ctx.cloud.clone();
    let plan = tokio::task::spawn_blocking(move || {
        hub.preview_apply(
            body.asset_ids.as_deref(),
            cloud.as_ref(),
            &body.secret_overrides,
        )
    })
    .await
    .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?
    .map_err(|e| err_response(StatusCode::BAD_REQUEST, e))?;
    Ok(Json(serde_json::json!({ "ok": true, "plan": plan })))
}

async fn hub_apply_execute(
    State(ctx): State<AppContext>,
    Json(body): Json<ApplyBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let hub = ctx.hub.clone();
    let cloud = ctx.cloud.clone();
    let reason = body.reason.unwrap_or_else(|| "hub_apply".to_string());
    let res = tokio::task::spawn_blocking(move || {
        hub.execute_apply(
            &reason,
            body.asset_ids.as_deref(),
            cloud.as_ref(),
            &body.secret_overrides,
            body.repair_hooks,
        )
    })
    .await
    .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?
    .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    Ok(Json(serde_json::json!({ "ok": true, "result": res })))
}

async fn hub_restore_execute(
    State(ctx): State<AppContext>,
    Json(body): Json<ApplyBody>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let hub = ctx.hub.clone();
    let cloud = ctx.cloud.clone();
    let reason = body.reason.unwrap_or_else(|| "guided_restore".to_string());
    let res = tokio::task::spawn_blocking(move || {
        hub.execute_apply(
            &reason,
            body.asset_ids.as_deref(),
            cloud.as_ref(),
            &body.secret_overrides,
            true,
        )
    })
    .await
    .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?
    .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    Ok(Json(serde_json::json!({ "ok": true, "result": res })))
}

async fn hub_list_snapshots(
    State(ctx): State<AppContext>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let snapshots = ctx
        .store
        .list_hub_snapshots(50)
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    Ok(Json(serde_json::json!({ "ok": true, "snapshots": snapshots })))
}

async fn hub_rollback_snapshot(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let hub = ctx.hub.clone();
    let snap = tokio::task::spawn_blocking(move || hub.rollback_snapshot(&id))
        .await
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?
        .map_err(|e| err_response(StatusCode::BAD_REQUEST, e))?;
    Ok(Json(serde_json::json!({ "ok": true, "snapshot": snap })))
}

async fn hub_get_whitelist(
    State(ctx): State<AppContext>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let policy = ctx
        .hub
        .get_transcript_policy()
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    Ok(Json(serde_json::json!({ "ok": true, "policy": policy })))
}

async fn hub_update_whitelist_policy(
    State(ctx): State<AppContext>,
    Json(policy): Json<HubTranscriptPolicy>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let updated = ctx
        .hub
        .update_transcript_policy(policy)
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    Ok(Json(serde_json::json!({ "ok": true, "policy": updated })))
}

async fn hub_add_whitelist_project(
    State(ctx): State<AppContext>,
    Json(body): Json<UpsertWhitelistProjectRequest>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let hub = ctx.hub.clone();
    let entry = tokio::task::spawn_blocking(move || hub.upsert_whitelist_project(&body))
        .await
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?
        .map_err(|e| err_response(StatusCode::BAD_REQUEST, e))?;
    Ok(Json(serde_json::json!({ "ok": true, "entry": entry })))
}

async fn hub_delete_whitelist_project(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> Result<Json<serde_json::Value>, (StatusCode, Json<serde_json::Value>)> {
    let deleted = ctx
        .hub
        .remove_whitelist_project(&id)
        .map_err(|e| err_response(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    if !deleted {
        return Err(err_response(
            StatusCode::NOT_FOUND,
            "whitelist project not found",
        ));
    }
    Ok(Json(serde_json::json!({ "ok": true, "deleted": true })))
}
