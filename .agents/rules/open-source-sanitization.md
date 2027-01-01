# Open-Source Privacy, Secret Hygiene & Sanitization

Adeck is an open-source repository. Every committed file
(source code, unit tests, fixtures, scripts, documentation, and agent rules)
MUST be free of secrets, personal data, and employer/internal environment
details.

## Mandatory Requirements

1. **Never commit secrets, credentials, or local environment files**:
   - Never commit private keys, API tokens, OAuth secrets, `.env` files,
     signing certificates (`.p8`, `.p12`, `.pem`, `.key`, `.mobileprovision`),
     local Xcode signing configs (`LocalSigning.xcconfig`), local device
     overrides (`Mobile/iOS/Config/LocalDevice.env`), local Git identity files
     (`.gitconfig`), or local workspace metadata (`.adeck/`).
   - Keep real secrets and machine-/developer-specific settings (real device
     names, UDIDs, signing teams, personal paths) in environment variables,
     platform secure storage, or gitignored local config files, and commit only
     `.example` templates with generic placeholders.
   - Keep `DEVELOPMENT_TEAM = ""` on open-source Xcode targets so external
     contributors can build without modifying team settings.

2. **Use canonical synthetic placeholders in all tests, fixtures, comments & docs**:
   - **Home directories & usernames**: Only use approved synthetic usernames
     such as `/Users/dev/...`, `/Users/test/...`, `/Users/alice/...`,
     `/Users/jane.doe/...`, `/home/user/...`, `/home/dev/...` — **never** a
     real macOS/Linux username or employee handle.
   - **Real names, real/personal device names, UDIDs & phone numbers**: Never
     commit real personal names (Chinese, English, or romanized/pinyin), real
     or possessive personal device names (e.g. a real person's iPhone, iPad,
     MacBook, or personal workstation hostname such as `<RealName>'s iPhone` or
     `<RealName>-MacBook`), real hardware UDIDs/serial numbers, or real phone
     numbers/emails in source code, scripts, tests, fixtures, comments, commit
     messages, or docs. Always use generic synthetic placeholders (`My iPhone`,
     `iPhone 16 Pro`, `MacBook Pro`, `devbox`, `dev.user`, `alice`, `jane.doe`,
     `you@example.com`), and keep personal defaults in gitignored local config
     files (such as `Mobile/iOS/Config/LocalDevice.env`,
     `Mobile/iOS/Config/LocalSigning.xcconfig`, `.adeck/`, or `.gitconfig`).
   - **Personal files**: Never copy real chat/messenger container paths
     (e.g., WeChat/Messages attachment paths) or real personal document titles
     into tests or fixtures.
   - **Domains, Git hosts & package registries**: Only use public hosts
     (`github.com`, `gitlab.com`, `bitbucket.org`) or RFC 2606 example domains
     (`example.com`, `git.example.com`, `npm.example.com`). Never commit
     internal corporate domains, private package registries, or internal repo
     slugs.
   - **IP addresses & cloud hostnames**: Use RFC 5737 documentation IPs
     (`192.0.2.x`, `198.51.100.x`, `203.0.113.x`), loopback (`127.0.0.1`), or
     minimal synthetic `10.0.0.x` examples with generic hostnames (`devbox`,
     `vm-devbox-01`). Never commit real internal datacenter IPs, instance IDs,
     or mount paths.
   - **Internal developer tools**: Do not reference employer-internal build,
     lint, or device-farm tooling in repository rules, scripts, or project
     files. Keep machine-local workflows in user-level configuration outside
     the repository.

3. **Run the automated leak-prevention gate before committing**:
   - Run `python3 .agents/scripts/check-sensitive-leaks.py` (or
     `python3 .agents/scripts/check-sensitive-leaks.py --staged` for staged
     changes). It is also executed automatically by
     `./Testing/pipeline/run.sh --diff origin/main` and `--stage fast`
     (`S-GATE-SENSITIVE-LEAKS`).
   - Developers may optionally create a gitignored `.sensitive-patterns.local`
     file at the repository root (one regex per line; `#` for comments) to
     block machine-specific or employer-specific terms locally without
     committing those terms to the repository.

## Why

- Prevents accidental disclosure of personal files, colleague usernames,
  internal infrastructure, or credentials in public commits and Git history.
- Enforces deterministic, zero-maintenance placeholder hygiene across all human
  and AI-agent contributions.
