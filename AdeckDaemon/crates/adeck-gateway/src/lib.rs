//! Pure event-driven Tokio + Axum async WebSocket gateway for Adeck.
//!
//! Control plane (`/api/ws/{role}`) handles auth, host key-possession proofs,
//! presence/snapshots, WebRTC P2P signaling, and splice ticket issuance.
//! Data plane (`/api/ws/relay/{conn_id}`) runs Orca-aligned opaque E2EE splices.

pub mod auth;
pub mod hub;
pub mod internal;
pub mod splice;
pub mod standalone;
pub mod standalone_api;
pub mod ws;

use std::sync::Arc;

use axum::Router;
use axum::routing::{delete, get, patch, post, put};

use crate::auth::ControlPlane;
use crate::hub::RelayHub;
use crate::splice::SpliceRegistry;

#[derive(Clone)]
pub struct GatewayState {
    pub hub: Arc<RelayHub>,
    pub splices: Arc<SpliceRegistry>,
    pub control: ControlPlane,
    pub internal_secret: String,
    pub ice_servers: Vec<String>,
}

pub fn build_router(state: GatewayState) -> Router {
    let is_standalone = state.control.is_standalone();
    let mut router = Router::new()
        .route("/health", get(internal::health))
        .route("/api/ws/relay/{conn_id}", get(splice::splice_ws_upgrade_handler))
        .route("/api/ws/{role}", get(ws::ws_upgrade_handler));

    if is_standalone {
        router = router
            .route("/api/health", get(standalone_api::api_health))
            .route("/api/auth/providers", get(standalone_api::auth_providers))
            .route("/api/auth/register", post(standalone_api::auth_register))
            .route("/api/auth/login", post(standalone_api::auth_login))
            .route("/api/auth/logout", post(standalone_api::auth_logout))
            .route("/api/auth/account", delete(standalone_api::auth_delete_account))
            .route("/api/auth/me", get(standalone_api::auth_me))
            .route("/api/auth/identities", get(standalone_api::auth_identities))
            .route(
                "/api/auth/username-availability",
                get(standalone_api::auth_username_availability),
            )
            .route(
                "/api/auth/credentials",
                put(standalone_api::auth_update_credentials),
            )
            .route("/api/auth/sessions", get(standalone_api::auth_sessions))
            .route(
                "/api/auth/sessions/current",
                patch(standalone_api::auth_update_current_session),
            )
            .route(
                "/api/auth/sessions/{session_id}",
                delete(standalone_api::auth_revoke_session),
            )
            .route("/api/devices/register", post(standalone_api::register_device))
            .route("/api/devices", get(standalone_api::list_devices))
            .route(
                "/api/devices/{device_id}",
                patch(standalone_api::update_device).delete(standalone_api::delete_device),
            )
            .route(
                "/api/devices/{device_id}/terminals",
                get(standalone_api::device_terminals).post(standalone_api::create_terminal),
            )
            .route(
                "/api/devices/{device_id}/terminals/{terminal_id}",
                delete(standalone_api::close_terminal),
            )
            .route(
                "/api/devices/{device_id}/directories",
                post(standalone_api::directories),
            )
            .route(
                "/api/devices/{device_id}/files/list",
                post(standalone_api::list_files),
            )
            .route(
                "/api/devices/{device_id}/files/stat",
                post(standalone_api::stat_file),
            )
            .route(
                "/api/devices/{device_id}/files/chunk",
                post(standalone_api::read_file_chunk),
            )
            .route(
                "/api/devices/{device_id}/agent-sessions",
                post(standalone_api::agent_sessions),
            )
            .route(
                "/api/devices/{device_id}/agent-detail",
                post(standalone_api::agent_detail),
            )
            .route(
                "/api/devices/{device_id}/agent-actions",
                post(standalone_api::agent_actions),
            );
    } else {
        router = router
            .route("/internal/devices/status-batch", post(internal::status_batch))
            .route(
                "/internal/devices/{device_id}/terminals",
                get(internal::device_terminals),
            )
            .route("/internal/devices/{device_id}/rpc", post(internal::host_rpc))
            .route(
                "/internal/publish/device-updated",
                post(internal::publish_device_updated),
            )
            .route(
                "/internal/publish/bot-event",
                post(internal::publish_bot_event),
            )
            .route(
                "/internal/publish/bot-host",
                post(internal::send_bot_host),
            )
            .route("/internal/revoke-session", post(internal::revoke_session));
    }

    router.with_state(state)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::auth::UpstreamClient;
    use crate::standalone::StandaloneStore;
    use adeck_protocol::e2ee::{
        ClientE2eeV2Session, ClientReadyVerdict, E2eeKeypair, E2eeV2Context, E2eeV2Hello,
        E2eeV2Ready, HostChallengeMessage, HostE2eeV2Session, solve_host_challenge,
    };
    use axum::Json;
    use futures_util::{SinkExt, StreamExt};
    use serde_json::{Value, json};
    use tokio::net::TcpListener;
    use tokio_tungstenite::connect_async;
    use tokio_tungstenite::tungstenite::Message as WsMsg;
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;
    use tokio_tungstenite::tungstenite::http::HeaderValue;

    async fn start_mock_upstream() -> String {
        let app = Router::new()
            .route(
                "/api/internal/gateway/auth",
                post(|Json(body): Json<Value>| async move {
                    let token = body.get("bearer").and_then(Value::as_str).unwrap_or("");
                    match token {
                        "host-tok" => Json(json!({
                            "data": {"login_id": "login-host", "user_id": "alice", "platform": "linux"}
                        })),
                        "mob-tok" => Json(json!({
                            "data": {"login_id": "login-mob", "user_id": "alice", "platform": "ios"}
                        })),
                        "bob-tok" => Json(json!({
                            "data": {"login_id": "login-bob", "user_id": "bob", "platform": "web"}
                        })),
                        _ => Json(json!({"error": {"code": "unauthorized"}})),
                    }
                }),
            )
            .route(
                "/api/internal/gateway/device-ownership",
                post(|Json(body): Json<Value>| async move {
                    let owned = body.get("device_id").and_then(Value::as_str) == Some("dev-1");
                    Json(json!({"data": {"owned": owned}}))
                }),
            )
            .route(
                "/api/internal/gateway/user-devices",
                post(|| async move { Json(json!({"data": {"device_ids": ["dev-1"]}})) }),
            );
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });
        format!("http://{addr}")
    }

    async fn connect_ws(
        url: &str,
        token: Option<&str>,
    ) -> tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>
    {
        let mut req = url.into_client_request().unwrap();
        if let Some(tok) = token {
            req.headers_mut().insert(
                "Authorization",
                HeaderValue::from_str(&format!("Bearer {tok}")).unwrap(),
            );
        }
        connect_async(req).await.unwrap().0
    }

    async fn recv_json(
        ws: &mut tokio_tungstenite::WebSocketStream<
            tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
        >,
    ) -> Value {
        let txt = ws.next().await.unwrap().unwrap().into_text().unwrap();
        serde_json::from_str(&txt).unwrap()
    }

    #[tokio::test]
    async fn end_to_end_host_proof_opaque_e2ee_splice_rpc_and_revocation() {
        let upstream_url = start_mock_upstream().await;
        let state = GatewayState {
            hub: RelayHub::new(),
            splices: SpliceRegistry::new(),
            control: ControlPlane::Upstream(UpstreamClient::new(upstream_url, "gw-secret".into())),
            internal_secret: "gw-secret".into(),
            ice_servers: vec!["stun:stun.l.google.com:19302".into()],
        };
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let router = build_router(state);
        tokio::spawn(async move {
            let _ = axum::serve(listener, router).await;
        });

        let host_keys = E2eeKeypair::generate();
        let mut host_ws =
            connect_ws(&format!("ws://{addr}/api/ws/host"), Some("host-tok")).await;
        let mut mob_ws =
            connect_ws(&format!("ws://{addr}/api/ws/mobile"), Some("mob-tok")).await;

        // 1. Mobile watches devices; host connects with X25519 pubkey and completes proof challenge.
        mob_ws
            .send(WsMsg::Text(json!({"type": "watch_devices"}).to_string().into()))
            .await
            .unwrap();
        let snap = recv_json(&mut mob_ws).await;
        assert_eq!(snap["type"], "device_presence_snapshot");
        assert_eq!(snap["items"][0]["online"], false);

        host_ws
            .send(WsMsg::Text(
                json!({
                    "type": "hello",
                    "device_id": "dev-1",
                    "host_public_key_b64": host_keys.public_key_b64(),
                    "capabilities": ["adeck_daemon_v1", "device_p2p_v1", "e2ee_splice_v2", "e2ee_p2p_v2"],
                })
                .to_string()
                .into(),
            ))
            .await
            .unwrap();
        let challenge_val = recv_json(&mut host_ws).await;
        assert_eq!(challenge_val["type"], "host_challenge");
        let challenge: HostChallengeMessage = serde_json::from_value(challenge_val).unwrap();
        let ack = solve_host_challenge(&host_keys, &challenge).unwrap();
        host_ws
            .send(WsMsg::Text(serde_json::to_string(&ack).unwrap().into()))
            .await
            .unwrap();

        let welcome = recv_json(&mut host_ws).await;
        assert_eq!(welcome["type"], "welcome");
        assert_eq!(welcome["host_public_key_b64"], host_keys.public_key_b64());

        let presence = recv_json(&mut mob_ws).await;
        assert_eq!(presence["type"], "device_presence");
        assert_eq!(presence["online"], true);
        assert_eq!(presence["host_public_key_b64"], host_keys.public_key_b64());

        // 2. Connect device & verify plaintext control-socket `frame` is rejected.
        mob_ws
            .send(WsMsg::Text(
                json!({"type": "connect_device", "device_id": "dev-1", "mode": "relay"})
                    .to_string()
                    .into(),
            ))
            .await
            .unwrap();
        let connected = recv_json(&mut mob_ws).await;
        let attach = recv_json(&mut host_ws).await;
        assert_eq!(connected["type"], "device_connected");
        assert_eq!(connected["e2ee_required"], true);
        assert_eq!(connected["host_public_key_b64"], host_keys.public_key_b64());
        assert!(
            connected["host_capabilities"]
                .as_array()
                .unwrap()
                .iter()
                .any(|v| v.as_str() == Some("e2ee_p2p_v2"))
        );
        assert_eq!(attach["type"], "device_attach");
        let cid = connected["connection_id"].as_str().unwrap().to_string();

        // Plaintext `frame` on control WS must be rejected.
        mob_ws
            .send(WsMsg::Text(
                json!({"type": "frame", "connection_id": cid, "payload": {"type": "rpc_request"}})
                    .to_string()
                    .into(),
            ))
            .await
            .unwrap();
        let err_frame = recv_json(&mut mob_ws).await;
        assert_eq!(err_frame["type"], "error");
        assert_eq!(err_frame["code"], "plaintext_relay_disabled");

        // 3. Open dedicated Orca-style opaque splice with 0-RTT early e2ee_hello + early e2ee_ready!
        let ctx = E2eeV2Context::relay("dev-1", &cid);
        let mut client_e2ee =
            ClientE2eeV2Session::initiate(&host_keys.public_key_b64(), ctx.clone()).unwrap();
        let early_hello = serde_json::to_string(&client_e2ee.hello).unwrap();

        mob_ws
            .send(WsMsg::Text(
                json!({
                    "type": "relay",
                    "connection_id": cid,
                    "e2ee_hello": early_hello,
                })
                .to_string()
                .into(),
            ))
            .await
            .unwrap();

        let relay_ready = recv_json(&mut mob_ws).await;
        let relay_open = recv_json(&mut host_ws).await;
        assert_eq!(relay_ready["type"], "relay_ready");
        assert_eq!(relay_ready["e2ee_hello_forwarded"], true);
        assert_eq!(relay_open["type"], "relay_open");
        assert_eq!(relay_open["e2ee_hello"], early_hello);

        let relay_path = relay_ready["relay_path"].as_str().unwrap();
        let client_ticket = relay_ready["ticket"].as_str().unwrap().to_string();
        let host_ticket = relay_open["ticket"].as_str().unwrap().to_string();

        // Host computes e2ee_ready upfront from early e2ee_hello before attaching splice socket.
        let parsed_hello: E2eeV2Hello =
            serde_json::from_str(relay_open["e2ee_hello"].as_str().unwrap()).unwrap();
        let mut host_e2ee =
            HostE2eeV2Session::accept_hello(&parsed_hello, &host_keys, &ctx).unwrap();
        let early_ready = serde_json::to_string(&host_e2ee.ready).unwrap();

        let mut client_splice = connect_ws(&format!("ws://{addr}{relay_path}"), None).await;
        let mut host_splice = connect_ws(&format!("ws://{addr}{relay_path}"), None).await;

        client_splice
            .send(WsMsg::Text(
                json!({
                    "type": "splice_auth",
                    "v": 1,
                    "role": "client",
                    "ticket": client_ticket,
                })
                .to_string()
                .into(),
            ))
            .await
            .unwrap();
        host_splice
            .send(WsMsg::Text(
                json!({
                    "type": "splice_auth",
                    "v": 1,
                    "role": "host",
                    "ticket": host_ticket,
                    "e2ee_ready": early_ready,
                })
                .to_string()
                .into(),
            ))
            .await
            .unwrap();

        let client_sr = recv_json(&mut client_splice).await;
        let host_sr = recv_json(&mut host_splice).await;
        assert_eq!(client_sr["type"], "splice_ready");
        assert_eq!(client_sr["e2ee_ready_forwarded"], true);
        assert_eq!(host_sr["type"], "splice_ready");
        assert_eq!(host_sr["e2ee_hello_forwarded"], true);

        // Client immediately receives forwarded early e2ee_ready, verifies key, confirms counter 0.
        let ready_val = recv_json(&mut client_splice).await;
        let ready_msg: E2eeV2Ready = serde_json::from_value(ready_val).unwrap();
        assert_eq!(client_e2ee.accept_ready(&ready_msg), ClientReadyVerdict::Accepted);

        let confirm_ct = client_e2ee.seal_confirm_text().unwrap();
        client_splice.send(WsMsg::Text(confirm_ct.into())).await.unwrap();
        let host_got_confirm = host_splice.next().await.unwrap().unwrap().into_text().unwrap();
        let confirmed_ct = host_e2ee.verify_confirm_text(&host_got_confirm).unwrap();
        host_splice.send(WsMsg::Text(confirmed_ct.into())).await.unwrap();
        let client_got_confirmed = client_splice.next().await.unwrap().unwrap().into_text().unwrap();
        client_e2ee.verify_confirmed_text(&client_got_confirmed).unwrap();

        // Opaque encrypted text & binary frames pass through untouched.
        let secret_rpc = r#"{"type":"rpc_request","id":"r1","method":"host.status","params":{}}"#;
        let sealed_rpc = client_e2ee.seal_text(secret_rpc).unwrap();
        client_splice.send(WsMsg::Text(sealed_rpc.into())).await.unwrap();
        let rx_ct = host_splice.next().await.unwrap().unwrap().into_text().unwrap();
        assert_eq!(host_e2ee.open_text(&rx_ct).unwrap(), secret_rpc);

        let raw_chunk = b"binary-file-payload-123456";
        let sealed_bin = host_e2ee.seal_binary(raw_chunk).unwrap();
        host_splice.send(WsMsg::Binary(sealed_bin.into())).await.unwrap();
        let rx_bin = client_splice.next().await.unwrap().unwrap().into_data();
        assert_eq!(client_e2ee.open_binary(&rx_bin).unwrap(), raw_chunk);

        // 4. Instant session revocation terminates BOTH control WS AND live opaque splice (4401)!
        let http = reqwest::Client::new();
        let revoke_resp = http
            .post(format!("http://{addr}/internal/revoke-session"))
            .header("X-Adeck-Gateway-Secret", "gw-secret")
            .json(&json!({"login_id": "login-mob"}))
            .send()
            .await
            .unwrap();
        let revoke_json: Value = revoke_resp.json().await.unwrap();
        assert_eq!(revoke_json["data"]["revoked"], 1);
        assert_eq!(revoke_json["data"]["revoked_splices"], 1);

        let revoked_frame = recv_json(&mut mob_ws).await;
        assert_eq!(revoked_frame["type"], "error");
        assert_eq!(revoked_frame["code"], "session_revoked");

        // Splice socket receives close frame 4401.
        let splice_close = client_splice.next().await.unwrap().unwrap();
        match splice_close {
            WsMsg::Close(Some(cf)) => assert_eq!(u16::from(cf.code), 4401u16),
            other => panic!("expected 4401 Close frame, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn terminal_and_agent_watchers_receive_canonical_events_with_user_isolation() {
        let upstream_url = start_mock_upstream().await;
        let state = GatewayState {
            hub: RelayHub::new(),
            splices: SpliceRegistry::new(),
            control: ControlPlane::Upstream(UpstreamClient::new(upstream_url, "gw-secret".into())),
            internal_secret: "gw-secret".into(),
            ice_servers: vec![],
        };
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let router = build_router(state);
        tokio::spawn(async move {
            let _ = axum::serve(listener, router).await;
        });

        let host_keys = E2eeKeypair::generate();
        let mut alice_term_ws =
            connect_ws(&format!("ws://{addr}/api/ws/mobile"), Some("mob-tok")).await;
        let mut alice_agent_ws =
            connect_ws(&format!("ws://{addr}/api/ws/mobile"), Some("mob-tok")).await;
        let mut bob_ws =
            connect_ws(&format!("ws://{addr}/api/ws/mobile"), Some("bob-tok")).await;

        // Watching an offline device returns canonical error frame with code "device_offline".
        alice_term_ws
            .send(WsMsg::Text(
                json!({"type": "watch_terminals", "device_id": "dev-1"})
                    .to_string()
                    .into(),
            ))
            .await
            .unwrap();
        let offline_err = recv_json(&mut alice_term_ws).await;
        assert_eq!(offline_err["type"], "error");
        assert_eq!(offline_err["code"], "device_offline");

        // Bring host online.
        let mut host_ws =
            connect_ws(&format!("ws://{addr}/api/ws/host"), Some("host-tok")).await;
        host_ws
            .send(WsMsg::Text(
                json!({
                    "type": "hello",
                    "device_id": "dev-1",
                    "host_public_key_b64": host_keys.public_key_b64(),
                    "capabilities": ["files_v1", "agent_detail_v1", "e2ee_splice_v2"],
                })
                .to_string()
                .into(),
            ))
            .await
            .unwrap();
        let challenge: HostChallengeMessage =
            serde_json::from_value(recv_json(&mut host_ws).await).unwrap();
        let ack = solve_host_challenge(&host_keys, &challenge).unwrap();
        host_ws
            .send(WsMsg::Text(serde_json::to_string(&ack).unwrap().into()))
            .await
            .unwrap();
        let welcome = recv_json(&mut host_ws).await;
        assert_eq!(welcome["type"], "welcome");

        // Host publishes terminals and agents before watchers attach.
        host_ws
            .send(WsMsg::Text(
                json!({
                    "type": "terminals",
                    "items": [{"id": "t-1", "name": "zsh", "ended": false}],
                })
                .to_string()
                .into(),
            ))
            .await
            .unwrap();
        host_ws
            .send(WsMsg::Text(
                json!({
                    "type": "agent_snapshot",
                    "revision": 1,
                    "agents": [{"id": "a-1", "session_id": "s-1", "display_name": "Claude"}],
                    "prompts": [{"id": "p-1", "session_id": "s-1", "kind": "permission"}],
                    "catalog": {"agents": [{"id": "claude", "display_name": "Claude"}], "workspaces": ["/repo"]},
                })
                .to_string()
                .into(),
            ))
            .await
            .unwrap();
        // Ensure host frames are processed via ping/pong barrier.
        host_ws
            .send(WsMsg::Text(json!({"type": "ping"}).to_string().into()))
            .await
            .unwrap();
        assert_eq!(recv_json(&mut host_ws).await["type"], "pong");

        // Bob (different user) attempting to watch Alice's device must be rejected as offline.
        bob_ws
            .send(WsMsg::Text(
                json!({"type": "watch_terminals", "device_id": "dev-1"})
                    .to_string()
                    .into(),
            ))
            .await
            .unwrap();
        let bob_err = recv_json(&mut bob_ws).await;
        assert_eq!(bob_err["type"], "error");
        assert_eq!(bob_err["code"], "device_offline");

        // Alice watches terminals -> receives canonical "terminal_update".
        alice_term_ws
            .send(WsMsg::Text(
                json!({"type": "watch_terminals", "device_id": "dev-1"})
                    .to_string()
                    .into(),
            ))
            .await
            .unwrap();
        let term_snap = recv_json(&mut alice_term_ws).await;
        assert_eq!(term_snap["type"], "terminal_update");
        assert_eq!(term_snap["device_id"], "dev-1");
        assert_eq!(term_snap["items"][0]["id"], "t-1");

        // Alice watches agents -> receives canonical "agent_update" with per-item device_id stamped.
        alice_agent_ws
            .send(WsMsg::Text(
                json!({"type": "watch_agents", "device_id": "dev-1"})
                    .to_string()
                    .into(),
            ))
            .await
            .unwrap();
        let agent_snap = recv_json(&mut alice_agent_ws).await;
        assert_eq!(agent_snap["type"], "agent_update");
        assert_eq!(agent_snap["device_id"], "dev-1");
        assert_eq!(agent_snap["revision"], 1);
        assert_eq!(agent_snap["agents"][0]["device_id"], "dev-1");
        assert_eq!(agent_snap["prompts"][0]["device_id"], "dev-1");
        assert_eq!(agent_snap["catalog"]["agents"][0]["id"], "claude");

        // Live push updates continue emitting canonical types and stamping device_id.
        host_ws
            .send(WsMsg::Text(
                json!({
                    "type": "terminals",
                    "items": [
                        {"id": "t-1", "name": "zsh", "ended": false},
                        {"id": "t-2", "name": "vim", "ended": false},
                    ],
                })
                .to_string()
                .into(),
            ))
            .await
            .unwrap();
        let term_live = recv_json(&mut alice_term_ws).await;
        assert_eq!(term_live["type"], "terminal_update");
        assert_eq!(term_live["items"].as_array().unwrap().len(), 2);

        host_ws
            .send(WsMsg::Text(
                json!({
                    "type": "agent_snapshot",
                    "revision": 2,
                    "agents": [{"id": "a-2", "session_id": "s-2", "display_name": "Codex"}],
                    "prompts": [],
                    "catalog": {"agents": [{"id": "codex", "display_name": "Codex"}], "workspaces": []},
                })
                .to_string()
                .into(),
            ))
            .await
            .unwrap();
        let agent_live = recv_json(&mut alice_agent_ws).await;
        assert_eq!(agent_live["type"], "agent_update");
        assert_eq!(agent_live["revision"], 2);
        assert_eq!(agent_live["agents"][0]["device_id"], "dev-1");

        // Host disconnect notifies active watchers with device_offline error.
        drop(host_ws);
        let term_offline = recv_json(&mut alice_term_ws).await;
        let agent_offline = recv_json(&mut alice_agent_ws).await;
        assert_eq!(term_offline["type"], "error");
        assert_eq!(term_offline["code"], "device_offline");
        assert_eq!(agent_offline["type"], "error");
        assert_eq!(agent_offline["code"], "device_offline");
    }

    #[tokio::test]
    async fn standalone_end_to_end_auth_device_e2ee_splice_rpc_and_revocation() {
        let store = StandaloneStore::open_in_memory(true).unwrap();
        let state = GatewayState {
            hub: RelayHub::new(),
            splices: SpliceRegistry::new(),
            control: ControlPlane::Standalone(store),
            internal_secret: String::new(),
            ice_servers: vec!["stun:stun.l.google.com:19302".into()],
        };
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let router = build_router(state);
        tokio::spawn(async move {
            let _ = axum::serve(listener, router).await;
        });

        let http = reqwest::Client::new();
        let base = format!("http://{addr}");

        // 1. /api/auth/providers advertises standalone mode with password auth.
        let providers: Value = http
            .get(format!("{base}/api/auth/providers"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(providers["data"]["mode"], "standalone");
        assert_eq!(providers["data"]["password_auth"], true);
        assert_eq!(providers["data"]["registration_enabled"], true);
        assert_eq!(providers["data"]["providers"].as_array().unwrap().len(), 0);

        // /internal/* must NOT be mounted in standalone mode.
        let internal_status = http
            .post(format!("{base}/internal/revoke-session"))
            .json(&json!({"login_id": "x"}))
            .send()
            .await
            .unwrap()
            .status();
        assert_eq!(internal_status.as_u16(), 404);

        // 2. Register and log in as host + mobile.
        let reg_resp = http
            .post(format!("{base}/api/auth/register"))
            .json(&json!({"username": "solo", "password": "strongpassword"}))
            .send()
            .await
            .unwrap();
        assert_eq!(reg_resp.status().as_u16(), 201);

        let host_login: Value = http
            .post(format!("{base}/api/auth/login"))
            .json(&json!({
                "username": "solo",
                "password": "strongpassword",
                "platform": "macos",
                "device_name": "Solo Mac",
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let host_tok = host_login["data"]["token"].as_str().unwrap().to_string();

        let mob_login: Value = http
            .post(format!("{base}/api/auth/login"))
            .json(&json!({
                "username": "solo",
                "password": "strongpassword",
                "platform": "ios",
                "device_name": "Solo iPhone",
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let mob_tok = mob_login["data"]["token"].as_str().unwrap().to_string();
        let mob_session_id = mob_login["data"]["auth_session_id"]
            .as_str()
            .unwrap()
            .to_string();

        // 2b. Verify PATCH /api/auth/sessions/current validates and updates current device_name.
        let bad_patch = http
            .patch(format!("{base}/api/auth/sessions/current"))
            .bearer_auth(&mob_tok)
            .json(&json!({"device_name": "   "}))
            .send()
            .await
            .unwrap();
        assert_eq!(bad_patch.status().as_u16(), 400);

        let good_patch: Value = http
            .patch(format!("{base}/api/auth/sessions/current"))
            .bearer_auth(&mob_tok)
            .json(&json!({"device_name": "  iPhone 17   Pro "}))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(good_patch["data"]["id"], mob_session_id);
        assert_eq!(good_patch["data"]["device_name"], "iPhone 17 Pro");
        assert_eq!(good_patch["data"]["is_current"], true);

        let listed_sessions: Value = http
            .get(format!("{base}/api/auth/sessions"))
            .bearer_auth(&mob_tok)
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let session_rows = listed_sessions["data"].as_array().unwrap();
        assert_eq!(session_rows.len(), 2);
        assert!(session_rows.iter().any(|row| {
            row["id"] == mob_session_id && row["device_name"] == "iPhone 17 Pro"
        }));

        // 3. Register host device with X25519 key and verify GET /api/devices.
        let host_keys = E2eeKeypair::generate();
        let dev_resp: Value = http
            .post(format!("{base}/api/devices/register"))
            .bearer_auth(&host_tok)
            .json(&json!({
                "installation_id": uuid::Uuid::new_v4().to_string(),
                "name": "Solo Mac",
                "e2ee_public_key": host_keys.public_key_b64(),
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let device_id = dev_resp["data"]["id"].as_str().unwrap().to_string();
        assert_eq!(dev_resp["data"]["e2ee_public_key"], host_keys.public_key_b64());

        // 4. Connect host WS, complete key-possession proof, verify online in GET /api/devices.
        let mut host_ws =
            connect_ws(&format!("ws://{addr}/api/ws/desktop"), Some(&host_tok)).await;
        host_ws
            .send(WsMsg::Text(
                json!({
                    "type": "hello",
                    "device_id": device_id,
                    "host_public_key_b64": host_keys.public_key_b64(),
                    "capabilities": ["files_v1", "e2ee_splice_v2"],
                })
                .to_string()
                .into(),
            ))
            .await
            .unwrap();
        let challenge: HostChallengeMessage =
            serde_json::from_value(recv_json(&mut host_ws).await).unwrap();
        let ack = solve_host_challenge(&host_keys, &challenge).unwrap();
        host_ws
            .send(WsMsg::Text(serde_json::to_string(&ack).unwrap().into()))
            .await
            .unwrap();
        assert_eq!(recv_json(&mut host_ws).await["type"], "welcome");

        let devices_list: Value = http
            .get(format!("{base}/api/devices"))
            .bearer_auth(&mob_tok)
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(devices_list["data"][0]["id"], device_id);
        assert_eq!(devices_list["data"][0]["online"], true);

        // 5. Mobile connects via opaque E2EE splice relay.
        let mut mob_ws =
            connect_ws(&format!("ws://{addr}/api/ws/mobile"), Some(&mob_tok)).await;
        mob_ws
            .send(WsMsg::Text(
                json!({"type": "connect_device", "device_id": device_id, "mode": "relay"})
                    .to_string()
                    .into(),
            ))
            .await
            .unwrap();
        let connected = recv_json(&mut mob_ws).await;
        let _attach = recv_json(&mut host_ws).await;
        let cid = connected["connection_id"].as_str().unwrap().to_string();

        let ctx = E2eeV2Context::relay(&device_id, &cid);
        let mut client_e2ee =
            ClientE2eeV2Session::initiate(&host_keys.public_key_b64(), ctx.clone()).unwrap();
        let early_hello = serde_json::to_string(&client_e2ee.hello).unwrap();
        mob_ws
            .send(WsMsg::Text(
                json!({"type": "relay", "connection_id": cid, "e2ee_hello": early_hello})
                    .to_string()
                    .into(),
            ))
            .await
            .unwrap();
        let relay_ready = recv_json(&mut mob_ws).await;
        let relay_open = recv_json(&mut host_ws).await;
        let relay_path = relay_ready["relay_path"].as_str().unwrap();

        let parsed_hello: E2eeV2Hello =
            serde_json::from_str(relay_open["e2ee_hello"].as_str().unwrap()).unwrap();
        let mut host_e2ee =
            HostE2eeV2Session::accept_hello(&parsed_hello, &host_keys, &ctx).unwrap();
        let early_ready = serde_json::to_string(&host_e2ee.ready).unwrap();

        let mut client_splice = connect_ws(&format!("ws://{addr}{relay_path}"), None).await;
        let mut host_splice = connect_ws(&format!("ws://{addr}{relay_path}"), None).await;
        client_splice
            .send(WsMsg::Text(
                json!({
                    "type": "splice_auth",
                    "v": 1,
                    "role": "client",
                    "ticket": relay_ready["ticket"].as_str().unwrap(),
                })
                .to_string()
                .into(),
            ))
            .await
            .unwrap();
        host_splice
            .send(WsMsg::Text(
                json!({
                    "type": "splice_auth",
                    "v": 1,
                    "role": "host",
                    "ticket": relay_open["ticket"].as_str().unwrap(),
                    "e2ee_ready": early_ready,
                })
                .to_string()
                .into(),
            ))
            .await
            .unwrap();
        assert_eq!(recv_json(&mut client_splice).await["type"], "splice_ready");
        assert_eq!(recv_json(&mut host_splice).await["type"], "splice_ready");

        let ready_msg: E2eeV2Ready =
            serde_json::from_value(recv_json(&mut client_splice).await).unwrap();
        assert_eq!(client_e2ee.accept_ready(&ready_msg), ClientReadyVerdict::Accepted);
        let c_ct = client_e2ee.seal_confirm_text().unwrap();
        client_splice.send(WsMsg::Text(c_ct.into())).await.unwrap();
        let h_got = host_splice.next().await.unwrap().unwrap().into_text().unwrap();
        let h_ct = host_e2ee.verify_confirm_text(&h_got).unwrap();
        host_splice.send(WsMsg::Text(h_ct.into())).await.unwrap();
        let c_got = client_splice.next().await.unwrap().unwrap().into_text().unwrap();
        client_e2ee.verify_confirmed_text(&c_got).unwrap();

        let sealed = client_e2ee.seal_text("standalone-secret-frame").unwrap();
        client_splice.send(WsMsg::Text(sealed.into())).await.unwrap();
        let rx = host_splice.next().await.unwrap().unwrap().into_text().unwrap();
        assert_eq!(host_e2ee.open_text(&rx).unwrap(), "standalone-secret-frame");

        // 6. Revoking the mobile session via HTTP DELETE /api/auth/sessions/{id} kills WS + splice immediately.
        let del_resp = http
            .delete(format!("{base}/api/auth/sessions/{mob_session_id}"))
            .bearer_auth(&host_tok)
            .send()
            .await
            .unwrap();
        assert_eq!(del_resp.status().as_u16(), 200);

        let revoked_frame = recv_json(&mut mob_ws).await;
        assert_eq!(revoked_frame["type"], "error");
        assert_eq!(revoked_frame["code"], "session_revoked");
        match client_splice.next().await.unwrap().unwrap() {
            WsMsg::Close(Some(cf)) => assert_eq!(u16::from(cf.code), 4401u16),
            other => panic!("expected 4401 Close frame, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn connect_device_defaults_omitted_mode_to_auto_and_rejects_invalid_mode() {
        let upstream_url = start_mock_upstream().await;
        let state = GatewayState {
            hub: RelayHub::new(),
            splices: SpliceRegistry::new(),
            control: ControlPlane::Upstream(UpstreamClient::new(upstream_url, "gw-secret".into())),
            internal_secret: "gw-secret".into(),
            ice_servers: vec!["stun:stun.l.google.com:19302".into()],
        };
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let router = build_router(state);
        tokio::spawn(async move {
            let _ = axum::serve(listener, router).await;
        });

        let host_keys = E2eeKeypair::generate();
        let mut host_ws = connect_ws(&format!("ws://{addr}/api/ws/host"), Some("host-tok")).await;
        host_ws
            .send(WsMsg::Text(
                json!({
                    "type": "hello",
                    "device_id": "dev-1",
                    "host_public_key_b64": host_keys.public_key_b64(),
                    "capabilities": ["e2ee_v2", "e2ee_p2p_v2", "device_e2ee_v2"],
                })
                .to_string()
                .into(),
            ))
            .await
            .unwrap();
        let challenge_val = recv_json(&mut host_ws).await;
        let challenge: HostChallengeMessage = serde_json::from_value(challenge_val).unwrap();
        let ack = solve_host_challenge(&host_keys, &challenge).unwrap();
        host_ws
            .send(WsMsg::Text(serde_json::to_string(&ack).unwrap().into()))
            .await
            .unwrap();
        let welcome = recv_json(&mut host_ws).await;
        assert_eq!(welcome["type"], "welcome");

        // Omitted `mode` must default to "auto" for backwards compatibility with older Web bundles.
        let mut mob_ws = connect_ws(&format!("ws://{addr}/api/ws/mobile"), Some("mob-tok")).await;
        mob_ws
            .send(WsMsg::Text(
                json!({"type": "connect_device", "device_id": "dev-1"})
                    .to_string()
                    .into(),
            ))
            .await
            .unwrap();
        let connected = recv_json(&mut mob_ws).await;
        let attach = recv_json(&mut host_ws).await;
        assert_eq!(connected["type"], "device_connected");
        assert_eq!(connected["mode"], "auto");
        assert_eq!(attach["type"], "device_attach");
        assert_eq!(attach["mode"], "auto");

        // Invalid non-null mode strings must still be rejected with `invalid_mode`.
        let mut bad_mob_ws =
            connect_ws(&format!("ws://{addr}/api/ws/mobile"), Some("mob-tok")).await;
        bad_mob_ws
            .send(WsMsg::Text(
                json!({"type": "connect_device", "device_id": "dev-1", "mode": "bogus"})
                    .to_string()
                    .into(),
            ))
            .await
            .unwrap();
        let err = recv_json(&mut bad_mob_ws).await;
        assert_eq!(err["type"], "error");
        assert_eq!(err["code"], "invalid_mode");
    }
}
