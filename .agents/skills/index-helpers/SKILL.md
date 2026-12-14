---
name: index-helpers
description: Scan utility files for public helper functions and update .agents/helpers.md
---

Scan `src/*.zig` (plus `src/commands/common.zig`, excluding other `src/commands/*.zig`, `src/libzicl.zig` C exports, `src/test_runner.zig`, `src/root.zig`, and `src/repl.zig`) for public helpers (`pub fn`).

Read `.agents/helpers.md` and sync it against the codebase:
- Add missing public helpers; fix renamed/moved entries; remove deleted ones.
- Keep entries concise: group closely related siblings on one line, use short phrases (5-15 words), and omit repetitive `.asHead` boilerplate (noted once per section).
- Ensure `AGENTS.md` links to `.agents/helpers.md`.
