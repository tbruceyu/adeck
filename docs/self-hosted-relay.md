<p align="left">
  <a href="../README.md">← Adeck README</a> · <a href="../README.zh-CN.md">简体中文</a> · <a href="../AdeckDaemon/README.md">AdeckDaemon</a> · <a href="../Mobile/iOS/README.md">iOS App</a>
</p>

# Self-Hosted E2EE Relay (`adeck-gateway --standalone`)

`adeck-gateway` is a single-binary, event-driven Rust WebSocket signaling and
zero-knowledge end-to-end encrypted (E2EE) splice relay. In `--standalone` mode
it uses an embedded SQLite database (`gateway.db`) and requires no external
database, Redis, or backend service.

## Security Model (Zero-Knowledge Relay)

- **Dual-DH E2EE v2** (`AdeckDaemon/crates/adeck-protocol/src/e2ee.rs`):
  Hosts persist a static X25519 keypair and prove private-key possession on
  connect (`host_challenge` -> `host_challenge_ack`). Relayed terminal, file,
  and device sessions derive directional AES-256-GCM keys via dual-DH
  (`X25519(clientEph, hostStatic) || X25519(clientEph, hostEph)`) +
  HKDF-SHA256 + counter-0 mutual confirmation, with client-side TOFU key
  pinning.
- **Opaque Splice Pass-Through**: Plaintext `frame` messages on control sockets
  are rejected (`plaintext_relay_disabled`). The relay only forwards opaque
  ciphertext frames over `/api/ws/relay/{conn_id}` under strict per-splice and
  global memory budgets, and never sees plaintext terminal or file content.

## Build

Requires Rust 1.85+ (edition 2024).

### Native binary (macOS or Linux)

```bash
cd AdeckDaemon
cargo build --release -p adeck-gateway
# Output: AdeckDaemon/target/release/adeck-gateway
```

### Static Linux binary (cross-compiled)

```bash
./AdeckDaemon/scripts/build-linux.sh --bin adeck-gateway --target x86_64-unknown-linux-musl
# or ARM64:
./AdeckDaemon/scripts/build-linux.sh --bin adeck-gateway --target aarch64-unknown-linux-musl
# Output: out/gateway/linux/<target>/adeck-gateway
```

### Docker

Uses [`AdeckDaemon/crates/adeck-gateway/Dockerfile`](../AdeckDaemon/crates/adeck-gateway/Dockerfile) and [`docker-compose.yml`](../AdeckDaemon/crates/adeck-gateway/docker-compose.yml):

```bash
docker build -f AdeckDaemon/crates/adeck-gateway/Dockerfile -t adeck-gateway AdeckDaemon
# Or using Compose:
docker compose -f AdeckDaemon/crates/adeck-gateway/docker-compose.yml up -d --build
```

## Run

```bash
./adeck-gateway \
  --standalone \
  --bind 127.0.0.1:5101 \
  --data-dir ./adeck-gateway-data
```

Options (CLI flags or environment variables):

| Flag | Env Var | Default | Description |
| :--- | :--- | :--- | :--- |
| `--standalone` | `GATEWAY_MODE=standalone` | `false` | Enable self-hosted standalone mode (embedded SQLite) |
| `--bind` | `GATEWAY_BIND` | `127.0.0.1:5101` | Listen address |
| `--data-dir` | `GATEWAY_DATA_DIR` | `./adeck-gateway-data` | Directory for `gateway.db` |
| `--allow-registration` | `GATEWAY_ALLOW_REGISTRATION` | `true` | Set to `false` after creating your account to close registration |
| `--ice-servers` | `ICE_SERVERS` | `["stun:stun.l.google.com:19302"]` | WebRTC STUN/TURN URLs (JSON array or comma-separated) |

### HTTPS Reverse Proxy

Terminate TLS in front of `127.0.0.1:5101` (for example with Caddy):

```caddyfile
relay.example.com {
    reverse_proxy 127.0.0.1:5101
}
```

Verify health:

```bash
curl https://relay.example.com/api/health
```

## Connect Clients

1. **macOS Adeck**: Open **Settings → Account**, switch Connection Mode to **Standalone**, enter your server URL (`https://relay.example.com`), create an account (or log in), and enable **Remote Access**.
2. **iOS Adeck**: On the sign-in screen, switch to **Standalone**, enter your server URL (`https://relay.example.com`), and log in with the same account.
3. **Headless `adeck-daemon` CLI**:
   ```bash
   adeck-daemon remote login --server https://relay.example.com --username <user>
   # Or create the initial account while logging in:
   adeck-daemon remote login --server https://relay.example.com --username <user> --register
   adeck-daemon remote status
   ```
4. Once your personal account is created, restart `adeck-gateway` with `--allow-registration=false` to disable public registration.
