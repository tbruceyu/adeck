# Remote Access Rules

## Identity and ownership

- **Adeck Cloud** uses passwordless authentication (Google OAuth 2.0, GitHub
  OAuth 2.0, and 6-digit email verification codes via
  `POST /api/auth/email/send-code` + `POST /api/auth/email/verify` /
  `POST /api/auth/web/email/verify`); legacy Cloud password endpoints return
  `410 password_auth_disabled`. Every Cloud user must have a verified security
  email (`email_verified_at`): email-code sign-in verifies the email on
  registration/login (auto-creating the account when new), Google/GitHub OAuth
  adopts the provider's verified email automatically (linking to an existing
  account with that verified email when present), and OAuth accounts whose
  provider did not return a verified email are required to bind one via
  `POST /api/auth/email/bind/send-code` + `POST /api/auth/email/bind/verify`
  before accessing `/console` or approving device handoffs. Usernames remain
  globally unique (case-insensitively normalized to lowercase
  `^[a-z0-9_.-]{3,64}$`) and can be checked via
  `GET /api/auth/username-availability` and updated via
  `PUT /api/auth/username`. Self-hosted **Standalone** mode
  (`adeck-gateway --standalone`) continues to support username/password login
  and `PUT /api/auth/credentials` without requiring an external email server.
  Each device login creates an independently revocable login session. Both
  Adeck Cloud (`authenticate()` / `gateway_auth()`, throttled to 60s) and
  Standalone (`adeck-gateway --standalone`) persist `LoginSession.last_seen`
  across active HTTP and WebSocket client traffic (excluding passive idle
  revocation checks), return `GET /api/auth/sessions` ordered by
  `last_seen DESC, created_at DESC`, and expose `PATCH /api/auth/sessions/current`
  so clients (such as iOS after resolving a hardware model name via
  `MobileDeviceIdentity`) can refresh their own session's `device_name` without
  re-logging in.
- Clients (AdeckDaemon CLI, macOS Adeck, iOS Adeck) sign in through the unified
  browser portal (`POST /api/auth/browser/start` -> `/login?handoff=...`)
  supporting Google OAuth, GitHub OAuth, and username/password. Headless/SSH
  CLI sessions print the verification URL and user code and poll
  `POST /api/auth/browser/poll`; signed-in browser sessions land in `/console`
  (Adeck Cloud web console) backed by an `HttpOnly`, `SameSite=Lax`
  session cookie with CSRF protection on mutating requests. Never put long-lived
  Bearer tokens in redirect URLs.
- Login tokens have no time-based expiry. Store only a digest on Server and the
  plaintext token in the Mac app's local Application Support credential file.
  Restrict the containing directory to the current user (`0700`) and the file to
  owner read/write (`0600`). Revocation and disabled accounts take effect on HTTP
  requests and established connections.
- A Mac belongs to the authenticated user that registered it. Validate user,
  login session, Mac ownership, and terminal identity at every boundary. Never
  authorize access from a client-supplied device or terminal name.

## Terminal lifecycle

- The Mac Adeck process is the source of truth for terminal enumeration,
  creation, output, resize, input, exit, and closure.
- Returning to a list, switching tabs, disconnecting a phone, revoking a phone,
  or logging out on a phone must not close the Mac terminal or its process.
- Closing a remote terminal is a separate destructive command with explicit
  confirmation. Ctrl+C is terminal input and must never be treated as close.
- Operation IDs make create and close requests idempotent. An unknown result
  requires a terminal refresh before retrying.

## Transport

