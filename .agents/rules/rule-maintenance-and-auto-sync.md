# Automatic Rule Maintenance & Post-Change Sync

Repository rules (`.agents/rules/*.md`, `Rules/*.md`, `AGENTS.md`, `Desktop/AGENTS.md`,
`.cursor/rules/*.mdc`) and living specs (`docs/*.md`) MUST evolve alongside the
codebase rather than drifting stale after changes land.

**After every completed feature, UX refinement, bug fix, or architectural
change — before committing — you MUST run the rule-sync check and update every
impacted rule in the SAME commit.**

---

## 1. Single Source of Truth

- **Rule Registry**: `.agents/rules/registry.json` (maps every rule/spec to its
  `watched_globs`, `update_triggers`, and `mirrors`)
- **Rule-Sync Gate & Index Sync Tool**: `.agents/scripts/check-rules-sync.py`
- **Auto-Generated Rule Index**: `Rules/README.md` (`<!-- BEGIN:AUTO-RULES-INDEX -->`
  … `<!-- END:AUTO-RULES-INDEX -->`, synced from `.agents/rules/registry.json`)
- **Pipeline Integration**:
  - `./Testing/pipeline/run.sh --stage fast` automatically runs `S-GATE-RULE-SYNC`
    (`python3 .agents/scripts/check-rules-sync.py --check-index`) and
    `S-GATE-CODE-BOUNDARIES` (`python3 .agents/scripts/check-code-boundaries.py`).
  - `./Testing/pipeline/run.sh --diff origin/main` automatically runs test-case
    impact (`check-case-sync.py`), rule impact (`check-rules-sync.py --diff origin/main`),
    and the static code-boundary baseline gate (`check-code-boundaries.py`).
  - `.agents/skills/macos-verifier/scripts/verify.sh fast` also validates rule
    sync (`--rules`).

Never leave an unregistered rule file under `.agents/rules/` or `Rules/`, and
never duplicate conflicting copies of the same rule across files.

---

## 2. Mandatory Post-Change Rule Update Loop (Before Every Commit)

After implementing and validating any code change:

1. **Detect impacted rules from your diff**:
   ```bash
   python3 .agents/scripts/check-rules-sync.py --diff origin/main
   ```
   (This also runs automatically when you run `./Testing/pipeline/run.sh --diff origin/main`.)
2. **Review each impacted rule against its `update_triggers`**:
   Update the corresponding rule file(s) and any listed `mirrors` in the **same
   commit** whenever your change:
   - Introduces or changes a UX/interaction convention (for example, shortcut
     tooltip formatting, keyboard routing, focus behavior, window chrome,
     disambiguation, or empty/error states).
   - Adds, renames, or migrates a canonical helper, store, or Single Source of
     Truth (`GlobalStatusStore`, `ShortcutTooltipFormatter`,
     `AgentSessionTitleStore`, `AdeckSettingsRegistry`, `WincEditorView`, etc.).
   - Changes an Agent capability, CLI flag/contract, `+ctl` / HookServer /
     AdeckDaemon / Bots / Remote-Access protocol, or session-restore/auto-resume policy.
   - Fixes a user-reported bug caused by an uncodified invariant or edge case
     that future agents could easily regress.
   - Adds, renames, or removes a build/deploy/test command, script, or artifact
     path.
   - Reflects an explicit user correction or stated product preference.
3. **Skip rule edits ONLY for pure internal refactors**:
   If a change touches watched source files strictly for internal cleanup with
   zero change to invariants, UX contracts, canonical APIs, or workflows, keep
   rules crisp and high-signal (never append noisy changelog prose).
4. **Keep the registry and generated index in sync**:
   Whenever you add, rename, remove, or re-scope a rule file:
   - Update `.agents/rules/registry.json` (`path`, `watched_globs`,
     `update_triggers`, `mirrors`, `updated_at`).
   - Run `python3 .agents/scripts/check-rules-sync.py --sync-index` to refresh
     `Rules/README.md` automatically.
   - Run `python3 .agents/scripts/check-rules-sync.py --check-index` and confirm
     `PASS` (zero orphan rules, zero broken cross-references, index up to date).

---

## 3. Quality Standards for Rule Updates

- **Concise & actionable**: State concrete invariants, exact canonical symbol or
  file names, and verifiable checks — avoid vague slogans.
- **Single home, thin pointers**: Put detailed mechanics in the owning
  `.agents/rules/<topic>.md` or `Rules/<topic>.md` file; keep `AGENTS.md`,
  `Desktop/AGENTS.md`, and `.cursor/rules/*.mdc` as concise summaries pointing to
  the canonical rule.
- **Verify every link and glob**: Never leave a broken rule/source path,
  zero-match dead glob, overly broad glob (>60 files without `allow_broad_glob`),
  or forbidden `git add -A`/`.` instruction in `.cursor/rules/`
  (`check-rules-sync.py` enforces all of these automatically).
