<p align="left">
  <a href="./README.md">← Adeck README</a> · <a href="./README.zh-CN.md">简体中文</a> · <a href="./docs/self-hosted-relay.md">Self-Hosted Relay</a>
</p>

# Security Policy

## Supported Versions

Security fixes are applied to the latest stable release on `main`.

| Version | Supported |
| --- | --- |
| `0.3.x` (latest) | Yes |
| `< 0.3.0` | No — please upgrade to the latest release |

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues or discussions.**

If you discover a security issue in Adeck (including macOS desktop, `AdeckDaemon`, `adeck-gateway`, E2EE v2 remote access, SSH reverse-RPC channels, Sparkle update verification, or iOS companion):

1. Use **GitHub Private Vulnerability Reporting** on this repository (`Security → Advisories → Report a vulnerability`), **or**
2. Contact the maintainer directly via the security contact listed on [https://adeck.dev/support](https://adeck.dev/support).

Please include:

- A clear description of the vulnerability and potential impact
- Affected component(s) and version / commit hash
- Minimal reproduction steps or a proof-of-concept
- Any suggested mitigation or patch (optional)

## Response Expectations

- We aim to acknowledge reports within **72 hours**.
- Once confirmed, we will coordinate a fix and release timeline with you before public disclosure.
- Please allow reasonable time for a patched release before publishing exploit details.

## Security Architecture Highlights

- **Local Daemon IPC**: Authenticated loopback/Unix-domain-socket endpoints with strict peer verification; cloud session endpoints are never exposed on TCP listeners.
- **Remote Access**: End-to-end encrypted (`device_e2ee_v2`, dual-DH + AES-256-GCM + TOFU key pinning) over WebRTC P2P or an opaque zero-knowledge splice relay (`adeck-gateway`).
- **Release Distribution**: macOS Release builds are Developer ID signed, hardened-runtime enabled, Apple-notarized, and Sparkle updates are verified with Ed25519 (`SUPublicEDKey`).