- The production endpoint uses HTTPS and WSS at `https://api.adeck.dev`.
- Self-hosted deployments can run `adeck-gateway --standalone` (embedded SQLite, see `docs/self-hosted-relay.md`), which advertises `mode: "standalone"` on `GET /api/auth/providers` and serves the same E2EE v2 signaling, opaque splice relay, and password/device/session endpoints without external cloud dependencies. Adeck Cloud account UI and capabilities are bridged via the Cloud Account SPI (`CloudAccountExtensionService` / `CloudAccountExtensionRegistry` in `AdeckKit` on macOS, and `MobileCloudAccountService` / `MobileCloudAccountRegistry` in `Mobile/iOS/Packages/AdeckMobileCloudBridge` on iOS): official builds compiled with `Private/Cloud/Client/swift` (`ADECK_CLOUD_PRIVATE`, dynamically detected at SwiftPM manifest evaluation unless `ADECK_OPEN_SOURCE_BUILD=1`) inject the private `AdeckCloudIOSUI` / `AdeckCloudMacUI` implementations and expose both **Adeck Cloud** (with self-contained Cloud login auth networking for Apple/Google/GitHub/Email OTP, Cloud account security/email-binding/username views, web console link, and legal links) and **Standalone** modes, whereas pure open-source / Standalone builds register the empty Noop service (`NoopCloudAccountExtensionService` / `NoopMobileCloudAccountService`), keep zero private Cloud login auth code, OAuth authenticators, UI, or endpoints in the open-source macOS and iOS trees, and default directly to **Standalone** mode. Headless `adeck-daemon` hosts connect to self-hosted gateways via `adeck-daemon remote login|logout|status` (persisting `0600` credentials under `<data_dir>/standalone-remote.json` and signaling `/v1/remote-host/reload`), and serve local `directories.list`, `files.list`, `files.stat`, and `files.chunk` RPCs directly on the host filesystem whenever no desktop GUI `files` provider is mounted (`provider_offline` remains reserved for GUI-only actions).
- `auto` attempts an ordered WebRTC DataChannel encrypted with **Adeck E2EE v2 (`e2ee_p2p_v2`, `context.transport = "p2p"`)** and falls back to the **dedicated opaque E2EE Splice Relay** (`/api/ws/relay/{conn_id}`) after failure, timeout, or against legacy hosts that do not advertise `e2ee_p2p_v2`. `relay` skips P2P and opens the E2EE splice directly.
- On macOS, `adeck-daemon` is the unified remote host owning `/api/ws/desktop`, WebRTC P2P (`RemoteWebRtcPeer` over `adeck-e2ee/v2`), dedicated opaque E2EE Splice WebSockets, `file_attach` binary E2EE chunk streaming (`[4B BE meta len][meta JSON][payload]`), local filesystem browsing (`remote_files.rs`), and runtime remote-host configuration (`POST /v1/remote-host/config` for `enabled`, `bots_enabled`, `device_label`, canonical `installation_id` override persisted in `remote-host-config.json`, and seamless legacy `e2ee-keypair.json` identity migration serialized atomically with monotonic `config_generation` reconnect cancellation so in-flight startup registrations never drop config updates or register mismatched `(installation_id, e2ee_public_key)` pairs, plus `GET`/`POST`/`DELETE /v1/remote-host/credentials` for standalone/open-source persistence and `remote_host.status_changed` / `remote_host.auth_revoked` SSE events). `Adeck.app` mounts onto `adeck-daemon` strictly as a local provider over `/v1/providers/attach` (`agents`, `prompts`, `terminals`), propagates its canonical `remote.installation` into `/v1/remote-host/config`, `/v1/cloud/login`, and `/v1/cloud/configure` before Cloud auth emits `cloud.auth_changed` so a single Mac never registers duplicate host devices, and never opens a parallel `/api/ws/desktop` control socket.
- `POST /api/devices/register` (across both Cloud Server and `adeck-gateway --standalone`) accepts an optional `supersedes_installation_id` UUID (distinct from `installation_id`) to automatically retire an older offline split-daemon duplicate device owned by the same user during unified-host migration, and `DELETE /api/devices/<device_id>` lets authenticated clients (iOS and Web) remove offline/retired remote hosts (rejecting live connected hosts with `409 device_online`).
- **Cross-Platform Rust Remote Core (`adeck-protocol` + `adeck-remote-core-ffi`)**: `AdeckDaemon/crates/adeck-protocol` is the single pure-Rust source of truth for E2EE v2 client & host sessions (`ClientE2eeV2Session`, `HostE2eeV2Session`), TOFU host-key evaluation (`evaluate_tofu_pin`), client-side P2P E2EE codec (`P2pClientE2eeCodec`), WebRTC DataChannel 4-byte-prefixed chunk reassembly (`FrameReassembler`), splice close-code mapping, control-socket heartbeat watchdog evaluation (`evaluate_socket_heartbeat`), and canonical remote terminal title/subtitle resolution (`resolve_terminal_title`, `resolve_terminal_presentation`). `AdeckDaemon/crates/adeck-remote-core-ffi` exports these over a C99 FFI (`adeck_remote_core.h`, built for `iphoneos` and `iphonesimulator` via `AdeckDaemon/scripts/build-remote-core-ios.sh` into gitignored `Mobile/iOS/Vendor/AdeckRemoteCore/` and bridged by `AdeckRemoteCoreBridge.swift`), while `Desktop/AdeckDeskCore` links `adeck-protocol` for macOS so macOS, `adeck-daemon`, and iOS execute identical protocol and presentation logic.
- **Orca-aligned E2EE v2 (P2P + Dedicated Opaque Splice Relay)**:
  - Control WebSockets (`/api/ws/desktop`, `/api/ws/host`, `/api/ws/mobile`) carry only authentication, host key-possession proof challenges, device/terminal presence, WebRTC signaling (`signal`), and splice ticket issuance (`relay` -> `relay_ready` / `relay_open`). Plaintext `frame` messages on control WebSockets are disabled (`plaintext_relay_disabled`), and hosts advertising `device_e2ee_v2` no longer push plaintext `agent_snapshot` payloads (prompts, assistant replies, tool state) over control WebSockets.
  - Each host persists a static 32-byte X25519 keypair (`0600`), registers `e2ee_public_key` via `POST /api/devices/register`, and proves private-key possession on `hello` via a Curve25519 + HKDF-SHA256 + AES-256-GCM + HMAC-SHA256 challenge (`host_challenge` -> `host_challenge_ack` -> `welcome`).
  - Relayed terminal, file, and device traffic flows exclusively over dedicated per-connection splice WebSockets (`/api/ws/relay/{conn_id}`) authenticated with one-time 256-bit tickets (`splice_auth` -> `splice_ready`). After `splice_ready`, the relay server (`adeck-gateway` / Flask fallback) performs zero-knowledge opaque pass-through of text and binary WebSocket frames under strict per-splice/global byte budgets (`MAX_SPLICE_FRAME_BYTES = 2 MiB`, `SPLICE_HARD_QUEUED_BYTES = 4 MiB`, `MAX_PROCESS_QUEUED_BYTES = 64 MiB`), slow-consumer wedge eviction (`4429`), typed close codes (`4401`, `4404`, `4408`, `4409`, `4429`, `4503`), and instant session revocation (`4401`).
  - Endpoints establish **Adeck E2EE v2** inside both dedicated Splice WebSockets (`context.transport = "relay"`) and WebRTC P2P DataChannels (`context.transport = "p2p"`, advertised via host capability `e2ee_p2p_v2`, max wire frame `2 MiB` across all four runtimes, and propagated to clients via `host_capabilities` in `connected`/`file_connected`/`device_connected`) using dual-DH (`X25519(clientEph, hostStatic) || X25519(clientEph, hostEph)` for host authentication + Perfect Forward Secrecy), canonical length-prefixed transcript hashing, HKDF-SHA256 directional key derivation (`clientToHostKey`, `hostToClientKey`, `sessionId`), AES-256-GCM AEAD framing (`[12B IV][16B Tag][Ciphertext]`) with strictly monotonic 64-bit counters and 42-byte AAD, and counter-0 mutual confirmation (`e2ee_confirm` / `e2ee_confirmed`). Over WebRTC P2P DataChannels, post-handshake application frames (counter `>= 1`) use raw binary AEAD (`payload_kind = Binary`, +28-byte flat overhead, zero Base64 bloat) and pre-validate buffer/size limits before sealing so monotonic counters never desync; unencrypted P2P traffic is unconditionally rejected (preventing signaling-server MITM and downgrade attacks).
  - **Encrypted Direct Agent & Bot Device Channel (`device_e2ee_v2`)**: Updated macOS `Adeck.app` and Rust `adeck-daemon` hosts advertise `device_e2ee_v2` (surfaced on both `GET /api/devices` and `device_presence_snapshot`/`device_presence`). When connected to a `device_e2ee_v2` host, Web and iOS clients establish a persistent encrypted Device Channel (`connect_device` -> `adeck-device-v1` over `e2ee_p2p_v2` with automatic `e2ee_splice_v2` fallback) that carries all direct Agent (Threads) and Bot communication — live `"agents"`, `"bots"` (including in-place streaming token deltas), and `"terminals"` topic subscriptions plus encrypted `rpc_request`/`rpc_response` calls (`agents.snapshot`, `agents.detail`, `agents.history`, `agents.sessions`, `agents.action`, `sessions.search`, `bots.conversations.*`, `bots.messages.submit`, `bots.runs.cancel`, `bots.attentions.resolve`, `directories.list`, `files.list`, `files.stat`, `terminals.*`) and optional data-plane `ping`/`pong` liveness heartbeats — keeping all prompts, replies, diffs, and directory listings end-to-end encrypted without passing through cloud server plaintext HTTP/WS paths. Clients enforce bounded connect/relay deadlines, break out of stalled `.connecting` attempts on `probeNow`, self-heal on RPC timeouts via data-plane probes, apply an adaptive cellular P2P circuit breaker (2 consecutive failures or short-lived drops -> direct WSS Relay until network path change or explicit reconnect), and clear stale transient errors when the encrypted channel recovers. Legacy HTTP/control-WS fallback is used solely for older hosts that do not advertise `device_e2ee_v2` and is NEVER used as a fallback on `host_key_mismatch`. `agents.detail` supports backward-compatible upward cursor pagination (`before_turn_index` request + `start_turn_index` / `has_more` response, with a `1.2 MiB` / up to `100`-turn per-page budget over `device_e2ee_v2` vs `280 KB` / `50`-turn over legacy control WS), carries canonical untruncated `pending_question` state reduced natively by `adeck-agent-core` (resolved remotely via PID-guarded `agents.action` `answer_terminal_question`), and supports conditional revalidation (`known_content_signature` request -> compact `{"unchanged": true, "session_id", "content_signature", "snapshot_revision", "total_turns"}` reply when unchanged); `available_agents[]` in remote catalogs carries canonical `slash_commands` sourced from `adeck-daemon`'s `agent-manifest.json` so mobile/web clients do not maintain divergent CLI slash-command catalogs; and clients preserve loaded earlier history pages and persist per-account cached wire responses locally (SQLite + LZFSE on iOS, IndexedDB on Web — never parsing raw CLI transcripts on upper layers). On `adeck-daemon` hosts, device registration always sends a valid RFC 4122 UUID `installation_id` (migrating legacy `sa-<host>-<hex>` IDs deterministically), and all local `agents.detail` / `agent_detail_command` / `/v1/mounted-agents/detail` queries are resolved and served natively inside `adeck-daemon` via `adeck-agent-core` (`process_argv` + `launch_flags` + `transcript_paths` + `IncrementalSessionState` + `session_detail`) without bouncing to `Adeck.app`, forwarding only remote SSH sessions (`is_remote: true`) whose transcripts do not exist on local disk. Likewise, when macOS `Adeck.app` handles direct `agents.detail` / `agent_detail_command` requests for local sessions (non-`isRemote`, non-`.provider` bounce), `RemoteAccessController` delegates to `adeck-daemon`'s `POST /v1/mounted-agents/detail` (forwarding `is_encrypted_device_rpc` so legacy control-WS callers retain the `280 KB` budget) rather than legacy Swift `RemoteAgentDetailService`. Bot conversation history queries (`Store::list_messages`) always select the newest message window (`ORDER BY created_at DESC, rowid DESC LIMIT ?`) and reverse into chronological order so long sessions never truncate the latest replies.
  - Clients apply **TOFU (Trust On First Use)** host public-key pinning per `(serverOrigin, deviceId)` committed only after `e2ee_confirmed` (on both P2P and Splice), blocking mismatched keys (`host_key_mismatch`) immediately without falling back until the user explicitly chooses to trust the rotated key.
  - Every UI surface over an end-to-end encrypted communication channel (Adeck E2EE v2 over WebRTC DTLS P2P or Splice — remote Agents/Threads, Bots, terminals, file transfers, E2EE device status, and transport settings across Web, iOS, and macOS) MUST display an explicit lock + `E2EE` status badge (with protocol details and TOFU host key fingerprint where interactive inspection is supported, plus a TOFU mismatch re-trust banner on key rotation, and never falsely labeling non-E2EE legacy server-mediated HTTP endpoints as E2EE).
