# BootWeaver

BootWeaver is the Claude Code plugin described in *BootWeaver: Emulating Smartphone Bootloaders with LLM Agents*. It
loads a smartphone bootloader container into QEMU and runs the original binaries from the first boot stage through
the kernel handoff to early kernel execution. Each later stage is loaded by the firmware itself. LLM agents repair
boot hangs one iteration at a time, and every difference from real hardware is recorded as a bypass. Three provenance
checks then confirm that the console output came from the firmware and not from the emulator.

```
Firmware Analyzer -> Orchestration (Supervisor, Fault Classifier)
                  -> Machine-File Fixer | Boot-Flow Fixer | Early-Kernel Fixer   (one repair per iteration)
                  -> Verifier (source to console, firmware strings, receive buffer)
```

## Requirements

- [Claude Code](https://docs.claude.com/en/docs/claude-code) with plugin support (the `start` command runs the
  plugin's `orchestration` workflow)
- Linux or WSL2 (the QEMU 10.2.2 build runs there)
- `python3`, `ninja`, `dtc`, `lz4`, `simg2img`; `/bootweaver:init` installs what is missing

Firmware is not included. Bring your own bootloader package (for example `BL_*.tar.md5` and `AP_*.tar.md5`).

## Installation and usage

```
/plugin marketplace add hyu-sslab/bootweaver
/plugin install bootweaver@bootweaver
/bootweaver:init                                    # once: environment and QEMU 10.2.2 build (about 18 minutes)
```

```
/bootweaver:start early-kernel --firmware <path>    # without --firmware, reads bootweaver/inbox/
/bootweaver:status                                  # goal, iterations, reached point, verdict, stop reason
/bootweaver:export                                  # emulator, evidence and applied changes as an artifact
```

`start` runs autonomously and resumes an existing workspace. When it stops with a `BLOCKED_*` code, the message names
the next action; the stop is recorded in `RESUME.md` and running `start` again continues from there.

| Execution goal | Reached when |
|---|---|
| `bootloader` | every runnable boot stage is entered |
| `early-kernel` (default) | the bootloader hands off to the kernel and a line only the kernel can print is observed |
| `rootfs` | the kernel mounts the root file system |

## Results

`RESULT.md` in the workspace summarises the goal, the reached points (`kernel_handoff`, `early_kernel`) with their
evidence, the provenance verdict with the number of verification bypasses, the applied substitutions, patches and
bypasses, and the command to reproduce the run.

```
bootweaver/
  inbox/                     firmware to run
  workspaces/<model>_<build>/
    RESULT.md                summary of the run
    firmware/ unpacked/      input package and its extracted images
    bootloader/              bootloader stages selected for the run
    INPUT.md                 input slots and their basis
    ANALYSIS.md              firmware analysis and boot hangs (append-only)
    ITERATIONS.md            one line per iteration
    JOURNAL.md               session history
    VERIFICATION.md          verifier verdict
    COST.md                  time and token cost
    RESUME.md                handoff after a stop
    execution_state.json     last execution state
    execution_record.json    last iteration's record
    provenance_report.json   provenance checks and verification-bypass report
    boot_stages.json         derived boot stages, load addresses and entry points
    emulator/                emulator source and bypass_records.md
    logs/ notes/ storage/    console and kernel logs, notes, storage image
    artifact/                reproduction artifact
  artifacts/                 exported artifacts
```

Verification bypasses are reported, never hidden: a run that reached `verify_ok` only by changing the firmware's
verification result reads `VERIFIED (provenance checks passed) · N verification bypasses`. Use the plugin only on
firmware you are entitled to analyse.

Exynos is the reference SoC family; MediaTek is supported. `examples/` holds two reference emulators
(SM-S921N on Exynos 2400, SM-A136U on MT6833); their values are not reusable on other firmware.

## Development

```
make test         # test suite with a fake QEMU; no firmware needed
make test-full    # also runs the mutated-workflow checks (slow)
make lint         # ruff, shellcheck, workflow syntax, py_compile
```

## License

MIT (see [LICENSE](LICENSE)). Code linked into QEMU (`templates/*.c.tmpl`, `examples/*/emulator.c`,
`scripts/build/patch_qemu.py`) is GPL-2.0-or-later.

```bibtex
@misc{bootweaver,
  title  = {BootWeaver: Emulating Smartphone Bootloaders with LLM Agents},
  author = {{Anonymous Authors}},
  year   = {2026}
}
```
