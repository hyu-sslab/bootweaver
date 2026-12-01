---
name: export
description: Assemble the reproduction artifact of a finished BootWeaver workspace - the emulator, the evidence and the list of applied changes - into bootweaver/artifacts/, runnable without a build.
argument-hint: "[workspace]"
disable-model-invocation: true
---

You assemble the reproduction artifact of one workspace: the emulator, the evidence and the list of applied
changes, runnable without a build.

```
/bootweaver:export [workspace]
```

- Target: the named workspace, else the active one (`bootweaver/workspaces/.active`).
- Output: `<cwd>/bootweaver/artifacts/<model>_<build>/<target>/` (one folder per execution goal).
- Print progress as `[bootweaver] export: <message>`; a refusal names its reason and the next action.
- **Always gitignored** (prebuilt QEMU and firmware: size, copyright).

Output to the user is concise English. Do not coin terms: use boot hang, iteration, bypass, milestone, derivation; keep standard terms such as fastboot, UART, MemoryRegion as they are. The Step 5 template is the output: fill it with real values.

---

**Windows (Git Bash):** write `${CLAUDE_PLUGIN_ROOT}` with forward slashes (`C:/Users/...`) and keep it in double quotes; Claude Code may hand it over with backslashes, which bash strips. The scripts cross into WSL themselves.

## Step 0 — Completion check (★ no export if incomplete)

Read `<WS>/RESULT.md` first: execution goal, milestone states with evidence paths, the provenance verdict with its
verification-bypass count, and the applied changes. Without it, read `target` from INPUT.md (else the
`Execution goal` row of the `ITERATIONS.md` header; if absent too, do not guess: say
"execution goal unknown - cannot export" and stop) and the files named below. Export only if **all three** hold:
1. **Checks 3/3 passed.** `VERIFICATION.md` says `VERIFIED (provenance checks passed)`. `UNVERIFIED`: say
   "provenance checks failed - cannot export" and stop.
2. **Target milestone reached.** Final milestone: **bootloader**=last stage entry (plus the surface, if any), **early-kernel**=`early_kernel`,
   **rootfs**=`rootfs` mounted. Confirm from console, kernel log, VERIFICATION. Not reached: say "incomplete - cannot export"
   and stop. (`kernel_handoff` is only the bootloader's jump declaration, not early-kernel's final milestone.)
3. **State the verification-bypass count.** Read the first line of `VERIFICATION.md` and `verify_bypass` in
   `provenance_report.json`. **A count above 0 does not block export**: write the count in every artifact document so the
   reach is stated honestly ("early-kernel (verify_ok bypassed: N)"). A `VERIFICATION.md` without the count is not complete.

If complete: `bash <PLUGIN>/scripts/records/journal.sh <WS> session-start "/bootweaver:export" "artifact for <target>"`.

## Step 1 — Decide the destination

- `model`/`build` = INPUT.md slots (else the workspace name `<model>_<build>`). Firmware key = `<model>_<build>`
  (`<model>_<id>` if build is unknown).
- `DEST = <cwd>/bootweaver/artifacts/<firmware>/<target>/`. If it exists, confirm before updating (overwrite warning).

## Step 2 — Assemble the artifact (mechanical)

The prebuilt QEMU (`~/qemu-build/qemu-10.2.2/build/qemu-system-aarch64` inside Linux or WSL) is found by the script
itself; pass `QEMU=<binary>` only to override it. Call `scripts/records/export_artifact.sh` with env parameters:

```
WS=<workspace> DEST=<dest> \
MACHINE=<machine name> \
FAMILY=<soc_family from INPUT.md> \
[SURFACE=shell|none] [INPUT_CMD=help] \
[RUN_TIMEOUT_S=<time limit in seconds the iterations used>] \
[BOOTWEAVER_STORAGE_IMAGE=<synthesized storage image storage.img> BOOTWEAVER_STORAGE_BLOCK_SIZE=4096] \
[BUNDLE_FIRMWARE=0] \
bash <PLUGIN>/scripts/records/export_artifact.sh
```

`MACHINE` is the name the iterations passed to `-M`: the workflow's `<slug>-full` (slug = model lowercased, alphanumerics
only; the workflow's `machine` constant). INPUT.md has no slot for it. A wrong name makes QEMU miss the emulator:
check `qemu-system-aarch64 -M help | grep <name>`. Pass `SURFACE=none` when the surface the firmware-analyzer derived
in `ANALYSIS.md` is `none` (INPUT.md `bl_surface` may still be the start-time `unknown`).

