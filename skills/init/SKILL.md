---
name: init
description: Set up the BootWeaver environment once - check what is missing, install only that, build QEMU 10.2.2 (about 18 minutes, announced first), and create bootweaver/workspaces/ and bootweaver/inbox/.
argument-hint: "[--clean] [--wipe-workspaces] [--replace-unmarked]"
disable-model-invocation: true
---

You are the **environment setup** orchestrator. Run once.

```
/bootweaver:init [--clean] [--wipe-workspaces] [--replace-unmarked]
```

Output to the user is concise English. Do not coin terms: use boot hang, iteration, bypass, milestone, derivation; keep standard terms such as fastboot, UART, MemoryRegion as they are. The report templates below are the output: fill them with real values.

| Arg | Meaning |
|---|---|
| (none) | Clean only what is **proven old**; if the environment matches the manifest, check and finish |
| `--clean` | Delete L1~L3 **unconditionally** and rebuild (unmarked items are still never deleted) |
| `--wipe-workspaces` | L4: **move** (not delete) `bootweaver/workspaces/<id>` to `bootweaver/workspaces/_archive/<id>_<timestamp>` |
| `--replace-unmarked` | **Move aside** (not delete) an unmarked QEMU tree, then build fresh |

## Why it is separate from the run command

The QEMU 10.2.2 build takes **about 18 minutes**; inside `start` the user would wait 20 minutes blind. The
environment is built once and reused for every firmware, so it is split off. **No need to call it again from the
second firmware on**: a matching environment is only checked, then it finishes.

## What "clean and current" means

Stops runs on a stale environment (old QEMU, tools, cache). Judge by the **environment revision**, not the plugin
version: the version rises on doc-only edits, and an 18-minute rebuild each time is unwarranted.

| File | Location | Content |
|---|---|---|
| Required `env_manifest.json` | inside the plugin | `env_revision`, QEMU version, pip minimum versions, required tools |
| Current `~/.bootweaver/env.json` | user's Linux side | at build: `env_revision`, QEMU and pip versions, timestamp, plugin version, **`created_by: bootweaver`** |

| Layer | Target | Default | `--clean` |
|---|---|---|---|
| **L1** plugin | old version folders in the cache, `__pycache__` | delete (keep only the latest) | same |
| **L2** toolchain | tree and tarball in `~/qemu-build`, `env.json`, pip modules init installed | delete and rebuild **only on manifest mismatch** | delete unconditionally |
| **L3** temp/derived | `/tmp/bootweaver_*`, `~/.bootweaver/traces/run_*.log` | only those last modified over 1 hour ago | all |
| **L4** workspace | `bootweaver/workspaces/<id>` | **keep.** Only report old-version ones (`.bootweaver_version` differs or missing) | move to archive only with `--wipe-workspaces` |

**Delete only what has a marker:** tree `.bootweaver_created`, tarball `<tarball>.bootweaver_created`, `env.json`
`created_by`. No marker: report `skipped_no_marker` and **never delete, whatever the args** (a user-installed QEMU
must survive).

---

**Windows (Git Bash):** write `${CLAUDE_PLUGIN_ROOT}` with forward slashes (`C:/Users/...`) and keep it in double quotes; Claude Code may hand it over with backslashes, which bash strips. The scripts cross into WSL themselves.
Exit code `78` from any script means `wsl.exe` was not found: stop and tell the user to run, once, in an administrator
PowerShell `wsl --install -d Ubuntu-22.04`, restart Windows, open Ubuntu once to create the Linux user, then run
`/bootweaver:init` again. `BOOTWEAVER_WSL_DISTRO=<name>` selects a distribution other than the default.

