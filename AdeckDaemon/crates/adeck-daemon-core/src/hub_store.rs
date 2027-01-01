use anyhow::Result;
use chrono::{DateTime, Utc};
use rusqlite::{OptionalExtension, params};

use crate::hub_models::*;
use crate::store::StateStore;

fn parse_dt(raw: &str) -> DateTime<Utc> {
    DateTime::parse_from_rfc3339(raw)
        .map(|d| d.with_timezone(&Utc))
        .unwrap_or_else(|_| Utc::now())
}

impl StateStore {
    pub fn upsert_hub_asset(&self, asset: &HubAssetRecord) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        let target_agents_json = serde_json::to_string(&asset.target_agents)?;
        let payload_json = serde_json::to_string(&asset.payload)?;
        let placeholders_json = serde_json::to_string(&asset.secret_placeholders)?;
        let discovery_str = serde_json::to_string(&asset.discovery_state)?
            .trim_matches('"')
            .to_string();
        conn.execute(
            "INSERT INTO hub_assets (
                id, kind, slug, title, description, target_agents_json,
                local_enabled, sync_scope, discovery_state, source_path,
                content_sha256, base_revision, base_sha256, payload_json,
                secret_placeholders_json, created_at, updated_at, deleted_at
            ) VALUES (
                ?1, ?2, ?3, ?4, ?5, ?6,
                ?7, ?8, ?9, ?10,
                ?11, ?12, ?13, ?14,
                ?15, ?16, ?17, ?18
            )
            ON CONFLICT(id) DO UPDATE SET
                kind = excluded.kind,
                slug = excluded.slug,
                title = excluded.title,
                description = excluded.description,
                target_agents_json = excluded.target_agents_json,
                local_enabled = excluded.local_enabled,
                sync_scope = excluded.sync_scope,
                discovery_state = excluded.discovery_state,
                source_path = excluded.source_path,
                content_sha256 = excluded.content_sha256,
                base_revision = excluded.base_revision,
                base_sha256 = excluded.base_sha256,
                payload_json = excluded.payload_json,
                secret_placeholders_json = excluded.secret_placeholders_json,
                updated_at = excluded.updated_at,
                deleted_at = excluded.deleted_at",
            params![
                asset.id,
                asset.kind.as_str(),
                asset.slug,
                asset.title,
                asset.description,
                target_agents_json,
                asset.local_enabled as i32,
                asset.sync_scope.as_str(),
                discovery_str,
                asset.source_path,
                asset.content_sha256,
                asset.base_revision,
                asset.base_sha256,
                payload_json,
                placeholders_json,
                asset.created_at.to_rfc3339(),
                asset.updated_at.to_rfc3339(),
                asset.deleted_at.map(|d| d.to_rfc3339()),
            ],
        )?;
        Ok(())
    }

    pub fn get_hub_asset(&self, id: &str) -> Result<Option<HubAssetRecord>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id, kind, slug, title, description, target_agents_json,
                    local_enabled, sync_scope, discovery_state, source_path,
                    content_sha256, base_revision, base_sha256, payload_json,
                    secret_placeholders_json, created_at, updated_at, deleted_at
             FROM hub_assets WHERE id = ?1",
        )?;
        let row = stmt.query_row(params![id], row_to_hub_asset).optional()?;
        Ok(row)
    }

    pub fn get_hub_asset_by_kind_slug(
        &self,
        kind: HubAssetKind,
        slug: &str,
    ) -> Result<Option<HubAssetRecord>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id, kind, slug, title, description, target_agents_json,
                    local_enabled, sync_scope, discovery_state, source_path,
                    content_sha256, base_revision, base_sha256, payload_json,
                    secret_placeholders_json, created_at, updated_at, deleted_at
             FROM hub_assets WHERE kind = ?1 AND slug = ?2 LIMIT 1",
        )?;
        let row = stmt
            .query_row(params![kind.as_str(), slug], row_to_hub_asset)
            .optional()?;
        Ok(row)
    }

    pub fn list_hub_assets(
        &self,
        kind: Option<HubAssetKind>,
        include_deleted: bool,
    ) -> Result<Vec<HubAssetRecord>> {
        let conn = self.conn.lock().unwrap();
        let deleted_clause = if include_deleted {
            ""
        } else {
            " AND deleted_at IS NULL"
        };
        let mut out = Vec::new();
        if let Some(k) = kind {
            let sql = format!(
                "SELECT id, kind, slug, title, description, target_agents_json,
                        local_enabled, sync_scope, discovery_state, source_path,
                        content_sha256, base_revision, base_sha256, payload_json,
                        secret_placeholders_json, created_at, updated_at, deleted_at
                 FROM hub_assets WHERE kind = ?1{deleted_clause}
                 ORDER BY title ASC, slug ASC"
            );
            let mut stmt = conn.prepare(&sql)?;
            let rows = stmt.query_map(params![k.as_str()], row_to_hub_asset)?;
            for r in rows {
                out.push(r?);
            }
        } else {
            let sql = format!(
                "SELECT id, kind, slug, title, description, target_agents_json,
                        local_enabled, sync_scope, discovery_state, source_path,
                        content_sha256, base_revision, base_sha256, payload_json,
                        secret_placeholders_json, created_at, updated_at, deleted_at
                 FROM hub_assets WHERE 1=1{deleted_clause}
                 ORDER BY kind ASC, title ASC, slug ASC"
            );
            let mut stmt = conn.prepare(&sql)?;
            let rows = stmt.query_map([], row_to_hub_asset)?;
            for r in rows {
                out.push(r?);
            }
        }
        Ok(out)
    }

    pub fn soft_delete_hub_asset(&self, id: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let now = Utc::now().to_rfc3339();
        let changed = conn.execute(
            "UPDATE hub_assets SET deleted_at = ?1, updated_at = ?1 WHERE id = ?2 AND deleted_at IS NULL",
            params![now, id],
        )?;
        Ok(changed > 0)
    }

    pub fn insert_hub_snapshot(&self, snap: &HubSnapshotRecord) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        let files_json = serde_json::to_string(&snap.files)?;
        conn.execute(
            "INSERT OR REPLACE INTO hub_snapshots (
                id, reason, created_at, file_count, total_bytes, files_json
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                snap.id,
                snap.reason,
                snap.created_at.to_rfc3339(),
                snap.file_count as i64,
                snap.total_bytes as i64,
                files_json,
            ],
        )?;
        Ok(())
    }

    pub fn list_hub_snapshots(&self, limit: usize) -> Result<Vec<HubSnapshotRecord>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id, reason, created_at, file_count, total_bytes, files_json
             FROM hub_snapshots ORDER BY created_at DESC LIMIT ?1",
        )?;
        let rows = stmt.query_map(params![limit as i64], row_to_hub_snapshot)?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn get_hub_snapshot(&self, id: &str) -> Result<Option<HubSnapshotRecord>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id, reason, created_at, file_count, total_bytes, files_json
             FROM hub_snapshots WHERE id = ?1",
        )?;
        Ok(stmt.query_row(params![id], row_to_hub_snapshot).optional()?)
    }

    pub fn delete_hub_snapshot_record(&self, id: &str) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute("DELETE FROM hub_snapshots WHERE id = ?1", params![id])?;
        Ok(())
    }

    pub fn upsert_hub_whitelist_entry(&self, entry: &HubTranscriptWhitelistEntry) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO hub_transcript_whitelist (
                id, project_path, canonical_key, git_fingerprint, display_name,
                enabled, pinned, include_images, include_videos, include_files,
                max_image_bytes, max_video_bytes, created_at, updated_at
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)
            ON CONFLICT(canonical_key) DO UPDATE SET
                project_path = excluded.project_path,
                git_fingerprint = excluded.git_fingerprint,
                display_name = excluded.display_name,
                enabled = excluded.enabled,
                pinned = excluded.pinned,
                include_images = excluded.include_images,
                include_videos = excluded.include_videos,
                include_files = excluded.include_files,
                max_image_bytes = excluded.max_image_bytes,
                max_video_bytes = excluded.max_video_bytes,
                updated_at = excluded.updated_at",
            params![
                entry.id,
                entry.project_path,
                entry.canonical_key,
                entry.git_fingerprint,
                entry.display_name,
                entry.enabled as i32,
                entry.pinned as i32,
                entry.include_images as i32,
                entry.include_videos as i32,
                entry.include_files as i32,
                entry.max_image_bytes as i64,
                entry.max_video_bytes as i64,
                entry.created_at.to_rfc3339(),
                entry.updated_at.to_rfc3339(),
            ],
        )?;
        Ok(())
    }

    pub fn list_hub_whitelist_entries(&self) -> Result<Vec<HubTranscriptWhitelistEntry>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id, project_path, canonical_key, git_fingerprint, display_name,
                    enabled, pinned, include_images, include_videos, include_files,
                    max_image_bytes, max_video_bytes, created_at, updated_at
             FROM hub_transcript_whitelist ORDER BY pinned DESC, display_name ASC",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok(HubTranscriptWhitelistEntry {
                id: row.get(0)?,
                project_path: row.get(1)?,
                canonical_key: row.get(2)?,
                git_fingerprint: row.get(3)?,
                display_name: row.get(4)?,
                enabled: row.get::<_, i32>(5)? != 0,
                pinned: row.get::<_, i32>(6)? != 0,
                include_images: row.get::<_, i32>(7)? != 0,
                include_videos: row.get::<_, i32>(8)? != 0,
                include_files: row.get::<_, i32>(9)? != 0,
                max_image_bytes: row.get::<_, i64>(10)?.max(0) as u64,
                max_video_bytes: row.get::<_, i64>(11)?.max(0) as u64,
                created_at: parse_dt(&row.get::<_, String>(12)?),
                updated_at: parse_dt(&row.get::<_, String>(13)?),
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn delete_hub_whitelist_entry(&self, id: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let changed = conn.execute(
            "DELETE FROM hub_transcript_whitelist WHERE id = ?1 OR canonical_key = ?1",
            params![id],
        )?;
        Ok(changed > 0)
    }

    pub fn load_hub_transcript_policy(&self) -> Result<HubTranscriptPolicy> {
        let entries = self.list_hub_whitelist_entries()?;
        let conn = self.conn.lock().unwrap();
        let raw: Option<String> = conn
            .query_row(
                "SELECT value FROM hub_settings WHERE key = 'transcript_policy'",
                [],
                |row| row.get(0),
            )
            .optional()?;
        drop(conn);
        let mut policy = raw
            .and_then(|s| serde_json::from_str::<HubTranscriptPolicy>(&s).ok())
            .unwrap_or_default();
        policy.entries = entries;
        Ok(policy)
    }

    pub fn save_hub_transcript_policy_meta(&self, policy: &HubTranscriptPolicy) -> Result<()> {
        let mut meta_only = policy.clone();
        meta_only.entries.clear();
        let json = serde_json::to_string(&meta_only)?;
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO hub_settings (key, value, updated_at) VALUES ('transcript_policy', ?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
            params![json, Utc::now().to_rfc3339()],
        )?;
        Ok(())
    }
}