Generates: `bin/` (prebuilt QEMU), `firmware/` (bootloader container + **synthesized storage image storage.img**), `emulator/`
(emulator.c or emulator_kernel.c, `<hci>.c/.h`, `bypass_records.md`), `scripts/` (patch, build), `evidence/`, turnkey
`run.sh` · `setup.sh` · `.gitignore`.

- **`run.sh` passes the synthesized storage** (`-drive …,id=storage,snapshot=on`). The bootloader reads the next stage
  from the storage, so a container-only artifact cannot reproduce the iterations.
- **`run.sh` runs under the iterations' conditions.** Other conditions stop the same firmware at another milestone.
  - Time limit = the iterations' value: `RUN_TIMEOUT_S`, else `timeout_s` in the workspace `input_summary.json`, else
    the `run_emulator.sh` default of 200 s. A short limit (e.g. 20 s) ends before the chain reaches the kernel, so
    `early_kernel` is unobservable in the artifact. The recipient may override: `RUN_TIMEOUT_S=<s> bash run.sh`.
  - Mixed-architecture emulator (`emulator` source has `handoff_tick`): `-accel tcg,thread=single`, as in
    `run_emulator.sh` (handoff-watcher safety under multi-thread TCG is unknown).
  - Do not pass `-cpu`; the iterations do not, and the emulator's default CPU applies. QEMU rejects a type the emulator
    disallows, and a mixed emulator creates its two CPUs itself. Pass `CPU=<type>` only when you **know** it is
    needed; a mixed emulator never forwards it.
- `SURFACE=none` (no surface): `run.sh` types no command. `FAMILY=mediatek`: `scripts/build.sh` applies
  `patch_qemu.py --family mediatek` (that family cannot create an AArch32 CPU without the one `cpu.c` patch).
  Without `FAMILY` the exynos patch set applies.
- With `memory_log_plan.json`, include the memory-dump observer and run it in `run.sh` as the iterations do; without it,
  `early_kernel` of firmware whose kernel log never reaches UART is unconfirmable in the artifact. As `run_emulator.sh` does,
  export the region the emulator must not write as `BOOTWEAVER_MEMORY_LOG_REGION=<base>:<size>` to QEMU's environment (read
  from the plan). If the workspace has `kernel_task_regex.txt`, copy it to the artifact's `scripts/` and pass it as
  `KERNEL_TASK_REGEX` (an explicitly set environment value wins).
