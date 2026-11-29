---
name: status
description: Show every BootWeaver workspace in one table - execution goal, iterations, reached milestone, provenance verdict and stop reason - or one workspace in detail.
argument-hint: "[workspace]"
disable-model-invocation: true
---

You report BootWeaver progress. Read only; change nothing.

```
/bootweaver:status [workspace]
```

Output to the user is concise English. Print lines as `[bootweaver] status: <message>` around the table.

## Sources

`WORKROOT=<cwd>/bootweaver/workspaces`; each `<id>/` is one workspace. `<WORKROOT>/.active` names the active one
(`start` writes it. If absent, mark no workspace active).

Read `RESULT.md` first: the workflow writes it at the end of verification and at every stop, with the goal,
milestone states and evidence paths, the provenance verdict with its verification-bypass count, and the applied
changes. When it is missing (a run still in progress, or one that ended before the workflow wrote it), fall back to:

| File | What |
|---|---|
| `INPUT.md` | `model`, `build`, `target` (the execution goal), `arch`, `bl_surface`, `soc_family`. Missing slot: use the workspace name `<model>_<build>` and the `Execution goal` row of the `ITERATIONS.md` header, and say it was a fallback |
| `iterations.jsonl` | iteration count, best milestone, changes tried (`change_key`) |
| `metrics.jsonl` | elapsed time and tokens |
| `blockers.jsonl` | stop reason |
| `VERIFICATION.md`, `provenance_report.json` | verdict and `verify_bypass` |
| `JOURNAL.md` | time of the last session |
| `.bootweaver_version` | plugin version that created the workspace (`no marker` if absent) |

## All workspaces (no argument)

```
[bootweaver] status: workspaces in <cwd>/bootweaver/workspaces

| Workspace | Goal | Iterations | Reached | Verdict | Stop | Last |
|---|---|---|---|---|---|---|
| * SM-A136U_... (active) | early-kernel | 52 | early_kernel | VERIFIED · 5 verification bypasses | - | 10-05 18:40 |
|   SM-G977N_... | bootloader | 18 | shell | VERIFIED | - | 08-20 15:02 |
|   SM-X_... | early-kernel | 31 | storage_up | not measured | EXHAUSTED | 08-20 09:11 |

Next: /bootweaver:start (resume the active workspace) · /bootweaver:status <workspace> (detail) · /bootweaver:export <workspace>
```

- **Reached**: the highest milestone RESULT.md marks `reached` or `reached_bypassed`.
- **Verdict**: `VERIFIED` (checks 3/3), meaning all three provenance checks passed, or `UNVERIFIED (<failed checks>)`; `not measured` when
  verification did not run. Always add the verification-bypass count when it is above 0, and read the reach as
  `early-kernel (verify_ok bypassed: N)`. `VERIFIED` means the console came from the firmware, not that the goal was
  reached.
- **Stop**: the `BLOCKED_*` or `EXHAUSTED` code, `-` if none. A stop is an incomplete run that resumes with
  `/bootweaver:start`.

## One workspace (`/bootweaver:status <workspace>`)

- goal, milestone table with evidence paths (from RESULT.md)
- provenance verdict, verification-bypass count and signals, negative-image test result (`not proven` when it did not run)
- applied changes by category (substitution, patch, bypass) with the link to `emulator/bypass_records.md`
- iteration count and the last five iterations (execution state, boot hang, fixer, effect) from `iterations.jsonl`
- elapsed time and tokens from `metrics.jsonl`
- whether `artifact/` exists, and the reproduce commands from RESULT.md

## Honesty

- A missing file is `not run`; never fill it in.
- A goal whose last milestone is not reached is `incomplete`; give the reached milestone as it is.
- Many iterations are not a problem by themselves; only `stop_conditions.py` decides a stop.
