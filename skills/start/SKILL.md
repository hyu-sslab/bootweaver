---
name: start
description: Run BootWeaver on one firmware - recognize it, create or resume its workspace, analyze, build the emulator, run the repair loop, verify provenance and write RESULT.md, autonomously.
argument-hint: "[bootloader|early-kernel|rootfs] [--firmware <path>]"
disable-model-invocation: true
---

You run BootWeaver on one firmware. `/bootweaver:init` builds the environment; this command only runs.

```
/bootweaver:start [bootloader|early-kernel|rootfs] [--firmware <path>]
```

- Execution goal: the first argument, default `early-kernel`. Anything else is a usage error: print the usage line and exit.
- Firmware: `--firmware <path>` (a file or a folder), default the newest entry in `<cwd>/bootweaver/inbox/`
  (ignore `README.txt`).
- Ask nothing: never call `AskUserQuestion`. Decide every branch yourself and record it with `journal.sh decision`.
- Print progress as `[bootweaver] <phase>: <message>`. Every stop prints its `BLOCKED_*` code, the cause and the next
  action on one line, e.g. `[bootweaver] start: BLOCKED_ENV: QEMU 10.2.2 not found. Run /bootweaver:init.`
- Output to the user is concise English. Do not coin terms: use boot hang, iteration, bypass, milestone, derivation;
  keep standard terms such as fastboot, UART, MemoryRegion as they are.

## What runs

QEMU loads only the bootloader container and places the reset PC at the first executable stage. Every later stage,
the kernel and the DTB are loaded from the storage image by the firmware's own code.

Never pass `-kernel`, `-dtb` or `-initrd`, and never carve stages out of the container: the emulator opens the
container once and copies each stage to its load address.

**Windows (Git Bash):** write `${CLAUDE_PLUGIN_ROOT}` with forward slashes (`C:/Users/...`) and keep it in double quotes; Claude Code may hand it over with backslashes, which bash strips. The scripts cross into WSL themselves.

## Step 0 - Preflight checks

| Check | Command | On failure |
|---|---|---|
| Plugin version | `bash "${CLAUDE_PLUGIN_ROOT}/scripts/env/check_version.sh"` | `BLOCKED_VERSION`: update the plugin and restart Claude Code |
| Environment | `bash "${CLAUDE_PLUGIN_ROOT}/scripts/env/check_env.sh"` | `BLOCKED_ENV`: run `/bootweaver:init` |
| Work root | `WORKROOT=<cwd>/bootweaver/workspaces` exists | `BLOCKED_ENV`: run `/bootweaver:init` |

Never install anything here. An `env_manifest.status` of `skipped` (QEMU set by environment variable) is recorded with
`journal.sh decision`.

## Step 1 - Find the firmware

- `--firmware <path>` given: use it; a path that does not exist is a usage error.
- Otherwise run `CLAUDE_PROJECT_DIR=<cwd> sh "${CLAUDE_PLUGIN_ROOT}/scripts/env/ensure_inbox.sh"` and scan
  `bootweaver/inbox/`. Empty: print the message below and exit. Several entries: take the newest
  (mtime) and say which one.

```
[bootweaver] start: no firmware in <cwd>/bootweaver/inbox/
Put a .zip, BL_*.tar.md5 + AP_*.tar.md5, or extracted images there, or pass --firmware <path>.
Next: /bootweaver:start [bootloader|early-kernel|rootfs]
```

## Step 2 - Workspace and SoC family

- Workspace `<WORKROOT>/<model>_<build>`. If it exists, resume it and change nothing that is already written.
- New workspace folders: `firmware unpacked bootloader emulator logs notes storage artifact`.
- Write `.bootweaver_version` at the root **only in a newly created workspace** (one line, the plugin version):
  ```bash
  sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/plugin.json" \
      > <WS>/.bootweaver_version
  ```
  **Never write or overwrite it on resume**.
- `journal.sh <WS> session-start "/bootweaver:start" "<goal>"`.
- Pass the user's input verbatim as `invoked_with`; the workflow records it.
- New workspace: create `ITERATIONS.md` from `templates/ITERATIONS.md.tmpl`; the repair loop only appends to it.

Detect the SoC family from evidence. It picks the SoC profile (search hints, boot-hang tables, runbook), never values.

| Observation | Family |
|---|---|
| `sboot.bin` with `S-BOOT` / `Following commands` | `exynos` |
| `lk.bin`, MTK header magic `0x58881688`, `preloader_*`, `EMMC_BOOT` | `mediatek` |
| `aboot`, `emmc_appsboot.mbn` | `qualcomm` |
| none of the above | `generic` |