- Remote terminal VT snapshots and incremental deltas (`ghostty_surface_remote_snapshot` / `ghostty_surface_remote_delta`) MUST emit the live host cursor position (`CUP`), shape/blink (`DECSCUSR`), and visibility (`DECTCEM` `?25h`/`?25l`) before ending synchronized output (`?2026l`), and track cursor-only changes in `RemoteDirty` so cursor navigation updates remote clients immediately. Web clients auto-fit `preserve_desktop` grids to the viewport (with scrollable cursor-following fallback on tiny screens) and keep legacy-host cursor compatibility when connected to older hosts.
- Control WebSockets (`/api/ws/desktop`, `/api/ws/host`, `/api/ws/mobile`) emit canonical event contracts consistently across `adeck-gateway` and the Flask `Relay` fallback: `terminal_update` for terminal lists, `agent_update` (with `device_id` stamped into each `agents[]` and `prompts[]` item) for agent snapshots, and `{"type": "error", "code": "device_offline"}` for offline or unauthorized device watches.
- On macOS hosts, remote Bots capability advertisement (`bots_v1`, `adeck_daemon_v1`) and remote `bot_run_start` execution are strictly gated on `ExperimentalFeaturesSettings.adeckDaemonEnabled`; toggling the setting immediately stops active remote Bot runs (when disabled) and reconnects the control socket so clients observe updated `capabilities` via `device_presence`. `adeck-daemon` hosts also advertise `bots_v1` alongside `adeck_daemon_v1` in `ADECK_DAEMON_HOST_CAPABILITIES`.
- Remote `bots.conversations.snapshot` E2EE RPCs default to a compact mobile payload (`include_rich_metadata: false`) that strips desktop-only transcript enrichment (`activities`, `diffs`, `responses`, `usage`, `live_transcript_turn`), includes pending `open_attentions` (resolvable via `bots.attentions.resolve`), and caps the returned tail window to `<= 512 KB` so Base64 E2EE splice / P2P frames never exceed wire limits; missing conversation IDs return canonical `not_found` so mobile clients clear stale cache and seamlessly load the host's latest session.
- Bot profile selection uses `bots.overview` (`agents[]` with per-Bot `default_executor`/`default_model`/`default_reasoning_effort`/`default_permission_mode`/`default_workspace` plus global `runtime_defaults`) and an optional `agent_id` on `bots.conversations.list`, `bots.conversations.snapshot`, `bots.conversations.create`, and `bots.messages.submit`; missing/empty IDs normalize to `assistant`, and newly created remote Bot sessions are bound to the selected profile before the coordinator turn starts. `bots.messages.submit` also accepts optional per-turn execution overrides (`coordinator_cli`/`executor`, `model`, `reasoning_effort`, `permission_mode`, `workspace_path`) and up to 6 attachments per message (`attachment`/`attachments`): inline compressed JPEGs (`<= 200 KB`) or pre-uploaded `kind: "uploaded_path"` videos/files (`<= 50 MiB` per file, `<= 100 MiB` combined per message) streamed over the encrypted `file_attach` channel (`upload_begin` -> binary `upload_chunk` -> `upload_finish` with SHA-256 verification / `upload_abort`) into `~/.adeck/attachments/remote/YYYY-MM/` (`0700`/`0600` permissions, canonical non-symlink containment verified on both `bots.messages.submit` and `agents.action` `send_message`/`launch`, with `attachment_paths` returned to clients).
- Both P2P and E2EE Splice paths carry the same JSON/binary terminal, file, and device payloads and preserve the same terminal ID while switching transports.
- Server remains the authorization control plane during P2P and Splice relay. If the Mac cannot confirm authorization through its heartbeat, pause remote input and output.
- Never replay input whose acknowledgement is unknown. Bound frames, queues, terminal history, pending commands, and reconnection attempts.
- The first release permits one controlling mobile connection per terminal.