- **Firmware cannot go in the artifact (`BUNDLE_FIRMWARE=0`)**: copyright or size (e.g. a 9 GB synthesized storage).
  `firmware/` holds only `README.txt` and `SHA256SUMS` (container and storage hashes of the run). The recipient
  builds the same files from their own firmware; `run.sh` runs only after the hashes match and stops otherwise
  (`SKIP_SUM_CHECK=1` skips the check, but never claim that run matches the artifact's recorded run). `storage_layout.json` and
  `storage_provenance.json` in the artifact root are the basis for rebuilding the storage.

`evidence/` holds **human-readable records and machine-readable measurements**:
`RESULT.md` `VERIFICATION.md` `COST.md` `ITERATIONS.md` `JOURNAL.md` `ANALYSIS.md` `boot_stages.json` `RESUME.md` `INPUT.md`;
console and summary logs; harness input records (`input_*.txt`, `input_summary.json`); the other channel files
(`kernel_*.log` merged memory dump, `host_*.txt` QEMU host lines — **not evidence**, `memory_log_*.json`,
`reset_*.json`, `avb_negative.txt`); **`metrics.jsonl`** (time, tokens); **`iterations.jsonl`** (per-iteration execution state,
classification, fixer, effect); `blockers.jsonl`; `provenance_report.json` (script pass 1: three checks + reference
metrics + verification-bypass report); `analysis.json`.

**`export_artifact.sh` builds `COST.md` by running `report_cost.py`.** Time and token totals alone would make the
recipient read the jsonl, so compute what the records yield:

| Section | Question it answers |
|---|---|
| 2 | Time and tokens per phase |
| 3 | Which iterations took long (re-analysis and regeneration time separated) |
| 4 | Which boot hang took the most iterations |
| 5 | Where the execution state stalled and what ended each stall |
| 6 | Distribution by classification and owner; share of changes that altered the execution state |
| 7 | Which changes actually advanced boot |
| 10 | Why it took long, in three terms: observation, cost, evidence |
| 11 | Limits of the record itself (duplicate numbers, missing measurements) |

**Large images (super/disk)**: copy by hand into `firmware/` what export_artifact could not add. Too large or
impossible: reassemble with `BUNDLE_FIRMWARE=0`. A synthesized storage outside the workspace: give its path via
`BOOTWEAVER_STORAGE_IMAGE`.

## Step 3 — Generate documents (docs/ + README + HOW-TO-RUN)

From the workspace JOURNAL, PROGRESS, bypasses, VERIFICATION and `iterations.jsonl`/`metrics.jsonl`, write `DEST/docs/`:
- `01_what-was-built.md` — what was emulated (execution goal, reached milestones; start from `RESULT.md`).
- `02_boot-chain.md` — stages executed and skipped.
- `03_trial-and-error.md` — JOURNAL trials (cause/analysis/resolution) + `iterations.jsonl` classification distribution
  and list of attempted changes.
- `04_timeline.md` — JOURNAL session times + **`COST.md` sections 2, 3** (time and cost per phase, long
  iterations). Quote `COST.md`; do not re-estimate.
- `07_cost-analysis.md` — from **`COST.md` sections 4, 5, 7, 10**: which boot hang took the most iterations, what
  ended the stalls, which change advanced boot, why it took long. Write it so it can be pasted into a paper or
  report.
- `05_bypass_records.md` — `emulator/bypass_records.md` (`[Target/Reason/Method/Side effects]`), headed by the
  substitution / patch / bypass counts from `RESULT.md`.
- `06_verification.md` — **two-stage verification** of the three checks: **both** script pass 1
  (`provenance_report.json`) and verifier pass 2 (`VERIFICATION.md`); if they differed, say which won and why (an
  upward override needs byte evidence). **Include the `verify_bypass` count and signals.** Count above 0: write the
  reach as "early-kernel (verify_ok bypassed: N)" in every document (README, 01, 06), never shortened to "early-kernel reached". No negative
  test run: write "not proven".

`DEST/README.md` (overview, one-line run, a **"Run cost and duration"** section summarizing run cost and duration; keep
this exact heading) and `DEST/HOW-TO-RUN.md` (prerequisites, run, rebuild). Write only what the records
support: no fabrication.

### Document writing rules (all of docs/, README, HOW-TO-RUN)

- Write in concise English per the language rule at the top; use "boot depth" for boot depth. No colloquialisms,
  exclamations or exaggeration.
- **Itemize**, no prose paragraphs: table for two or more comparable values, numbered list for order, otherwise
  bullets with a bold lead term.
- Cite a source file for every figure: not "it took long" but "1 h 40 min (`COST.md` section 5)".
- Mark what you could not confirm as unconfirmed; never fill a gap with a guess.

## Step 4 — Ensure gitignore (★ always)

Write `*` to `<cwd>/bootweaver/artifacts/.gitignore` so **all of exports is untracked**:
```
bash -c 'mkdir -p "<cwd>/bootweaver/artifacts"; printf "*\n" > "<cwd>/bootweaver/artifacts/.gitignore"'
```
(export_artifact also puts a `.gitignore` for bin/ firmware/ *.img inside the artifact.)

## Step 5 — Notify (★ announce the created location)

Show the user:

```
== export done ==
Location:  <cwd>/bootweaver/artifacts/<firmware>/<target>/     (not tracked by git)
Contents:  bin/qemu-system-aarch64 (prebuilt) · firmware/ · emulator/ · scripts/ · docs/ · evidence/ · run.sh
Run (recipient):  cd <path> && bash run.sh     (on error run bash setup.sh first)
Share:  pass the folder on as a zip or a copy (it never goes into git).
Same firmware at another goal:  /bootweaver:export <that workspace>
```

`journal.sh <WS> session-end "/bootweaver:export" "artifact -> bootweaver/artifacts/<firmware>/<target>"`.

---

## Honesty

- **No export if incomplete** (checks 3/3 not passed, target milestone not reached, or the bypass count missing from
  the records). Never disguise incomplete as complete.
- **Never present a run with verification bypasses as one without**: the count goes in every document.
- docs/evidence only from actual JOURNAL, VERIFICATION and console evidence; invent no results.
- The export folder is always gitignored (firmware copyright, size); always tell the user where it was created.
