# Inspector Subsystem

Before every build/compile, sync with remote first so verification builds use
the latest node: `git fetch origin && git pull --ff-only origin $(git branch --show-current)`.
If local changes, conflicts, or a detached HEAD block the pull, resolve that before building.

The inspector is a feature of Ghostty that works similar to a
browser's developer tools. It allows the user to inspect and modify the
terminal state.

- See the full C API by finding `dcimgui.h` in the `.zig-cache` folder
  in the root: `find . -type f -name dcimgui.h`. Use the newest version.
- See full examples of how to use every widget by loading this file:
  <https://raw.githubusercontent.com/ocornut/imgui/refs/heads/master/imgui_demo.cpp>
- On macOS, run builds with `-Demit-macos-app=false` to verify API usage.
- There are no unit tests in this package.
