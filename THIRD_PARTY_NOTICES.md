# Third-Party Notices & Open-Source Software Usage Requirements

This document defines the licensing boundaries, third-party attributions, and
compliance requirements for using, redistributing, and contributing to Adeck.

---

## 1. Adeck License Summary (`Apache-2.0`)

- **License**: [Apache License, Version 2.0](LICENSE)
- **SPDX Identifier**: `Apache-2.0`
- **Classification**: OSI-approved permissive open-source license.
- **Permissions**: Free to use, copy, modify, merge, publish, distribute,
  sublicense, and sell, with an express patent grant (`LICENSE` §3).
- **Conditions (`LICENSE` §4)**: Retain copyright, patent, trademark, and
  attribution notices, include a copy of `LICENSE` and a readable copy of
  [`NOTICE`](NOTICE) in distributions, and carry prominent modification notices
  on changed files.
- **Mixed-license boundary**: `Apache-2.0` applies **only** to Adeck's own
  original code, documentation, and assets. Upstream/vendored open-source
  components keep their own licenses and notices unmodified.

---

## 2. Requirements for Users, Forks & Redistributors

If you copy, modify, bundle, or redistribute Adeck (in source or binary form),
you **must** comply with both Adeck's `LICENSE` and every applicable third-party
license:

1. **Preserve Adeck License & Notices (`Apache-2.0` §4)**:
   - Include a copy of the root [`LICENSE`](LICENSE) and a readable copy of
     [`NOTICE`](NOTICE) in all source and binary distributions.
   - Retain all copyright, patent, trademark, and attribution notices, and
     carry prominent modification notices on any files you modify.

2. **Preserve Ghostty Attribution (MIT License)**:
   - Retain [`Desktop/Vendor/ghostty/LICENSE`](Desktop/Vendor/ghostty/LICENSE)
     and [`Desktop/Vendor/ghostty/NOTICE`](Desktop/Vendor/ghostty/NOTICE) in all
     copies or substantial portions containing Ghostty code.
   - Do not represent your distribution as affiliated with, sponsored by, or
     endorsed by Ghostty or Mitchell Hashimoto.

3. **Comply with Apache License 2.0 for Winc (`Desktop/Vendor/winc/` & `Desktop/Vendor/winc-embed/`)**:
   - Provide a copy of the Apache License 2.0
     ([`Desktop/Vendor/winc/LICENSE`](Desktop/Vendor/winc/LICENSE)).
   - Retain all copyright, patent, trademark, and attribution notices from Winc.
   - Carry prominent modification notices on any Winc files you modify
     (Apache 2.0 §4(b)).
   - Include a readable copy of Winc's `NOTICE` attribution (reproduced in root
     [`NOTICE`](NOTICE) and [`Desktop/Vendor/winc/NOTICE`](Desktop/Vendor/winc/NOTICE))
     in your source, documentation, or application third-party notices display
     (Apache 2.0 §4(d)).
   - Do not use "Winc" or "DEEIX AI" trademarks except as required for
     describing origin and reproducing `NOTICE` (Apache 2.0 §6).

4. **Comply with SIL Open Font License 1.1 (Bundled Fonts)**:
   - Retain all `*-OFL.txt` license files alongside bundled fonts in
     `Mobile/iOS/AdeckMobile/Resources/OrcaTerminal/fonts/`.
   - Do **not** sell the font software by itself.
   - Do **not** use any Reserved Font Name for a modified version of a bundled
     font unless explicitly permitted by its copyright holder.
   - Modified versions of OFL fonts must remain under SIL OFL 1.1.

5. **Preserve MIT & BSD-3-Clause Notices (SwiftPM, xterm.js, Rust Crates)**:
   - Retain upstream copyright and permission notices for xterm.js, Sparkle,
     Yams, Nuke, WebRTC, and linked Rust crates in binary and source
     distributions.
   - For BSD-3-Clause components (such as WebRTC), do not use the names of the
     copyright holders or contributors to endorse or promote derived products
     without prior written permission.

