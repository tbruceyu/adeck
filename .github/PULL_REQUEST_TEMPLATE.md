## Summary

- Briefly describe the motivation and key changes in this PR.

## Related Issue

- Closes #

## Testing & Verification

- [ ] `python3 .agents/scripts/check-sensitive-leaks.py` passes
- [ ] `python3 .agents/scripts/check-code-boundaries.py` passes
- [ ] `.agents/scripts/check-localizations.sh` passes (if user-visible copy changed)
- [ ] `cargo test --manifest-path AdeckDaemon/Cargo.toml --workspace` passes (if Rust changed)
- [ ] `ADECK_OPEN_SOURCE_BUILD=1 swift test --package-path Desktop/Mac/AdeckKit` passes (if Swift changed)

## Notes for Reviewers

- Mention any architecture trade-offs, screenshots, or follow-ups.
