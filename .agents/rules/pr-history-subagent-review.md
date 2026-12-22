---
trigger: always_on
description: "Mandatory read-only subagent PR-history and strategy review before proposing, roadmapping, or implementing non-trivial changes in ORNL/oscar and its submodules."
---

# Standard Practice: Subagent PR-History & Strategy Reflection Gate

Before **proposing a strategy, adding an item to `docs/ARCHITECTURAL_ROADMAP.md` or GitHub Issues, or editing code** for any non-trivial architectural change, optimization, refactor, schema/format/API/CLI change, performance fix, dependency major upgrade, or security/operational change in `ORNL/oscar` or any of its 9 linked repositories:

1. **Delegate an independent, skeptical, read-only subagent review first** (Role: `PR History & Strategy Reviewer`; use a read-only research subagent for local `git log` / `git log -S` / `git log -L` / codebase archaeology, or a strictly non-mutating subagent when GitHub PR/issue history via `gh pr list` / `gh pr view` or read-only live telemetry checks are needed).
2. **Require explicit evidence-backed answers (commit SHAs, PR numbers, `file:line` citations) to all six questions:**
   1. **Already solved or superseded?** Did a prior commit/PR already implement this capability or an intentional alternative?
   2. **Previously rejected, hardened against, or reverted?** Would this reopen a security boundary, cross-OS bug, schema/allowlist constraint, or 50-lane/10-year scale hazard that past PRs deliberately closed?
   3. **Product defect vs. hardware / test-harness / batch-window noise?** Is the symptom verified in OSCAR product code rather than physical host media, `oscar-regression` probe loops, `ui-endurance`, or scheduled batch windows (`HH:05`/`HH:35` Parquet seal, 15-min USB sync)?
   4. **Cross-surface blast radius:** Which synchronized surfaces must change in lockstep (Linux/Windows/macOS scripts, C/Go/Java/TypeScript, 11-locale/RTL packs, upgrade compatibility, `oscar-regression` oracles)?
   5. **Minimal / YAGNI check:** Is there an active verified need today, and would narrowing or rejecting the change leave the platform cleaner and safer?
   6. **Explicit Verdict:** `PROCEED`, `NARROW_SCOPE`, or `DO_NOT_DO`.
3. **Reflect honestly before acting:** Withdraw or narrow any proposal whenever PR history or empirical data disproves the initial hypothesis.

*(Exempt only trivial typo/copy fixes, routine version-string bumps, or read-only status checks.)*
