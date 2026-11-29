# BootWeaver contributor guide

BootWeaver is a Claude Code plugin that runs smartphone bootloaders on QEMU as the original binaries, from the first
boot stage to early kernel execution. Run behaviour is specified by the agent prompts (`agents/`), the predefined rules
(`rules/`) and the orchestration workflow (`workflows/orchestration.js`).

## Layout

```
.claude-plugin/              plugin and marketplace manifests
skills/                      commands: init, start, status, export
agents/                      firmware-analyzer, supervisor, fault-classifier, machine-file-fixer,
                             boot-flow-fixer, early-kernel-fixer, verifier
workflows/orchestration.js   iteration loop; stops that agents cannot overturn
rules/ profiles/             predefined rules and SoC search hints (never values)
scripts/                     env/ analysis/ build/ run/ repair/ verify/ records/ lib/
templates/ examples/         emulator templates and two reference emulators (GPL-2.0-or-later)
tests/                       run_all.sh, parts/*.sh, workflow_sim/, uart_harness_test.py
```

## Test and lint

```
make test    # fake QEMU and synthetic agents; no firmware needed
make lint    # ruff, shellcheck, workflow syntax, py_compile
```

## Contract literals

Scripts, the verifier and tests match these strings byte for byte. Never reword them.

| Contract literals that scripts and tests match | Matched by |
|---|---|
| `Target` · `Reason` · `Method` · `Side effects` · `Known side effects` (bypass-ledger fields), `Meta` (meta line) | `check_repair.sh`, `provenance/bypass_records.py`, `revert_repair.sh` |
| `kind` · `mark` · `scope` · `derivation` · `basis` (meta-line keys) | `provenance/bypass_records.py` (called by `check_repair.sh`) |
| `(none recorded)` (empty-record marker) | `provenance/bypass_records.py`, `orchestration.js` |
| `## Boot Hangs` (heading), `Signature` (header cell), `Change to try` (column) | `count_new_findings.py`, `rotate_analysis.py`, `orchestration.js` |
| `### Iteration N re-analysis` (re-analysis subsection) | `count_new_findings.py`, `rotate_analysis.py`, `orchestration.js` |
| `undetermined` (underived-cell marker) | `provenance/analysis_facts.py`, `boot_stages.py`, `verify.py`, `orchestration.js` |
| `Address windows` (address-window table) | `provenance/analysis_facts.py`, `rotate_analysis.py`, `verify.py`, `orchestration.js` |
| `VERIFIED (provenance checks passed)` · `N verification bypasses` · `verify_ok: reached_bypassed` (verdict phrase; failing form `UNVERIFIED (provenance checks failed)`) | `provenance/report.py`, `write_result.py`, `orchestration.js` |
| `early-kernel (verify_ok bypassed: N)` (goal label) | `orchestration.js` |
| `banner not observed` (fallback-token note) | `memory_log_observer.py`, `orchestration.js` |
| `not proven` · `firmware verification not proven` (negative test not run) | `provenance/report.py`, `verify.py`, `orchestration.js` |
| `Bypass withdrawn` (revert entry heading) | `revert_repair.sh`, `orchestration.js` |

## Coding style

- English everywhere. No comment by default; keep only a one-line file header and short notes where code alone is
  unreadable (register meaning, a non-obvious QEMU constraint). No history, status or provenance notes.
- Full, role-revealing names in the paper's vocabulary (boot hang, iteration, emulator, bypass record, execution state).
- Python: PEP 8, type hints on public functions, `argparse` with `--help`, `def main() -> int` with `sys.exit(main())`,
  `pathlib`; shared helpers in `scripts/lib/common.py`.
- Shell: `set -euo pipefail` where safe, a `usage()` function, named functions.
- Output to the user is concise English: `[bootweaver] <phase>: <message>`; every `BLOCKED_*` line names the next action.
- Emulator values are derived from the target firmware. Every difference from real hardware is a bypass record with the
  four fields above and an optional meta line, e.g. `- Meta: kind=P; mark=F,L; scope=A; derivation=semi`.
- C sources linked into QEMU start with `/* SPDX-License-Identifier: GPL-2.0-or-later */`.