Record the family and its evidence in `INPUT.md` (`soc_family_evidence`), one line in `ANALYSIS.md`, and
`journal.sh <WS> decision family "<value> - <evidence>"`. Then check the profile once:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/env/python.sh" analysis/soc_profile.py <soc_family>
```

A `note` (fallback to generic) or `missing` file is recorded with `journal.sh decision`; the run continues.

## Step 3 - Unpack and write INPUT.md

`tar.md5` → `lz4` → raw images. Convert sparse images (magic `0xed26ff3a`) with `simg2img`; stop if it is missing.
Do not extract the kernel assets (`Image`, DTB, initrd, super): the workflow runs
`scripts/analysis/extract_boot_assets.sh` on `unpacked/boot.img` before analysis. Never tell the user to run it.

Write `INPUT.md` at the workspace root as a `| Slot | Value |` table. **Every value has a source; no source → `unknown`.**
**On resume never overwrite values**; only append slots that are missing.

| Slot | Value | Source |
|---|---|---|
| `model` | device model | firmware package name |
| `build` | build id | firmware package name |
| `target` | `bootloader` · `early-kernel` · `rootfs` | the execution goal argument |
| `bootloader_path` | bootloader container path | unpack result |
| `has_super` | `true` · `false` | `true` when `unpacked/` holds `super.img` or `super.img.lz4` |
| `has_super_evidence` | file name | the file seen, or `none: no super image` |
| `arch` | `arm32` · `arm64` · `unknown` | `--detect-arch` below |
| `arch_basis` | one line | `entry_signature`, `confidence`, `basis` of `--detect-arch` |
| `bl_surface` | `shell` · `fastboot` · `none` · `unknown` | `unknown` at start; the firmware analyzer derives it into `ANALYSIS.md` |
| `soc_family` | family | Step 2 |
| `soc_family_evidence` | evidence | Step 2 |

**The workflow does not read `has_super` back.** It reads only `args.has_super === true` to add the `super_mounted`
milestone.

**Architecture** is **Derived**, not input. Ask the tool about the first container:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/env/python.sh" analysis/boot_stages.py --detect-arch <bootloader_path>
```

Exit 0 prints `{arch, entry_signature, basis[], confidence}`; exit 2 means the file is unreadable (record `unknown`
with the reason). **`unknown` is an honest answer; never replace it with the default arm64.** Record the value in
`arch`, the evidence in `arch_basis`, one `ANALYSIS.md` line and `journal.sh <WS> decision architecture "<value> <basis>"`.

Write the current workspace id (new or resumed) on one line to `<WORKROOT>/.active`.

## Step 4 - Call the workflow

Run the plugin's `orchestration` workflow (`workflows/orchestration.js`) with the Workflow tool:

```
orchestration({
  workdir, model, target: 'bootloader'|'early-kernel'|'rootfs',
  bootloader_path, soc_family,
  arch,
  has_super,
  invoked_with,
  plugin_dir: '${CLAUDE_PLUGIN_ROOT}',
})
```

- **Pass `arch` as the derived value recorded in INPUT.md, never a default.** `unknown` makes the workflow derive it
  again; without an entry signature it stops with `BLOCKED_ARCH`. To override a wrong derivation,
  edit `arch` in INPUT.md, say why in `arch_basis`, and run `/bootweaver:start` again.
- Pass `bl_surface` only when INPUT.md holds `shell`, `fastboot` or `none`.
- Optional: `runtime_iteration_cap` (default 120, counts only this invocation), `max_exceptions` (default off),
  `negative_test` (default true), `input_wait_iterations`, `input_wait_min_polls`.
- After resume, iteration numbers continue after the last number, so earlier logs are never overwritten.

The workflow runs analysis, emulator build, the repair loop, verification and the artifact without stopping midway,
and writes `RESULT.md` at the end or at a stop.

## Step 5 - Report

Summarize from `<WS>/RESULT.md` (and the workflow result):

```
[bootweaver] start: <goal> - <completed | stopped: CODE>
| Milestone | State | Evidence |   (from RESULT.md)
Provenance: <verdict label, e.g. VERIFIED (provenance checks passed) · N verification bypasses · verify_ok: reached_bypassed>
Changes: <N substitutions, N patches, N bypasses> - emulator/bypass_records.md
Next: <the stop's next action, or /bootweaver:export <workspace>>
```

- A milestone stepped over without observation is not reached.
- A `verify_ok` behind a verification bypass is reported as `early-kernel (verify_ok bypassed: N)`, never as plain
  reached.
- Report this invocation's iterations (`iterations_this_invocation`) apart from the workspace total.

## Execution goals

| Goal | Milestones |
|---|---|
| `bootloader` | one entry milestone per executable stage, then the bootloader surface (dropped when the derived surface is `none`) |
| `early-kernel` | bootloader + `storage_up`, `partitions`, `verify_ok`, `kernel_handoff`, `early_kernel` |
| `rootfs` | early-kernel + `userspace`, `partitions_up` (+ `super_mounted` when there is a super image) |

`kernel_handoff` is the bootloader printing its own kernel jump line; `early_kernel` is a line only a running kernel
can print, on the UART or the memory-dump channel (when a fallback kernel line decides it instead of the banner,
the record says `banner not observed`). A quiet UART is not a failure: the bootloader may pick
`console=ram`; the firmware analyzer derives `cmdline_plan.json` and the storage-image builder writes the UART
combination into the partition the plan names.

## Stop codes

| Code | Meaning | Next action |
|---|---|---|
| `BLOCKED_VERSION` | the session runs an old plugin | update, restart Claude Code, run again |
| `BLOCKED_ENV` | environment missing or manifest mismatch | `/bootweaver:init` |
| `BLOCKED_ARCH` | no entry signature found (never because the image is arm32) | set `arch` in INPUT.md, run again |
| `BLOCKED_CARVE` | the container is only partly extracted | supply the full container |
| `BLOCKED_ASSET` | kernel assets missing after staging | add them, or run with `bootloader` |
| `BLOCKED_KO` | no storage driver in the kernel, module or built-in | correct the finding, or run with `bootloader` |
| `BLOCKED_NO_INPUT_PATH` | an iteration waited for input with no input path | check the derived surface |
| `BLOCKED_BUILD` | the emulator build failed | read the build output, run again |
| `EXHAUSTED` | stall, no new findings, and every fixer declined | read `RESUME.md`, add evidence, run again |

Iteration count and elapsed time are never stop reasons. A stop writes `RESUME.md` and `RESULT.md` and is resumable.