## Step 0 — Remove old versions first (L1, never skip)

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/env/purge_plugin_cache.sh"
```

The plugin cache keeps one folder per version, and an old folder can be loaded instead of the current one. The script
**keeps only the latest version, deletes the rest** and also deletes `__pycache__`.

| Exit code | Meaning | Action |
|---|---|---|
| `0` | cleaned to latest | go to Step 1 |
| **`1`** | **session is loading an old version** | **Stop here.** Show the notice below, then end |
| `2` | cannot decide (dev checkout, etc.) | state the fact and proceed |

> **Deleting the cache does not change what is already loaded** (the session keeps its start-time copy). On exit
> code 1 you **must stop here**: reporting "cleaned" while running old code is the worst outcome. Also warn that
> if the deleted version is the one this session uses, commands may not work until restart.

```
== old versions deleted - restart required ==
| Deleted versions | <old versions> |
| Kept version     | <latest version> |
| This session     | has <old version> loaded (deleted) |

  /plugin marketplace update bootweaver
  /plugin install bootweaver@bootweaver
  → Next: restart Claude Code, then call /bootweaver:init again
```

## Step 1 — Version check

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/env/check_version.sh"
```

## Step 2 — Environment comparison and preflight (read-only, before deleting)

**Find blockers before deleting.** Step 3 really deletes L2·L3·L4; a later sudo or unmarked-tree block would
leave the user without the tree and `env.json`. So check here, and if blocked **do not start Step 3.** This step
changes nothing (Step 0's L1 is already done).

### 2a. Manifest comparison

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/env/clean_env.sh" --status
```

| `status` | Meaning | Then |
|---|---|---|
| `ok` | marker and `env.json` match the requirement, build output exists | no rebuild (check only) |
| `incomplete` | marker matches, build unfinished | **resume** the build in that tree |
| `stale` | marker present but `env_revision` or QEMU version mismatch, or no output | delete, then **rebuild** |
| `missing` | no tree | **build fresh** |
| `unmarked` | tree without marker (user-installed, or made by an old `setup_env.sh`) | **do not delete.** See 2c |

If `pip_outdated` is present, only those modules are reinstalled (QEMU stays). With `--clean`, Step 3 deletes the
tree even when `status` is `ok`, so **rebuild.**

**Announce a rebuild before starting** (`status` not `ok`, or `--clean`).

```
== rebuilding QEMU ==
| Reason   | <reasons from status, or --clean> |
| Duration | about 18 min (background) |
```

### 2b. Will the install step run?

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/env/check_env.sh"
```

| Condition | Preflight of 2c |
|---|---|
| `--clean` given · `status` not `ok` · `check_env.sh` says `ok: false` | **do it** (`setup_env.sh` runs in Step 4) |
| none of the three (environment already matches) | skip: nothing to install, so no sudo needed |

### 2c. Preflight (installs nothing)

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/env/setup_env.sh" --dry-run [--replace-unmarked]
```

| Exit code | Meaning | Action |
|---|---|---|
| `0` | `action` is `reuse`·`resume`·`rebuild`·`fresh` | go to Step 3 |
| **`4`** | **unmarked QEMU tree** (`blocked_unmarked`) | **Stop here.** Show the notice below, then end. **Do not run Step 3** |
| **`7`** | **apt install needed but `sudo` does not work without a password** (`BLOCKED_ENV`) | **Stop here.** Show the notice below, then end. **Do not run Step 3** |

- Use only the stop decision (exit code 4·7) and `apt` from this pre-delete check. Plan JSON `action` ·
  `rebuild_minutes` can differ from the real rebuild under `--clean`; report rebuild and time from the 2a
  announcement and `l2.rebuild_needed` after Step 3.
- On stop, **no cleanup (L2·L3·L4) or install has started.** After clearing the blocker the user calls `init`
  again with the same args; it restarts in the same order.
- **The "Deleted" row of a stop report is real output, not a fixed sentence.** Step 0's L1 may already be deleted:
  `removed_detail` · `pycache_detail` of `purge_plugin_cache.sh` give paths and sizes. If Step 3 already ran, add its
  `removed` · `archived`. Write "none" only if nothing was deleted.

Exit code 4: no evidence this plugin made the tree. Report it, do not delete it.

```
== a QEMU tree of unknown origin is present ==
| Location | ~/qemu-build/qemu-10.2.2 (no marker) |
| Action   | this tree was not deleted. Cleanup (L2·L3·L4) and install did not start |
| Deleted  | <Step 0 removed_detail path and size / none> |

Next: if an old setup_env.sh made it, move it aside (not deleted) and build a new one:
  /bootweaver:init --replace-unmarked
The moved tree stays as it is in ~/qemu-build/qemu-10.2.2.unmarked.<time>.
```

Without `--replace-unmarked`, **do not move it yourself**; with it, continue with `setup_env.sh --replace-unmarked`.

Exit code 7 exists because init **runs in the background**: a password-asking `sudo` would hang unseen for 18
minutes. Before any install or delete, when not root and apt packages are needed (`dpkg-query`), `setup_env.sh`
tests `sudo -n true`; if blocked it stops with exit code 7 **before installing or deleting anything**. init runs this
check before Step 3's deletion, so L2, L3 and L4 stay untouched. `--dry-run` runs the same check. Do not ask via `AskUserQuestion`: the user runs one terminal
command and calls init again (installed apt packages are skipped without sudo).

```
== sudo requires a password - neither cleanup nor install started ==
| Reason  | sudo -n true failed (password required) |
| Action  | L2·L3·L4 cleanup (Step 3) and install did not start |
| Deleted | <Step 0 removed_detail path and size / none> |

Next: run this once in a terminal, then call /bootweaver:init again:
  sudo apt-get update && sudo apt-get install -y <package list printed by setup_env.sh>
```

Copy the apt-get line as is (it lists **only missing packages**). Pre-entering a password with `sudo -v` may not
carry to another terminal (`timestamp_type`), so run the apt-get line directly.

## Step 3 — Cleanup (L2 · L3 · L4)

**Only if Step 2 did not stop.** From here it really deletes. With `--clean` or `--wipe-workspaces`, **show the
list and sizes first.**

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/env/clean_env.sh" --dry-run [--clean] [--wipe-workspaces] \
     --workspaces-root "<cwd>/bootweaver/workspaces"
```

Then run for real (same args minus `--dry-run`).

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/env/clean_env.sh" [--clean] [--wipe-workspaces] \
     --workspaces-root "<cwd>/bootweaver/workspaces"
```

It prints one JSON, the basis of the report: copy **this output**, not what you wrote in a reply.

| Key | Content |
|---|---|
| `removed` | deleted `{path, bytes, layer}` (pip module: `pip:<name>`, bytes `null`) |
| `kept` | kept, with reason |
| `skipped_no_marker` | **not deleted for lack of a marker**, with reason |
| `workspaces_old` | workspaces made by an old version (report only) |
| `archived` | moved by `--wipe-workspaces` `{from, to, bytes}` |
| `failed` | could not delete: **report, never hide** |
| `l2` | manifest comparison result (`status_after`, `rebuild_needed`) |

- Exit code `1` with `needs_restart`: same as Step 0's restart notice. Stop.
- L4 is a **move, not a delete.** Leave `bootweaver/inbox/` and `_archive/` alone.
- **Finish before starting the rebuild**, so L3 cleanup cannot delete the background build log
  (`/tmp/bootweaver_setup.log`).

## Step 4 — Rebuild (only when needed)

Re-check after Step 3 (cleanup may have removed the tree).

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/env/check_env.sh"
```

| Result | Action |
|---|---|
| `ok: true` | report "environment OK" and go to Step 5 |
| problem found | run `setup_env.sh` as below |

**The exit 4·7 preflight was done in Step 2c;** do not repeat `--dry-run`. `setup_env.sh` re-checks at start as a
safety net only. If sudo changed meanwhile and it stops (exit 7, in `/tmp/bootweaver_setup.log`), Step 3 has already
deleted, so **put Step 3's `removed` · `archived` in the report as is.** If Step 2b skipped the preflight and a
problem shows here (not the normal flow), run `setup_env.sh --dry-run` now; on exit 4 or 7 stop as in Step 2c and
include what Step 3 deleted.

Otherwise **announce the 18 minutes**, run `setup_env.sh` in the **background**, and report the **real PID**.

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/env/setup_env.sh" [--replace-unmarked] > /tmp/bootweaver_setup.log 2>&1 &
echo "PID $!"
```

What `setup_env.sh` does:

| Phase | Content |
|---|---|
| Decide | same decision as `clean_env.sh --status`: on `ok`, QEMU is not rebuilt |
| Install | apt (missing packages only; `sudo` if not root, exit code 7 **before starting** if a password is needed), pip (install at the manifest minimum, then **re-read the real version and enforce it**) |
| QEMU | **pristine build, no patches.** Core patches differ per family; Build in `start` applies them |
| tarball | beside the tree; source for Build's tree reset (`qemu_source.sh reset`) |
| Record | `.bootweaver_created` in the tree; `~/.bootweaver/env.json` at the end |

What gets installed:

| Tool | Use |
|---|---|
| `qemu-system-aarch64` 10.2.2 | run the emulator |
| `ninja` · `meson` | rebuild the emulator (every iteration) |
| `capstone` | disassembly: derive addresses and structure |
| `dtc` / `fdtdump` | parse DTB (early-kernel and up) |
| `lz4` | unpack the BL package's `.lz4` |
| `simg2img` | AP sparse image to raw (early-kernel and up) |

On a Windows shell, `platform.sh` switches to WSL; bulk writes go to WSL ext4.

## Step 5 — Work folder

```bash
mkdir -p <cwd>/bootweaver/workspaces
CLAUDE_PROJECT_DIR=<cwd> sh "${CLAUDE_PLUGIN_ROOT}/scripts/env/ensure_inbox.sh"
```

`ensure_inbox.sh` creates `bootweaver/inbox/` with `README.txt` and never overwrites anything.

- The work root is **under the current folder (cwd).** Do not invent a path.
- **Do not overwrite if it exists** (it may hold other firmware's work).
- `bootweaver/inbox/` stays after `--wipe-workspaces` moves workspaces.
- All of it is `.gitignore`d, so running inside the plugin repo does not mix it into git.

## Step 6 — Completion report

Report **deleted (path, size), not deleted (reason), kept (one line).** Copy Step 0's `removed_detail` ·
`pycache_detail` (L1 was deleted in Step 0, so Step 3's JSON omits it) and Step 3's JSON; invent nothing.

```
== environment ready ==
| Workspace root | <cwd>/bootweaver/workspaces/ |
| Drop folder    | <cwd>/bootweaver/inbox/  ← put the firmware here |
| Environment    | env_revision <N>, QEMU 10.2.2  (OK / installing in the background - PID <pid>, about 18 min) |

Deleted (total <size>)
| Layer | Path | Size |
| L1 | ~/.claude/plugins/cache/.../bootweaver/<old version> | <size> |
| L2 | ~/qemu-build/qemu-10.2.2 (env_revision 0 < 1) | 1.9 GB |
| L3 | /tmp/bootweaver_setup.log | 12 KB |

Not deleted / could not delete
| ~/qemu-build/qemu-10.2.2.unmarked.20261005T101500 | no marker - not confirmed as made by this plugin |

Kept
| 2 workspaces (1 from an old version: <id> - no .bootweaver_version) | can be archived with --wipe-workspaces |

Next:
  1) put the firmware (.zip / BL_*.tar.md5 / AP_*.tar.md5) in bootweaver/inbox/
  2) /bootweaver:start          (default execution goal: early-kernel; --firmware <path> to skip the inbox)
```

If the install still runs in the background, **say so.** `start` stops with `BLOCKED_ENV` on an unready
environment, so call it after the install ends.

---

## Honesty

- **Create folders under the real cwd;** a reported path must exist.
- **The PID is real.** Without it the user cannot check progress.
- **Do not report the old-cache deletion and move on.** Exit code 1 stops.
- **Never delete what has no marker**, even with `--clean`; report it with the reason.
- **Never silently delete work records.** L4 is report-only by default; `--wipe-workspaces` moves.
- **Announce a rebuild before it starts.** Never spend 18 minutes silently.
- **Never start a background job that waits for a password.** On `--dry-run` exit code 7, do not launch the
  install: tell the user the command, then finish. Do not ask.
- **Find blockers before deleting** (Step 2c precedes Step 3). A stop report copies what was **actually
  deleted** (Step 0's old cache; Step 3's `removed` · `archived` if it ran), never the fixed sentence
  "nothing was deleted".
- **Create neither a workspace nor `INPUT.md`.** That is `start`'s job once it has firmware; without it you leave
  a target-less shell. (`start` also writes the workspace's `.bootweaver_version` marker, which L4 uses to spot old
  ones.)
