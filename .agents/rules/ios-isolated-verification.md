# Isolated iOS Build & Runtime Verification

All iOS build, UI, and end-to-end verification in this repository MUST run
against an isolated Debug build and never disrupt the user's installed macOS
app (`/Applications/Adeck.app`).

## Mandatory Requirements

- **Build cleanly for generic arm64 iOS Simulator**:
  - Compile the `arm64` iOS simulator `.app` bundle without booting heavy GUI
    simulators unnecessarily:
    ```bash
    cd Mobile/iOS
    xcodebuild -project AdeckMobile.xcodeproj \
      -scheme AdeckMobile \
      -configuration Debug \
      -destination 'generic/platform=iOS Simulator' \
      -derivedDataPath build/sim \
      ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build
    ```
- **Keep live verification isolated & clean**:
  - Use your configured isolated local iOS runner or headless test runner (see
    local user-level tooling configuration when applicable), and release any
    temporary simulator/device session immediately upon completion, failure, or
    cancellation.
  - Pure headless Swift Testing unit tests (`xcodebuild test
    -only-testing:AdeckMobileTests`) may run directly to verify unit logic.
- **Pair with an isolated Debug Mac when testing remote flows**:
  - When verifying iOS + Mac remote access or AdeckDaemon/Bots flows
    synchronously, run the isolated Debug macOS build (`out/mac/Adeck.app`,
    `dev.adeck.mac.debug`) and never disrupt `/Applications/Adeck.app`.

## Why

- Keeps iOS verification reproducible across contributors while allowing
  machine-local simulator/device runners to stay configured outside the public
  repository.
