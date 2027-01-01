<p align="left">
  <a href="../README.md">← Adeck README</a> · <a href="../README.zh-CN.md">简体中文</a> · <a href="../Roadmap.md">Public Roadmap</a>
</p>

# Adeck Personal AI Platform Roadmap

This document tracks the long-term roadmap for turning Adeck into a unified cross-platform, cross-agent **Personal AI Asset Platform** (Configurations, Long-Term Personal Memory, and Cross-Agent Interactions stored durably in the cloud and managed natively inside Adeck).

---

## Current Status (Implemented & Gated under Experimental Features)

Both **Bots / Adeck Daemon** and **Personal AI Vault** are implemented end-to-end and gated behind **Settings → System → Experimental Features** (`ExperimentalFeaturesSettings`, **OFF by default** until stabilized):

- **Cloud Vault & Delta Sync (private `adeck-cloud` `Server/`)**:
  - 7 user-isolated SQLAlchemy tables (`vault_sync_states`, `vault_device_syncs`, `vault_agents`, `vault_memories`, `vault_config_items`, `vault_sessions`, `vault_messages`) with Alembic migration `20261217_personal_ai_vault`.
  - Bidirectional cursor-based delta sync (`POST /api/vault/sync`) with Last-Write-Wins conflict resolution, soft-delete tombstones, mandatory secret redaction (`<redacted>`), and unified cross-pillar search (`GET /api/vault/search`).
- **Headless Engine (`AdeckDaemon/`)**:
  - Pure headless Rust backend (~4.9 MB single binary, zero browser Web UI) with SQLite FTS5, SSH Inject 2.0, Cron v2, Logical Agents, unified proactive `bot send`, cross-agent memory/rule projection, bidirectional cloud sync (`adeck-daemon cloud login|status|scope|sync|logout`), and CLI configuration.
- **Native macOS Client (`Desktop/Mac/`)**:
  - Native, theme-adaptive **Personal AI Vault** workspace inside the Bots window and **Settings → Bots → AI Vault**.
  - User-selectable **Cloud Upload Categories** (`Personal Memories`, `Agent Profiles`, `Portable Configs`, `Interaction Archive`) synced to both macOS and local `adeck-daemon`; unchecked categories remain strictly local and are never uploaded.

---

## Planned Milestone: Unified Account Federation (Google & GitHub OAuth)

> Status: **Planned (not yet implemented)**

### 1. Target Capabilities

- Support **Google** and **GitHub** OAuth 2.0 / OIDC login alongside existing username/password accounts across **Adeck Mac**, **Adeck iOS**, and **`adeck-daemon` CLI**.
- Reuse the existing revocable `LoginSession` Bearer Token architecture so downstream Remote Access, Bots, and Personal AI Vault APIs require zero protocol changes.
- Support linking multiple identities (Google + GitHub + password) to a single `User` record without duplicating personal AI assets.

### 2. Server-Side Design (`Server/`)

- **Schema Migration**:
  - Extend `users` with optional `email` (unique index), `display_name`, `avatar_url`, and nullable `password_hash` (for OAuth-only users).
  - Add `user_identities` (`id`, `user_id`, `provider` in `['google', 'github']`, `provider_subject` unique per provider, `email`, `email_verified`, `created_at`).
  - Add short-lived `oauth_auth_states` (5-minute TTL, CSRF `state`, PKCE verifier, `platform`, `device_name`, `redirect_mode`, one-time `exchange_code`).
- **Endpoints (`/api/auth/oauth/*`)**:
  - `POST /api/auth/oauth/<provider>/start` → returns `authorize_url` and `state` (and `poll_id` for CLI mode).
  - `GET /api/auth/oauth/<provider>/callback` → exchanges provider `code` for verified profile/email, finds or creates `User` + `UserIdentity`, mints one-time `exchange_code`, and redirects to `adeck://auth/callback?code=...` (or marks CLI poll complete).
  - `POST /api/auth/oauth/exchange` → exchanges one-time `exchange_code` for a standard `LoginSession` Bearer token.
  - `POST /api/auth/identities/<provider>/link` → links Google/GitHub to an already signed-in account.
- **Environment Variables (`Server/.env`)**:
  - `PUBLIC_BASE_URL` (HTTPS domain, e.g., `https://api.adeck.dev`)
  - `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`
  - `GITHUB_CLIENT_ID`, `GITHUB_CLIENT_SECRET`