fn row_to_hub_asset(row: &rusqlite::Row<'_>) -> rusqlite::Result<HubAssetRecord> {
    let kind_str: String = row.get(1)?;
    let target_agents_str: String = row.get(5)?;
    let sync_scope_str: String = row.get(7)?;
    let discovery_str: String = row.get(8)?;
    let payload_str: String = row.get(13)?;
    let placeholders_str: String = row.get(14)?;
    let deleted_raw: Option<String> = row.get(17)?;

    let discovery_state = match discovery_str.as_str() {
        "unmanaged_local" => HubDiscoveryState::UnmanagedLocal,
        "external_symlink" => HubDiscoveryState::ExternalSymlink,
        _ => HubDiscoveryState::Managed,
    };

    Ok(HubAssetRecord {
        id: row.get(0)?,
        kind: HubAssetKind::parse(&kind_str).unwrap_or(HubAssetKind::Rule),
        slug: row.get(2)?,
        title: row.get(3)?,
        description: row.get(4)?,
        target_agents: serde_json::from_str(&target_agents_str).unwrap_or_default(),
        local_enabled: row.get::<_, i32>(6)? != 0,
        sync_scope: HubSyncScope::parse(&sync_scope_str),
        discovery_state,
        source_path: row.get(9)?,
        content_sha256: row.get(10)?,
        base_revision: row.get(11)?,
        base_sha256: row.get(12)?,
        payload: serde_json::from_str(&payload_str).unwrap_or_else(|_| serde_json::json!({})),
        secret_placeholders: serde_json::from_str(&placeholders_str).unwrap_or_default(),
        created_at: parse_dt(&row.get::<_, String>(15)?),
        updated_at: parse_dt(&row.get::<_, String>(16)?),
        deleted_at: deleted_raw.as_deref().map(parse_dt),
    })
}

fn row_to_hub_snapshot(row: &rusqlite::Row<'_>) -> rusqlite::Result<HubSnapshotRecord> {
    let files_str: String = row.get(5)?;
    Ok(HubSnapshotRecord {
        id: row.get(0)?,
        reason: row.get(1)?,
        created_at: parse_dt(&row.get::<_, String>(2)?),
        file_count: row.get::<_, i64>(3)?.max(0) as usize,
        total_bytes: row.get::<_, i64>(4)?.max(0) as u64,
        files: serde_json::from_str(&files_str).unwrap_or_default(),
    })
}
