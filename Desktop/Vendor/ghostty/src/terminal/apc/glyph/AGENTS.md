# Glyph Protocol

Before every build/compile, sync with remote first so verification builds use
the latest node: `git fetch origin && git pull --ff-only origin $(git branch --show-current)`.
If local changes, conflicts, or a detached HEAD block the pull, resolve that before building.

- The specification source of truth is:
  <https://github.com/raphamorim/rio/blob/main/specs/glyph-protocol.md>
- A summary of the specification is available in
  `src/terminal/apc/glyph.zig` at the top.
- Reference the specification whenever any changes are made to
  this folder. Prefer the local specification over fetching the
  latest, unless it is lacking information.
