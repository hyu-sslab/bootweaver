# BootWeaver

Claude Code plugin for *BootWeaver: Emulating Smartphone Bootloaders with LLM Agents*.

- Runs the original smartphone bootloader binaries on QEMU, from the first boot stage to early kernel execution.
- The firmware loads every later stage itself; no `-kernel` shortcut is used.
- LLM agents repair one boot hang per iteration, and every difference from real hardware is recorded as a bypass.
- Three provenance checks confirm that the console output came from the firmware, not from the emulator.

## How it works

```
analyze → build → (run → classify → repair)* → verify → export
```

| Component | Role |
|---|---|
| Firmware Analyzer | Derives boot stages, load addresses, entry points and boot hangs |
| Orchestration | Supervisor routes each iteration; Fault Classifier names the boot hang |
| Fixers | Machine-File, Boot-Flow and Early-Kernel Fixer; one bounded repair per iteration |
| Verifier | Provenance checks: source to console, firmware strings, receive buffer |

## Requirements

- [Claude Code](https://docs.claude.com/en/docs/claude-code) with plugin support
- Linux, or Windows with WSL2: on Windows the plugin's scripts run inside WSL by themselves (install it once with
  `wsl --install -d Ubuntu-22.04`)
- `python3`, `ninja`, `dtc`, `lz4`, `simg2img` (`/bootweaver:init` installs what is missing)
- Your own firmware package, for example `BL_*.tar.md5` and `AP_*.tar.md5` (none is included)

## Quick start

1. Add the marketplace.

```
/plugin marketplace add hyu-sslab/bootweaver
```

2. Install the plugin.

```
/plugin install bootweaver@bootweaver
```

3. Build the environment once (about 18 minutes).

```
/bootweaver:init
```

4. Run a firmware. Without `--firmware`, the newest entry in `bootweaver/inbox/` is used.

```
/bootweaver:start early-kernel --firmware <path>
```

## Commands

| Command | Purpose |
|---|---|
| `/bootweaver:init` | Check the environment, install dependencies and build QEMU |
| `/bootweaver:start [goal] [--firmware <path>]` | Run a firmware, or resume its workspace |
| `/bootweaver:status` | Show goal, iterations, reached point, verdict and stop reason |
| `/bootweaver:export` | Package the emulator, the evidence and the applied changes |

| Goal | Reached when |
|---|---|
| `bootloader` | Every runnable boot stage is entered |
| `early-kernel` (default) | The bootloader hands off to the kernel and a kernel-only line is observed |
| `rootfs` | The kernel mounts the root file system |

- `start` runs autonomously, without questions.
- A `BLOCKED_*` stop prints the next action and writes `RESUME.md`; running `start` again continues from there.

## Results

`RESULT.md` in the workspace summarizes:

- the goal and the reached points (`kernel_handoff`, `early_kernel`) with their evidence
- the provenance verdict and the number of verification bypasses
- the applied substitutions, patches and bypasses
- the command that reproduces the run

Verification bypasses are always counted in the verdict:

```
VERIFIED (provenance checks passed) · N verification bypasses
```

```
bootweaver/
  inbox/                        firmware to run
  workspaces/<model>_<build>/
    RESULT.md                   run summary
    ANALYSIS.md                 firmware analysis and boot hangs
    ITERATIONS.md               one line per iteration
    VERIFICATION.md             verifier verdict
    RESUME.md                   handoff after a stop
    emulator/                   emulator source and bypass_records.md
    logs/                       console and kernel logs
  artifacts/                    exported artifacts
```

## Supported SoCs

- Exynos (reference family) and MediaTek
- Reference emulators: `examples/s921n-exynos2400`, `examples/a136u-mt6833` (their values do not carry over to other firmware)

## Development

| Command | Runs |
|---|---|
| `make test` | Test suite against a fake QEMU; no firmware needed |
| `make test-full` | Test suite plus the mutated-workflow checks (slow) |
| `make lint` | ruff, shellcheck, workflow syntax, py_compile |

## Responsible use

Use BootWeaver only on firmware you are entitled to analyze.

## License

- MIT ([LICENSE](LICENSE))
- GPL-2.0-or-later for code linked into QEMU: `templates/*.c.tmpl`, `examples/*/emulator.c`, `scripts/build/patch_qemu.py`

## Citation

```bibtex
@misc{bootweaver,
  title  = {BootWeaver: Emulating Smartphone Bootloaders with LLM Agents},
  author = {{Anonymous Authors}},
  year   = {2026}
}
```