6. **Trademarks & Third-Party Product Names**:
   - Neither `Apache-2.0` nor upstream open-source licenses grant trademark
     rights. "Adeck", "Ghostty", "Winc", and third-party AI CLI names (such as
     Claude, Codex, Gemini, Cursor, OpenCode, etc.) remain the trademarks of
     their respective owners.

---

## 3. Requirements for Contributors & Maintainers

Anyone adding, vendoring, or updating open-source software in Adeck **must**
follow these rules:

1. **License Compatibility Policy**:
   - **Permitted licenses**: Permissive open-source licenses compatible with
     `Apache-2.0`, including `MIT`, `Apache-2.0`, `BSD-2-Clause`,
     `BSD-3-Clause`, `ISC`, `Zlib`, `BSL-1.0`, `Unlicense`/`CC0-1.0`, and
     `OFL-1.1` (for font assets only).
   - **Prohibited / Incompatible licenses**:
     - Strong copyleft licenses (`GPL-2.0`, `GPL-3.0`, `AGPL-3.0`) and
       statically linked `LGPL` dependencies are **strictly prohibited** in
       order to keep Adeck permissively distributable under `Apache-2.0`.
     - Unlicensed ("all rights reserved") code, scraped code without clear
       provenance, or non-commercial-only dependencies must **not** be added.
   - **Mixed-license adapters**: Keep thin upstream adapters (such as
     `Desktop/Vendor/winc-embed/` under `Apache-2.0` and `Desktop/Vendor/ghostty/`
     under `MIT`) under their upstream-compatible permissive licenses; do not
     relicense upstream third-party code.

2. **Never Strip Upstream Notices**:
   - When vendoring or patching third-party files, preserve all original
     copyright headers, `LICENSE` files, `NOTICE` files, and SPDX tags.
   - Keep `Desktop/Vendor/winc/` as a pristine git submodule pointing to
     upstream; place Adeck-specific bridge code in `Desktop/Vendor/winc-embed/`.

3. **Keep Notices & Manifests Synchronized**:
   - Whenever adding, upgrading, or removing a vendored component, bundled font,
     SwiftPM dependency, or major dependency family, update both [`NOTICE`](NOTICE)
     and the inventory table below in the same commit.
   - New Adeck-original Rust crates under `AdeckDaemon/` and
     `Desktop/AdeckDeskCore/` must inherit `license.workspace = true`
     (`Apache-2.0`).
   - For newly created Adeck-original source files that carry license headers,
     use the standard SPDX identifier:
     ```text
     SPDX-License-Identifier: Apache-2.0
     ```

4. **Dependency License Audits**:
   - Periodically audit transitive dependencies before public releases:
     - Rust (`AdeckDaemon/`, `Desktop/Vendor/winc-embed/`): inspect
       `Cargo.lock` (e.g., via `cargo deny check licenses` or `cargo about`) to
       ensure zero GPL/AGPL crates enter the dependency tree.
     - SwiftPM (`Desktop/Mac/`, `Mobile/iOS/`): review `Package.resolved` files
       on every package addition or major upgrade.
     - Zig (`Desktop/Vendor/ghostty/`): review `build.zig.zon` when syncing
       upstream Ghostty.

5. **Binary Distribution Compliance**:
   - Public macOS (`.app` / `.dmg`) and iOS releases should make `LICENSE`,
     `NOTICE`, and `THIRD_PARTY_NOTICES.md` accessible to end users (in the
     release archive, repository release notes, or application documentation).

---

## 4. Third-Party Component Inventory

### Vendored / Embedded Source & Engines