### 3. Client Flows (Zero Third-Party Auth SDKs)

- **Adeck Mac & iOS**:
  - Register custom URL scheme `adeck://` in macOS and iOS `Info.plist`.
  - Launch system-native `ASWebAuthenticationSession` against `/api/auth/oauth/<provider>/start`, receive `adeck://auth/callback?code=...`, and exchange for a `LoginSession` token stored in existing `RemoteCredentialStore`.
- **`adeck-daemon` CLI (Headless Linux / SSH)**:
  - `adeck-daemon cloud login --provider google|github` prints the authorization URL and polls until confirmed in any browser, saving the revocable token to `~/.adeck/daemon/cloud.json` (`0600`).

---

## Cloud Infrastructure, Domain & Cost Estimate

### 1. Annual / Monthly Cost Breakdown (Early Stage, up to ~1,000 Active Users)

| Component | Recommended Option | Estimated Cost | Notes |
| :--- | :--- | :--- | :--- |
| **Google / GitHub OAuth APIs** | Official OAuth 2.0 / OIDC (`openid email profile`) | **¥0 / yr** | Free with basic profile/email scopes; Google public rollout requires free OAuth branding/privacy review (~3–7 days). |
| **Domain Name** | `.com` / `.app` / `.dev` via Cloudflare Registrar (at-cost) | **¥75–¥105 / yr** | `.ai` costs ~¥550/yr (optional later). Can reuse an existing domain via `api.<domain>` at ¥0. |
| **HTTPS / TLS & DNS** | Let's Encrypt (Certbot auto-renew) + Cloudflare Free | **¥0 / yr** | Required for Google OAuth callbacks (Google forbids bare IP / plain HTTP production callbacks). |
| **Cloud Compute + DB** | Overseas 2C2G/2C4G VPS (Hong Kong / Singapore / Tokyo) OR reuse existing Mainland China VPS | **¥300–¥700 / yr** (overseas) or **¥0** (reuse) | Personal AI Vault data is compact text/JSON (a few GB/yr for ~1,000 users). |
| **Offsite Encrypted Backups** | Cloudflare R2 Free Tier (10 GB/mo, zero egress fee) | **¥0 / yr** | Scheduled encrypted database dumps. |
| **Email OTP (Optional Future)** | Resend Free Tier (3,000 emails/mo) | **¥0 / yr** | If email verification-code login is added later. |

### 2. Critical Network Constraint (Mainland China IP vs. Google OAuth)

The current production host uses a Mainland China IP:
- **Server-to-server Google token exchange** (`oauth2.googleapis.com/token`) is blocked directly from Mainland China IPs, and `github.com` can experience intermittent latency.
- **ICP Filing**: Binding a public domain directly to a Mainland China IP requires ICP filing (free, ~1–3 weeks).

### 3. Deployment Route Options (Decide Before Enabling OAuth)

- **Route A (Recommended — ~¥400–¥750/yr total)**: Register a `.com` / `.app` domain (~¥80/yr) + provision one Hong Kong / Singapore / Tokyo 2C2G lightweight VPS (~¥25–¥50/mo) behind Cloudflare Free. No ICP filing required; direct low-latency access to both Google and GitHub OAuth; serves domestic and international users cleanly.
- **Route B (~¥80/yr total)**: Keep the existing Mainland China VPS, complete ICP filing for the domain, and use a free-tier Cloudflare Worker solely to proxy OAuth token exchange calls. Lower cost, slightly more moving parts.
- **Route C (Domestic-first phased rollout)**: Launch **GitHub + Email OTP** first, deferring Google OAuth until switching API hosting to a Hong Kong / Singapore node.

---

## Upcoming Platform Phases

- **Phase 4 — iOS Personal AI Vault**: Add a read/search & Pending Review inbox view inside `Mobile/iOS/` consuming `/api/vault/*` with the existing mobile session token.
- **Phase 5 — Domain + HTTPS + Google/GitHub OAuth Federation**: Execute the chosen deployment route above, migrate `Server/` to HTTPS domain, and ship OAuth login on `Server/`, Mac, iOS, and `adeck-daemon` CLI.
- **Phase 6 — Stabilize & Graduate from Experimental Features**: Harden multi-device conflict UX, add optional client-side end-to-end encrypted secret sync, and promote Bots / Adeck Daemon + Personal AI Vault out of Experimental Features.