## Remote SSH agent snapshots

- Desktop `agent_snapshot` items may include optional backward-compatible fields
  `is_remote` (boolean, default `false`), `remote_host_id` (optional string,
  `<= 256` chars), and `remote_host_name` (optional string, `<= 256` chars) when
  representing an agent running on a remote SSH host monitored by the Mac.
- Local agents (`is_remote` false or absent) require strictly positive
  `foreground_pid` and `agent_pid`. Remote SSH agents (`is_remote: true`) may
  report `foreground_pid >= 0` and `agent_pid >= 0` (with `0` used for headless
  remote sessions without a local Adeck terminal pane).
- `launch` commands may include an optional `remote_host` string (`1..256` chars,
  no control characters) to start an agent inside an SSH terminal targeting that
  host.

## Unified AdeckDaemon host and mounted proxy agents

- Host platforms (`macos`, `linux`, `daemon`) may register devices via
  `POST /api/devices/register` and connect to `/api/ws/desktop` (or alias
  `/api/ws/host`) using the same canonical wire protocol.
- Mobile clients may negotiate a device-level multiplexed WebRTC P2P session
  (`connect_device` -> `device_connected` / `device_attach`, DataChannel
  `adeck-device-v1`) carrying unified `rpc_request`/`rpc_response`, topic
  subscriptions (`agents`, `terminals`, `providers`, `bots`), and interactive
  terminal streams over a single connection.
- Local desktop apps (such as macOS `Adeck.app`) mount onto `adeck-daemon`
  over the authenticated local WebSocket `/v1/providers/attach` to expose
  terminal-launched CLI agents and Ghostty terminals for remote monitoring and
  control (`provider_id`, `provider_name`, `origin: "mounted"`). Desktop
  providers register with a process-scoped `provider_id`
  (`adeck-macos-<installation>-<pid>`) so overlapping launches or upgrade
  handovers never evict an active app instance; `ProviderRegistry` immediately
  notifies (`provider_superseded` / `provider_not_registered`) and closes any
  superseded or stale socket instead of silently dropping frames; and
  `AdeckDaemonProviderBridge` bypasses system proxies on loopback, enforces a
  handshake timeout, heartbeat `provider_pong` liveness watchdog, and daemon
  endpoint-change detection, and forces reconnect whenever
  `/v1/remote-host/status` reports `mounted_provider_count == 0`.

## Privacy and observability

- Do not log or emit passwords, tokens, command text, clipboard content, or
  terminal output. Metrics may contain IDs, transport state, result codes,
  durations, and aggregate byte/event counts.
- Network failures preserve login state. Only explicit credential rejection,
  session revocation, or account disablement clears it.