| Component | Path | Upstream | License | Notes |
| --- | --- | --- | --- | --- |
| Ghostty | `Desktop/Vendor/ghostty/` | https://github.com/ghostty-org/ghostty | MIT | Terminal emulation core (`GhosttyKit.xcframework`); upstream MIT `LICENSE` and `NOTICE` retained in full |
| Winc | `Desktop/Vendor/winc/` | https://github.com/DEEIX-AI/Winc | Apache-2.0 | Pristine git submodule for native text/code/diff/Markdown engine; upstream `NOTICE` reproduced in root `NOTICE` |
| Winc Embed Bridge | `Desktop/Vendor/winc-embed/` | Adeck (`Apache-2.0` adapter) | Apache-2.0 | Thin Rust FFI bridge wrapping Winc into `libwinc_embed.a` |
| xterm.js | `Mobile/iOS/AdeckMobile/Resources/OrcaTerminal/xterm-engine.*` | https://github.com/xtermjs/xterm.js | MIT | Embedded mobile WebView terminal renderer |

### Bundled Font Software (iOS Terminal Resources)

| Font | Path | Upstream | License |
| --- | --- | --- | --- |
| Fira Code | `Mobile/iOS/AdeckMobile/Resources/OrcaTerminal/fonts/FiraCode-*` | https://github.com/tonsky/FiraCode | SIL OFL 1.1 (`FiraCode-OFL.txt`) |
| Geist Mono | `Mobile/iOS/AdeckMobile/Resources/OrcaTerminal/fonts/GeistMono-*` | https://github.com/vercel/geist-font | SIL OFL 1.1 (`GeistMono-OFL.txt`) |
| JetBrains Mono | `Mobile/iOS/AdeckMobile/Resources/OrcaTerminal/fonts/JetBrainsMono-*` | https://github.com/JetBrains/JetBrainsMono | SIL OFL 1.1 (`JetBrainsMono-OFL.txt`) |
| Noto Sans Symbols 2 | `Mobile/iOS/AdeckMobile/Resources/OrcaTerminal/fonts/NotoSansSymbols2-*` | https://github.com/notofonts/symbols | SIL OFL 1.1 (`NotoSansSymbols2-OFL.txt`) |
| Symbols Nerd Font Mono | `Mobile/iOS/AdeckMobile/Resources/OrcaTerminal/fonts/SymbolsNerdFontMono-*` | https://github.com/ryanoasis/nerd-fonts | SIL OFL 1.1 (`SymbolsNerdFontMono-OFL.txt`) |

### Swift Package Dependencies

| Package | Used By | Upstream | License |
| --- | --- | --- | --- |
| Sparkle | `Desktop/Mac/` (`Adeck.xcodeproj`, `AdeckKit`) | https://github.com/sparkle-project/Sparkle | MIT |
| Yams | `Desktop/Mac/AdeckKit/` | https://github.com/jpsim/Yams | MIT |
| Nuke | `Mobile/iOS/` | https://github.com/kean/Nuke | MIT |
| WebRTC (`stasel/WebRTC`) | `Mobile/iOS/` | https://github.com/stasel/WebRTC | BSD-3-Clause |

### Rust Direct Dependencies (`AdeckDaemon/` & `Desktop/Vendor/winc-embed/`)

Direct workspace dependencies declared in `AdeckDaemon/Cargo.toml` and
`Desktop/Vendor/winc-embed/Cargo.toml` (including `tokio`, `tokio-stream`,
`tokio-tungstenite`, `axum`, `reqwest`, `serde`, `serde_json`, `toml`, `clap`,
`chrono`, `uuid`, `anyhow`, `thiserror`, `tracing`, `tracing-subscriber`,
`rusqlite`, `webrtc`, `aes-gcm`, `hkdf`, `hmac`, `sha2`, `x25519-dalek`,
`rand_core`, `subtle`, `zeroize`, `base64`, `bytes`, `futures-util`, `hex`,
`libc`, `ropey`, `unicode-width`) are used under permissive open-source
licenses (`MIT`, `Apache-2.0`, `BSD-3-Clause`, `ISC`, or dual `MIT OR Apache-2.0`).
Exact locked versions are recorded in `AdeckDaemon/Cargo.lock` and
`Desktop/Vendor/winc-embed/Cargo.lock`.

---

*Disclaimer: This document provides operational compliance guidance and is not
formal legal advice.*
