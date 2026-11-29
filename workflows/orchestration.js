// orchestration.js - BootWeaver workflow: analyze firmware, build the emulator, repair loop, provenance checks, RESULT.md, artifact.
// Runs as one async function body (args, log, agent, phase, budget). args: workdir, model, bootloader_path, target
// (bootloader|early-kernel|rootfs), soc_family, arch, bl_surface, has_super, plugin_dir, runtime_iteration_cap, run_timeout_s,
// max_exceptions, negative_test, input_wait_iterations, input_wait_min_polls, starved_retries, invoked_with.

export const meta = {
  name: 'orchestration',
  description: 'BootWeaver orchestration - analyze → build → (run, classify, repair)* → provenance checks → artifact',
  phases: [
    { title: 'Analyze', detail: 'the firmware analyzer derives the boot stages and the hard blockers' },
    { title: 'Build',   detail: 'generate the emulator source and build QEMU' },
    { title: 'Repair',  detail: 'per goal milestone: run, classify the boot hang, one repair' },
    { title: 'Verify',  detail: 'provenance checks, verifier review, RESULT.md' },
    { title: 'Export',  detail: 'reproduction artifact' },
  ],
}

// ---- arguments and constants ----
function posix(value) {
  return typeof value === 'string' ? value.replace(/\\/g, '/') : value
}

const workdir   = posix(args?.workdir)
const model     = args?.model
const bootloader_path = posix(args?.bootloader_path)
const target    = String(args?.target ?? 'early-kernel').toLowerCase()
const socFamily = String(args?.soc_family ?? 'generic').toLowerCase()
const ARCHES    = ['arm32', 'arm64']
const archInput = String(args?.arch ?? '').trim().toLowerCase()
const archGiven = ARCHES.includes(archInput)
let arch        = archGiven ? archInput : 'arm64'
let archUnresolved = false
let archBasis   = []
let archProbe   = null
const PLUGIN    = posix(args?.plugin_dir) ?? '${CLAUDE_PLUGIN_ROOT}'
const PLUGIN_ROOT = String(PLUGIN).replace(/\/+$/, '')
const abs = rel => (/^([A-Za-z]:)?\//.test(String(rel)) ? String(rel) : `${PLUGIN_ROOT}/${rel}`)
const ITERATION_CAP = Number(args?.runtime_iteration_cap ?? 120)
const RUN_TIMEOUT = Number(args?.run_timeout_s ?? 200)
const MAX_EXCEPTIONS = Number.isFinite(Number(args?.max_exceptions))
  ? Math.max(0, Math.floor(Number(args?.max_exceptions))) : 0
const NEGATIVE_TEST = args?.negative_test !== false
const NEGATIVE_RUN_BASE = 9000
const INPUT_WAIT_ITERATIONS = Math.max(1, Number(args?.input_wait_iterations ?? 2))
const INPUT_WAIT_MIN_POLLS = Math.max(1, Number(args?.input_wait_min_polls ?? 1000))
const INVOKED_WITH = String(args?.invoked_with ?? '').trim()
const STARVED_RETRIES = Number(args?.starved_retries ?? 2)

const analysisDoc = `${workdir}/ANALYSIS.md`
const bootStages  = `${workdir}/boot_stages.json`

const SURFACES = ['shell', 'fastboot', 'none']
const declaredSurface = String(args?.bl_surface ?? '').toLowerCase()
const surface = SURFACES.includes(declaredSurface) ? declaredSurface : 'shell'
const surfaceDeclared = SURFACES.includes(declaredSurface)

if (!workdir || !model) {
  log('[bootweaver] error: orchestration.js needs args.workdir and args.model.')
  return { error: 'missing_args' }
}
if (!bootloader_path) {
  log('[bootweaver] error: args.bootloader_path is required - the bootloader container is where the chain starts.')
  return { error: 'missing_bootloader_path' }
}
const slug = model.toLowerCase().replace(/[^a-z0-9]/g, '')
const machine = `${slug}-full`

const hasSuper = args?.has_super === true

let stageMilestones = ['stage_entry']

function goalsFor(surfaceName) {
  const bootloaderGoals = surfaceName === 'none' ? stageMilestones.slice() : stageMilestones.concat([surfaceName])
  const earlyKernelGoals = bootloaderGoals.concat(['storage_up', 'partitions', 'verify_ok',
                                                   'kernel_handoff', 'early_kernel'])
  const rootfsGoals = earlyKernelGoals.concat(['userspace', 'partitions_up'],
                                              hasSuper ? ['super_mounted'] : [])
  return ({ bootloader: bootloaderGoals, 'early-kernel': earlyKernelGoals, rootfs: rootfsGoals })[target] ||
    earlyKernelGoals
}

let activeSurface = surface
let goals = goalsFor(activeSurface)
let milestonesArg = goals.join(',')

const KNOWN_FIXERS = ['machine-file-fixer', 'boot-flow-fixer', 'early-kernel-fixer']

const COMMON_RULES = ['rules/boot_hangs.md', 'rules/boot_hangs_storage.md',
                          'rules/kernel_checks.md']
let KNOWLEDGE = COMMON_RULES.map(abs).join(', ')

let familyName = socFamily
let socBootHangs = []
let familyRunbook = ''
let familyProfile = `profiles/${socFamily}.yaml`
let memoryLogPlanKnown = false
const PROVENANCE_CHECKS = 3
const NEXT_ACTION = {
  BLOCKED_VERSION: 'Update the plugin, restart Claude Code, then run /bootweaver:start again.',
  BLOCKED_ENV: 'Run /bootweaver:init, then /bootweaver:start again to resume.',
  BLOCKED_BUILD: 'Read the build output above, correct the cause, then run /bootweaver:start again to resume.',
  BLOCKED_ARCH: 'Pass arch=arm32 or arch=arm64 in INPUT.md, then run /bootweaver:start again to resume.',
  BLOCKED_CARVE: 'Provide the complete bootloader container, then run /bootweaver:start again.',
  BLOCKED_ASSET: 'Add the missing kernel assets to the firmware package or lower the goal to bootloader, then run /bootweaver:start again.',
  BLOCKED_KO: 'Correct the storage-driver finding in ANALYSIS.md or lower the goal to bootloader, then run /bootweaver:start again.',
  BLOCKED_NO_INPUT_PATH: 'Check the derived bootloader surface in ANALYSIS.md, then run /bootweaver:start again to resume.',
  EXHAUSTED: 'Read RESUME.md for what was tried, add evidence or a rule, then run /bootweaver:start again to resume.',
  RUNTIME_ITERATION_CAP: 'Run /bootweaver:start again to continue from the last iteration.',
}
const nextAction = code => NEXT_ACTION[code] ?? 'Read RESUME.md, then run /bootweaver:start again to resume.'

// ---- run state ----
let assetStaging = null
let prior = null
let stagesNow = []
let mixedChain = false
let stageMilestoneEntries = []
let stagesWithoutMilestone = []
let firstStageEntry = null
let autobootState = 'not_applicable'
let tokenProblems = []
let storageKind = 'unknown'
let storageBasis = 'none'
let storageTried = 0
let buildWarnings = []
const openQuestions = []
let iterationBase = 0
const iterationLog = []
let iteration = 0
let goalIndex = 0
let stopped = false
let stopReason = null
let starvedRetries = 0
let storageVerdict = 'unknown'
const observedMilestones = new Set()
const passedOverMilestones = new Set()
let reachedObs = null
let reachedIteration = 0
let earlyKernelBasis = null
let inputWaitIterations = 0
let memoryLogAttempts = 0

// ---- prompt texts ----
const DOC_STYLE =
  `\nDocument style (every document a human reads):\n` +
  `- Output to the user is concise English, as in a report: no colloquial tone, no exclamations.\n` +
  `- **Do not coin terms.** Use standard industry terms or this repository's own: boot hang, iteration, bypass, ` +
  `milestone, boot depth, derivation. A coined term tells the reader nothing and names one thing differently in each ` +
  `document. Keep standard English terms such as fastboot, UART, MemoryRegion untranslated.\n` +
  `- **Itemize.** No runs of prose: use tables, lists, subheadings. Two or more values to compare: a table; ` +
  `a sequence: a numbered list; anything else: bullets with a bold lead.\n` +
  `- Cite the source file for every number: not "it took long" but "1 h 40 min (iterations.jsonl)".\n` +
  `- Say what you could not confirm. Never fill a blank with a guess.\n`

const FIXER_RULES =
  '\nRules every fixer follows - the three fixers share this one text, and your ' +
  'agent file keeps only what is specific to you. A change that breaks one of them is rolled back at the check ' +
  'or does not count as an iteration.\n\n' +
  'SoC boot hangs and the runbook for this target\'s family are provided by the workflow in this prompt ' +
  '(the `SoC boot hangs:` and `Runbook:` lines, as absolute paths - open them as given, from any working ' +
  'directory). **Read them before you act**: they hold the family\'s boot-hang rows and the order of work, ' +
  'and they outrank an instinct carried over from another family. They hold shapes, never values for your ' +
  'target - the values are still derived.\n\n' +
  '1. **One change per iteration.** Never bundle two fixes; otherwise nobody can tell which one worked. Your ' +
  'agent file says what counts as one (one place or one wall). `scripts/repair/check_repair.sh` checks your ' +
  'diff before it is built: a change may touch at most three source files and three changed regions (hunks) ' +
  'in total, and the bypass-record checks below apply. A blocked change is rolled back and recorded as ' +
  'reverted: an attempt that moved nothing.\n' +
  '2. **No speculative stubs, no adaptive toggles.** Anything shaped like "return a different value after ' +
  'the Nth read" (twelve reads of zero, then all ones) sends the firmware down a wrong branch and produces ' +
  'an accidental-looking pass that reproduces on no other firmware. Model constants only.\n' +
  '3. **The emulator never speaks for the firmware.** Do not make the emulator print a string, fill its own ' +
  'receive buffer, or call a handler through a trampoline so that progress shows: what our own emulator ' +
  'produces is not evidence that the guest reached anything, and verification marks such a run UNVERIFIED. ' +
  'The emulator\'s own host diagnostics (info_report lines on stderr) are not guest evidence either.\n' +
  '4. **Record every change as a bypass** in `emulator/bypass_records.md` with `Target / Reason / Method / Side effects`. A ' +
  'patch of the firmware is written down as a patch, never described as a normal model of the hardware. ' +
  'The Side effects field is never empty and never `(none recorded)`; the entry has a heading `#<id>`, may carry the line ' +
  '`- Meta: kind=…; mark=…; scope=…; derivation=…`, and each patch-table row in the emulator source is tagged ' +
  '`/* bypass:<id> */`. `check_repair.sh` rejects a **new or edited** entry that breaks these (exit 2, ' +
  'naming the entry) and the change is rolled back; an entry from an earlier iteration is not held against ' +
  'you. The tag rows are cross-checked only when at least one tag exists in the emulator sources (a tag ' +
  'with no entry, a repeated tag, a patch entry `kind=P` with no tagged row), so a row you leave untagged ' +
  'is **not** caught for you: tag every row.\n' +
  '5. **Never repeat a change.** Check `change_key` in the iterations.jsonl the prompt names: the same change ' +
  'twice is not a new move, and pretending otherwise makes exhaustion unreachable.\n' +
  '6. **If you do not know where a value comes from, do not fix it.** An open question you cannot settle ' +
  'yourself goes in "rationale", with no_new_change=true: state what you could not tell and what would ' +
  'decide it. The workflow passes that text to the firmware-analyzer\'s next derivation; no other field of ' +
  'your answer carries a question.\n' +
  '7. **When stalling, suspect the previous bypass first.** When the prompt says the run is stalling, read ' +
  'the Side effects field of the earlier entries in `bypass_records.md` before you add anything new: one of them may ' +
  'be the cause of the current wall.\n' +
  '8. **When you have no untried change left, say so** (no_new_change=true). That value feeds the stop ' +
  'condition, so inflating it means the loop never ends; a change you expect to move nothing is not a ' +
  'move.\n' +
  '9. **Output language.** `bypass_records.md`, `one_line_progress` and every other document the user reads ' +
  'are written in concise English. Keep addresses, ' +
  'symbols, register names, offsets, opcodes and encodings verbatim.\n'

function archPromptNote() {
  if (archGiven) return `   (${arch} was given as an input and is used as given - it was not derived.)\n`
  if (archUnresolved) {
    return `   ★ ${arch} is PROVISIONAL: boot_stages.py --detect-arch could not decide (${archBasis.join(' / ')}).\n` +
           `   So the caller ran the stage map under BOTH readings (maps: ${workdir}/notes/arch_probe_arm32.json and\n` +
           `   arch_probe_arm64.json) and read the entry signature from the tool's own output: ${(archProbe?.say ?? []).join('; ')}.\n` +
           `   Only ${arch} has one, which is why you are told to use it - a reading the tool supports, not a default.\n` +
           `   Run the stage map with it as asked, do not switch to another --arch on your own and do not invent a\n` +
           `   stage. If YOUR run contradicts the probe (arm32: exit 3; arm64: an empty "entry_stubs" list in the\n` +
           `   JSON - that mode never exits 3), report arch_supported=false and say what you saw: the caller then\n` +
           `   stops with BLOCKED_ARCH and names that basis. If it agrees, say in ANALYSIS.md that the architecture was\n` +
           `   settled by the two-reading stage map and not by detect-arch, and copy the probe lines above.\n`
  }
  return `   (${arch} was derived by boot_stages.py --detect-arch: ${archBasis.join(' / ') || 'no basis lines given'}.\n` +
         `   Write those basis lines into ANALYSIS.md: the workflow journals the decision, but the classifier and the\n` +
         `   fixers read ANALYSIS.md, and a fact only in this prompt reaches nobody.)\n`
}

function priorAnalysisPrompt() {
  const tailMilestones = goalsFor('none').slice(stageMilestones.length)
  return (
  `Run in mode=prior: derive every fact needed to build the emulator model.\n` +
  `target=${target}, soc_family=${socFamily}, arch=${arch}\n` +
  `Input: ${workdir}/INPUT.md\n` +
  `Bootloader container: ${bootloader_path}\n` +
  `Boot assets (kernel side): ${workdir}/storage/ - ${assetStagingText(assetStaging)}\n` +
  `   The WORKFLOW staged them (scripts/analysis/extract_boot_assets.sh, from unpacked), so there is nothing\n` +
  `   left for a person to extract and you never tell the user to run that script. Judge assets_ok\n` +
  `   (checklist K1) on what is IN storage/: report assets_ok=false only when a needed asset is truly absent\n` +
  `   after staging, and say which one and why (the package has no such member / the staging failed -\n` +
  `   read its log).\n` +
  `Profile hints: ${abs(familyProfile)} (hints about WHERE to look, never values)\n` +
  familyContext() +
  `Architecture and family: pass --arch ${arch} --family ${familyFlag()} to EVERY disassemble.py call, and\n` +
  `--arch ${arch} to boot_stages.py - the carve yardstick and the disassembler mode depend on them, and the\n` +
  `default (arm64) judges an AArch32 image wrongly. A stage whose own derived arch differs gets that arch.\n` +
  `--family selects the string and size yardsticks carve_check measures against; a family with no\n` +
  `yardstick of its own gets none, and with no container-header evidence either carve_check answers\n` +
  `is_full null (undetermined) with a note. Report carve_check's answer as it is - carve_is_full true,\n` +
  `false or null, and for null the note as carve_note; never turn null into true or false. The caller\n` +
  `stops with BLOCKED_CARVE on false only; null goes on and is journaled as undetermined.\n` +
  archPromptNote() +
  `\nThis run emulates ONE chain: the container is loaded once and every stage after\n` +
  `the first is reached by the firmware's own code. Derive it in this order.\n\n` +

  `1. STAGE MAP - run it, do not eyeball it. The tool maps ONE image per run:\n` +
  `     bash "${PLUGIN}/scripts/env/python.sh" analysis/boot_stages.py ${shq(bootloader_path)} \\\n` +
  `       --arch ${arch} --profile ${socFamily} --origin container --out ${bootStages}\n` +
  `   A chain does not always live in one container. An image the first stage loads\n` +
  `   from the STORAGE (a later bootloader's partition) gets its own run:\n` +
  `     ... boot_stages.py <that image> --arch <its arch> --profile ${socFamily} \\\n` +
  `       --origin storage --partition <name> --out ${workdir}/notes/boot_stages_<name>.json\n` +
  `   The architecture belongs to the IMAGE, not to the run: a chain can mix ISAs, so one --arch for\n` +
  `   every image is wrong. The Architecture line above is the CONTAINER's. For each LATER image ask\n` +
  `   the tool for that image's own, and pass the answer to that image's boot_stages.py --arch (and to\n` +
  `   its disassemble.py calls):\n` +
  `     bash "${PLUGIN}/scripts/env/python.sh" analysis/boot_stages.py --detect-arch <that image>\n` +
  `   It prints ONE JSON object {arch, entry_signature, basis, confidence} and exits 0, "unknown"\n` +
  `   included. Exit 2 = the file cannot be read; exit 64 = you combined the flag with an image or\n` +
  `   --merge (your own mistake). Write the basis lines into ANALYSIS.md. "unknown" is an answer, not a\n` +
  `   default, and for a later image nobody else can decide it: run the stage map on it with\n` +
  `   --arch arm32 and with --arch arm64 and read the ENTRY SIGNATURE out of each - the two modes do\n` +
  `   not say "none" the same way. Under arm32 exit 3 = no entry signature. Under arm64 the tool NEVER\n` +
  `   exits 3 (its map succeeds for an AArch32 image and for random bytes alike, with an exec stage), so\n` +
  `   there a signature is a non-empty "entry_stubs" list in the JSON it wrote; an empty list is none.\n` +
  `   Keep the reading that has a signature. If neither has one, report arch_supported=false; if both\n` +
  `   do, do not pick one silently - record both in ANALYSIS.md and leave that image's stages unconfirmed.\n` +
  `   Say in ANALYSIS.md how each image's arch was decided (detect-arch, or the reading that had a signature).\n` +
  `   (The CONTAINER is different: its reading, provisional or not, is the caller's call and you never\n` +
  `   swap it for another one yourself.)\n` +
  `   Each run numbers its stages from 0. With several images, write the first run to\n` +
  `   ${workdir}/notes/boot_stages_container.json instead of ${bootStages}, then combine\n` +
  `   them in chain order with the tool (it renumbers the stages, records the image\n` +
  `   each came from, and re-derives nothing):\n` +
  `     bash "${PLUGIN}/scripts/env/python.sh" analysis/boot_stages.py --merge <first.json> <second.json> ... \\\n` +
  `       --out ${bootStages}\n` +
  `   A stage that\n` +
  `   no image carries (an EL3 monitor, a TEE, the kernel) is not derived by the tool;\n` +
  `   add one only with evidence you can cite (a load address read from a log, a\n` +
  `   trace PC) and mark its confidence honestly.\n` +
  `   Read the exit code. Exit 3 means NO entry signature was found in the image (a\n` +
  `   header-declared entry, a vector table at the payload start, a start-up stub).\n` +
  `   That is NOT "no stages": report arch_supported=false and stop - the caller\n` +
  `   raises BLOCKED_ARCH, and says it is a gap in the tool, not a limit of the\n` +
  `   firmware. Exit 0 is never arch_supported=false, even when a stage comes back\n` +
  `   unconfirmed. Only arm32 mode has this check: --arch arm64 never exits 3, so its exit\n` +
  `   code says nothing about a signature (the "entry_stubs" list does - see above).\n` +
  `   Then READ the JSON (schema v2: every stage has arch, origin, entered_by, entry_pc,\n` +
  `   anchors, confidence, container) and confirm each stage against the binary.\n` +
  `   state is "exec" (runnable), "encrypted" (skipped, needs a skip plan) or\n` +
  `   "unconfirmed" (the anchors did not converge: the candidates and the rejected\n` +
  `   anchors with their reasons are listed, and the stage is NOT runnable - it is not\n` +
  `   encrypted either, so it gets no skip plan; derive its base or leave it\n` +
  `   unconfirmed). confidence "derived" (one anchor, AArch64) and "cross_checked" (two\n` +
  `   independent anchors, AArch32) both count as confirmed; "unconfirmed" does not.\n` +
  `   For a stage that is not confirmed either find the literal anchor yourself or\n` +
  `   report its base as undetermined. A base with no anchor is a candidate, and building on a\n` +
  `   candidate costs a rebuild. Copy the container evidence and the anchors into\n` +
  `   ANALYSIS.md: a value only in your answer reaches nobody.\n` +
  `   Return the confirmed list as "stages": each entry needs\n` +
  `   {name, arch: "aarch32"|"aarch64", origin: "container"|"storage"|"handoff", partition,\n` +
  `    file_range, state: "exec"|"encrypted"|"unconfirmed", load_base, entry_pc, confidence}.\n` +
  `   The milestone list is built from this, so a stage you cannot place is a\n` +
  `   stage the loop cannot aim at.\n\n` +

  `2. SKIP PLAN. For each ENCRYPTED stage (not an unconfirmed one), say which executable stage the\n` +
  `   previous one must be redirected to, and PROVE the skip is safe: list the\n` +
  `   absolute addresses the next stage reads before it writes anything, and\n` +
  `   classify each as a hardware register (fine - the emulator models it) or a\n` +
  `   word the skipped stage wrote (a handoff that must be supplied, and that\n` +
  `   supply is a documented bypass). If you cannot classify one, say undetermined -\n` +
  `   do not assume it is a register.\n\n` +

  `3. HANDOFF SURFACE of the FIRST stage. It has no predecessor here, so\n` +
  `   whatever the boot ROM left it must be modelled. Find the slots it calls\n` +
  `   through (a constant address loaded, then an indirect call) and, for each,\n` +
  `   derive the contract from the ARGUMENT SETUP at the call sites - not from\n` +
  `   what the slot's position suggests. Report the count and each slot's\n` +
  `   evidence. The count is small and bounded; modelling the whole boot ROM is\n` +
  `   neither necessary nor possible.\n\n` +

  `4. INTERACTIVE SURFACE` +
  (surfaceDeclared ? ` (setup's hint: ${surface} - confirm or correct it)` : ' (no hint given)') +
  `.\n   A command table existing in the binary does NOT mean it is reachable:\n` +
  `   - UART: does the driver have a receive path (RBR read / rx polling)?\n` +
  `   - USB: which dispatchers exist, and do any reference the command table?\n` +
  `   Report bl_surface as "shell", "fastboot", or "none". "none" is a legitimate\n` +
  `   result, not a blocker: it means the bootloader logs and boots on without\n` +
  `   input (autoboot). The workflow then drops the surface milestone from the milestone list\n` +
  `   and the run OBSERVES whether the firmware really waits for input; it stops\n` +
  `   on that observation, never on your derivation. Say "none" when nothing has an\n` +
  `   input path, and do not invent a route to avoid it.\n\n` +

  `5. AUTOBOOT GATE INPUT PATTERN. The gate polls the console and counts a run\n` +
  `   of one byte (usually CR, 0x0d) before handing over; miss it and the\n` +
  `   surface is unreachable no matter what else is right. Disassemble the gate\n` +
  `   (the shell function's first bl) and write ${workdir}/input_plan.json.\n` +
  `   A bootloader with no surface has no such gate: write no file then.\n` +
  `     {"autoboot_interrupt": {"bytes": "\\r", "count": <N>,\n` +
  `      "contiguous": <bool>, "empty_poll_budget": <N>, "one_shot": <bool>,\n` +
  `      "gate_addr": "0x...", "evidence": "<disassembly line + bytes>"}}\n` +
  `   Every property the harness needs must be its OWN FIELD. If you cannot\n` +
  `   derive N, write no file - the harness then sends NO interrupt pattern at all (it has no\n` +
  `   built-in default to fall back on) and records the plan source as absent. Say undetermined in\n` +
  `   ANALYSIS.md and what would decide it: a gate that needs an interrupt then stays unreachable,\n` +
  `   which is an observation to report, not a gap to fill with a guessed pattern.\n\n` +

  `6. BOOT STORAGE. The bootloader reads the next stage from it, so the model\n` +
  `   must answer. Derive from the DTB (authoritative) the controller register\n` +
  `   bases and its interrupt. Derive from the bootloader's own strings the\n` +
  `   PARTITION NAMES it looks up - build_storage_image.py must synthesise the storage under\n` +
  `   those names.\n` +
  `   ⚠ Do NOT scan for 4-byte literals to find MMIO bases: AArch64 builds\n` +
  `   constants with MOVZ/MOVK, so a literal scan finds coincidental byte\n` +
  `   sequences and misses the real base. Confirm against the DTB.\n` +
  `   The KIND of storage (eMMC or UFS) is derived, never assumed: a device tree carries\n` +
  `   a UFS host node whether or not the board uses it. The workflow runs\n` +
  `   ${PLUGIN}/scripts/analysis/detect_storage.py before Build and again on the first bootloader log, and\n` +
  `   records its answer in ANALYSIS.md; you may run it yourself. "unknown" is an answer:\n` +
  `   record undetermined and let the first bootloader log decide. ${workdir}/storage_layout.json\n` +
  `   entries take kind (firmware|zero|synthesized|forged|modified; absent = firmware),\n` +
  `   size (bytes; a zero entry needs it), lba (a FIXED start, in blocks of this storage,\n` +
  `   derived from the bootloader) and vendor (a label), and the top level takes\n` +
  `   storage ("emmc"|"ufs", left out while unknown). A structure the firmware expects\n` +
  `   that no firmware image carries (a partition table of its own, boot parameters, a\n` +
  `   forged AVB chain) is written by you per firmware into storage/ and passed in as\n` +
  `   synthesized or forged - build_storage_image.py never builds vendor structures. A firmware\n` +
  `   partition whose bytes we edit is kind modified, and bypass_records.md records it (type I).\n` +
  `   A storage kind you cannot decide is not guessed: write undetermined and say what would decide it.\n\n` +

  `7. VERIFIED BOOT. Locate the bootloader's own verification (AVB or vendor):\n` +
  `   where the key store lives, what the vbmeta partition is called, whether\n` +
  `   hash/RSA are software in the image (then TCG runs them and no accelerator\n` +
  `   model is needed) or a hardware block (a crypto engine reached through a monitor\n` +
  `   call or MMIO). Report where the rollback index is read from.\n` +
  `   When the digest and signature code is SOFTWARE, the images are genuinely signed\n` +
  `   and verification is expected to PASS unpatched - anything suggesting otherwise is\n` +
  `   a finding, not a licence to patch. When the engine is HARDWARE, that premise is\n` +
  `   false and "pass unpatched" is not on offer. The honest order is: (a) model the\n` +
  `   engine so the digest is really computed; only if that is not feasible, (b) a\n` +
  `   labelled bypass - every one carries the F mark in bypass_records.md and the run reports\n` +
  `   verify_ok as reached_bypassed with the count. Never describe a stubbed comparison as a\n` +
  `   passed verification.\n` +
  `   RECORD WHICH CASE THIS IS as the \`hash_engine\` row in ANALYSIS.md - the shape and the rules are\n` +
  `   step 14d of ${abs('agents/firmware-analyzer.md')}: a table row \`| hash_engine | hardware or\n` +
  `   software | <evidence> |\` (the one-line form \`hash_engine: hardware (evidence: ...)\` is also read)\n` +
  `   whose evidence cell holds a 0x function address or SMC id of the digest path. While it is\n` +
  `   undecided write NO row (undetermined in the prose, and what would decide it): a row without a hex\n` +
  `   address does not count. ANALYSIS.md is append-only, so a corrected answer is a LATER row and the last\n` +
  `   one wins; never put the row inside a code fence. Only you write this row - a fixer must not.\n` +
  `   Without it boot-flow-fixer and verify.py's hash_engine state never see an answer, and\n` +
  `   check_repair.sh rejects a labelled (F) hash, digest or signature bypass that has no hardware row.\n` +
  `   Also write ${workdir}/status_tokens.txt - the firmware's OWN status lines about secure-boot\n` +
  `   enablement, device lock state and hash/signature mismatch, one string per line, each\n` +
  `   located at a file offset in this firmware. The verification report looks them up in the\n` +
  `   guest console and no script carries any; none located means no file.\n\n` +

  `8. MILESTONE TOKENS. The milestone list is one milestone per EXECUTABLE stage of the map you derive in\n` +
  `   item 1, then the surface milestone (named after bl_surface - "shell" or "fastboot"; none when it\n` +
  `   is "none"), then ${tailMilestones.length ? tailMilestones.join(', ') : `(nothing further at target ${target})`}.\n` +
  `   A stage's milestone is named \`<stage name>_entry\`: the stage's "name" in boot_stages.json, each\n` +
  `   character outside [A-Za-z0-9_.-] replaced by "_"; a name that repeats takes its stage index\n` +
  `   before the suffix ("<name><index>_entry"); a stage whose milestone would carry one of the tail's\n` +
  `   names gets no milestone (the kernel is a stage in the map, but kernel_handoff and early_kernel are\n` +
  `   the tail's). The workflow checks milestone_tokens.txt against the exact milestone list once you\n` +
  `   answer and sends back what does not match, so use these names and no others. Write\n` +
  `   ${workdir}/milestone_tokens.txt as "<milestone>\\t<token>[\\t<channel>]" lines,\n` +
  `   channel being "uart" (the default when the column is absent) or "memory_log" (the\n` +
  `   kernel log read out of guest RAM, see\n` +
  `   item 11). Use ONLY strings you located at a file offset in this firmware. The\n` +
  `   run script checks each against the emulator source, and anything the emulator\n` +
  `   also contains is treated as self-injection.\n` +
  `   A stage AFTER THE FIRST with no console string of its own (an EL3 monitor that prints\n` +
  `   nothing) gets NO token line: its entry is observed by its entry PC in the trace, and\n` +
  `   inventing a token for it is a guess. Say so in ANALYSIS.md. The FIRST stage is different:\n` +
  `   its entry is where the emulator itself puts the CPU, so seeing it execute proves nothing\n` +
  `   about the firmware - derive a token for it (its own first log line) or its milestone stays\n` +
  `   unobserved.\n\n` +

  `   \`kernel_handoff\` and \`early_kernel\` must NOT share a token. The bootloader\n` +
  `   printing "Starting kernel..." proves it reached the handoff, not that the\n` +
  `   kernel ran - a kernel that never executes leaves that line as the LAST line\n` +
  `   of the console. Derive \`early_kernel\` from the kernel image itself, banner\n` +
  `   first ("Linux version"), then alternates a running kernel prints (a line about\n` +
  `   freeing unused memory, the command line it received, ...) - each from a string\n` +
  `   in the KERNEL image. The two channels hold an alternate to different bars:\n` +
  `   - memory_log: an alternate counts only when its line carries a kernel timestamp and the\n` +
  `     task that printed it (the scan enforces that); when only an alternate is seen the run\n` +
  `     records that the banner was not observed.\n` +
  `   - uart: a plain string match - nothing checks a kernel timestamp or a task. Whatever the\n` +
  `     token, the run records the banner as NOT VERIFIED on this channel (never as observed),\n` +
  `     so prefer the banner itself and do not expect an alternate to be held to the memory_log bar.\n` +
  `   Put the channel the kernel's text actually arrives on in the third column: a kernel whose\n` +
  `   log goes to a RAM ring is "memory_log", not "uart".\n\n` +

  `9. KERNEL COMMAND LINE. Write ${workdir}/cmdline_plan.json.\n` +
  `   A kernel booting perfectly can print NOTHING: if the bootloader selects\n` +
  `   \`console=ram\`, its output goes to a RAM buffer and the console ends at\n` +
  `   "Starting kernel..." exactly as it would if the jump had failed. Silence is\n` +
  `   then not evidence of failure, and treating it as a boot hang sends fixers\n` +
  `   after a fault that does not exist.\n` +
  `     strings <bootloader> | grep -E 'console=|earlycon|bootargs'\n` +
  `   {"default": "<the one it selects>", "uart": "<console= plus earlycon= that\n` +
  `   reach the UART>", "partition": "<the partition the bootloader reads the command line\n` +
  `   from, exactly as storage_layout.json names it>", "source": "<free-text evidence: where the\n` +
  `   command line comes from>", "evidence": "<addresses>"}\n` +
  `   plus an optional "offset": <bytes from the start of that partition, default 0>.\n` +
  `   build_storage_image.py writes the "uart" line into the partition the plan names - or into the one\n` +
  `   "source" names, only when that text is exactly a partition name. This is NOT a bypass - it\n` +
  `   uses the bootloader's own path and both strings already exist in the firmware.\n` +
  `   If the command line does not come from a partition on this firmware (built into the\n` +
  `   bootloader, or carried by the boot image header), write NO "partition" and put the real\n` +
  `   origin in "source": build_storage_image.py then writes nothing and prints warning_cmdline. ` +
  (familyFlag() === 'exynos'
    ? `A plan that\n` +
      `   names no partition at all (no "partition", no "source") falls back to a partition literally\n` +
      `   called param and prints warning_cmdline_target - that name is a guess, so name the partition.\n` +
      `   Both are warning_* keys: the Build step reports them to the supervisor. Do not guess.\n\n`
    : `A plan that\n` +
      `   names no partition at all (no "partition", no "source") writes nothing for this family either:\n` +
      `   the param fallback belongs to one family's layout and build_storage_image.py is told --family ${familyFlag()}, so it\n` +
      `   never guesses a partition name here. Name the partition. warning_cmdline is a warning_* key:\n` +
      `   the Build step reports it to the supervisor. Do not guess.\n\n`) +

  `10. KERNEL SIDE (needed for the upper milestones): boot image layout, whether a\n` +
  `   ramdisk exists (ramdisk_size=0 means system-as-root - there is no\n` +
  `   initramfs and userspace does not exist until storage works), DTB skeleton\n` +
  `   (cpu / memory / GIC / UART / storage node), and the security check sites.\n` +
  (target === 'bootloader' ? '' :
  `   Report storage_driver {form: "module" | "builtin" | "absent", evidence} (checklist K4 of your\n` +
  `   instructions): only "absent" - no vendor .ko AND no driver in the kernel image - stops the run, and\n` +
  `   the caller then records BLOCKED_KO from your answer, so quote the evidence that decides it.\n` +
  `   Search for the drivers of THE STORAGE THIS BOARD BOOTS FROM, not of one kind by habit: decide the kind first\n` +
  `   (item 6: the DTB's storage node, detect_storage.py; "unknown" is an answer) and grep the names that kind\n` +
  `   uses - eMMC: the mmc block and sdhci / dw_mmc host-controller drivers and the host driver the DTB node's\n` +
  `   compatible string names; UFS: ufshcd and the host driver the DTB node names. A search that tries only the\n` +
  `   other kind's names finds nothing and would read as "absent", which stops a run that can reach rootfs.\n` +
  `   "absent" needs evidence that names each command you ran (find over the .ko files, strings | grep over\n` +
  `   the kernel image) and its hit count. Without that - no evidence, or no count - the caller treats it as\n` +
  `   unconfirmed and does NOT stop: when you could not run the search or the storage kind is open, leave\n` +
  `   storage_driver out, write undetermined in ANALYSIS.md and say what would decide it.\n`) +
  `   Kernel patch sites, if the kernel genuinely needs any, go into\n` +
  `   ${workdir}/kernel_patch_sites.json as patch_kernel.py reads them\n` +
  `   ([{"off","expected","new","why"}], each derived from the kernel image and\n` +
  `   pre-image checked). No sites derived means no file: Build then skips the patch.\n\n` +

  `11. MEMORY-DUMP CHANNEL. If the kernel's log cannot reach the UART (a RAM console:\n` +
  `   pstore / ramoops), the UART stays silent while the kernel runs - silence is then\n` +
  `   not failure, and the kernel log is read out of guest RAM by the host instead.\n` +
  `   Where that ring lives is DERIVED, never typed: from the bootloader's reserved\n` +
  `   memory table or the kernel command line it builds (ramoops.mem_address / mem_size /\n` +
  `   console_size), or the device tree. Write ${workdir}/memory_log_plan.json:\n` +
  `     {"channel": "memory_log", "region_base": "0x..", "region_size": <N>,\n` +
  `      "console_size": <N or 0>, "source": "lk_log|cmdline|dtb", "evidence": "<the line>"}\n` +
  `   ONLY when region_base AND region_size are derived; otherwise write no file. console_size is\n` +
  `   the ring's own size when a source gives it, and 0 when none does (what\n` +
  `   memory_log_observer.py derive writes): the scan then assumes the whole region is the ring, which\n` +
  `   lengthens the interval between dumps - say console_size is undetermined in ANALYSIS.md, never invent one.\n` +
  `   Prefer the tool over typing the region (it refuses conflicting sources and prints the evidence line):\n` +
  `     bash "${PLUGIN}/scripts/env/python.sh" run/memory_log_observer.py derive --bootloader-log <console> \\\n` +
  `       [--cmdline <text>] --out ${workdir}/memory_log_plan.json\n` +
  `   The one source it cannot read is a DTB reserved-memory node - a region read from one is written\n` +
  `   by hand with the node path as its evidence and flagged in ANALYSIS.md as hand-read. The bootloader's\n` +
  `   own log is a runtime artifact, so the workflow also tries that derivation on the first iterations'\n` +
  `   console (it writes a plan only when it finds console_size as well) - not finding the plan here is\n` +
  `   not an error. Record the evidence line in ANALYSIS.md.\n` +
  `   The scan accepts a kernel log line as running-kernel evidence only with a kernel timestamp and\n` +
  `   the TASK that printed it, read from a \`[pid:comm]\` prefix - a shape confirmed on ONE kernel\n` +
  `   only. If this kernel's ring lines carry the task in another shape, derive that shape from the\n` +
  `   ring's own lines (quote them in ANALYSIS.md) and write ${workdir}/kernel_task_regex.txt: its first\n` +
  `   non-empty line is ONE regular expression (the subset ERE and Python re share) whose first\n` +
  `   capture group is the task name (without a group the whole match is the name). It is SEARCHED,\n` +
  `   not anchored, in the first 64 characters of each kernel line's text (the part after the\n` +
  `   timestamp); a regex that does not compile is reported on the iteration's stderr and the default\n` +
  `   shape applies. The iteration script hands it to the scan. Do NOT set an\n` +
  `   environment variable for it - the iteration command carries none, so a variable you set never\n` +
  `   reaches the scan. No file means the default shape.\n\n` +

  `First record the phase:\n` +
  `  bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" phase "Analyze (firmware-analyzer prior)"\n` +
  `  bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" start analyze\n\n` +
  `Work through the eleven items above and append everything to ANALYSIS.md - one\n` +
  `accumulating record for this firmware, never overwritten.\n` +
  `Anything you cannot derive stays "undetermined" with a confirm plan. Never borrow ` +
  `values from another device or build.\n\n` +
  `Write ANALYSIS.md in concise English - the user reads it.\n` +
  DOC_STYLE + `\n` +
  `When finished:\n` +
  `  bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" metric phase=Analyze ` +
  `event=analyze_end timer=analyze tokens_total=${budget.spent()}`
  )
}

function rederivePrompt(open) {
  return (
    `Run in mode=prior, but re-derive ONLY the stage map.\n` +
    `The first pass left ${open.length} stage(s) unconfirmed: ${stageSummary(open)}.\n` +
    `target=${target}, soc_family=${socFamily}, arch=${arch}\n` +
    `Stage map: ${bootStages} - for each unconfirmed stage read base.candidates and\n` +
    `base.rejected_anchors (each rejected anchor carries its reason). Container: ${bootloader_path}\n` +
    familyContext() +
    `Do not accept a candidate because it is the only one: a base is confirmed only when TWO\n` +
    `independent anchors land on the same value. Look for the anchor that was missing - the\n` +
    `header's own load address, the literal a self-relocating stub compares against, pointers\n` +
    `into strings - and say which one you found. If none exists, leave the stage unconfirmed\n` +
    `and say what evidence would decide it; do not report a value you did not derive.\n` +
    `Append what you found to ANALYSIS.md (never overwrite it). Return the full "stages" list as\n` +
    `before, plus arch_supported (false only if no entry signature exists at all).\n` +
    DOC_STYLE
  )
}

function tokenFixPrompt(found) {
  return (
      `Run in mode=prior, but ONLY correct ${workdir}/milestone_tokens.txt against the exact milestone list.\n` +
      `target=${target}, soc_family=${socFamily}\n` +
      `The loop counts exactly these milestone names: ${goals.join(', ')}\n` +
      `Stage milestones, and the stage of ${bootStages} each one stands for:\n` +
      stageMilestoneEntries.map(e => `  ${e.milestone}  <- stage "${e.stage}" (index ${e.index}${e.entry_pc ? `, entry ${e.entry_pc}` : ''})`).join('\n') + '\n' +
      (stagesWithoutMilestone.length
        ? `Stages that have NO milestone (the common tail owns the name): ${stagesWithoutMilestone.join(', ')}\n` : '') +
      `What the workflow found wrong: ${found.join(' / ')}\n` +
      familyContext() +
      `Rules:\n` +
      `- A line whose milestone is a stage's name (or any spelling of it) becomes that stage's exact milestone\n` +
      `  name above. Never move a token to a different stage: the string stays with the stage it was\n` +
      `  located in.\n` +
      `- A line naming no milestone on the milestone list and no stage is dropped.\n` +
      `- ${firstStageEntry ? `The first stage's milestone ${firstStageEntry.milestone}` : 'The first stage'} needs a token of its own: its first\n` +
      `  console line, a string you located at a file offset in this firmware. If it prints none, write\n` +
      `  NO line and say so as undetermined in ANALYSIS.md - never invent one, and do not borrow another stage's.\n` +
      `- Change no other file except ANALYSIS.md, where you append (never overwrite) what you changed.\n` +
      DOC_STYLE
  )
}

function buildPrompt(diagnosis) {
  const again = diagnosis != null
  const storageFlag = storageKind === 'emmc' || storageKind === 'ufs' ? ` --storage ${storageKind}` : ''
  const storageUndecided = storageKind !== 'emmc' && storageKind !== 'ufs'
  const offerStorageHci = storageKind === 'ufs' || (storageUndecided && familyFlag() === 'exynos')
  const machineFile = `hw/arm/${machine.replace(/-/g, '_')}.c`
  return (
  (again
    ? `REBUILD. The loop could not fix this from inside, so the emulator premise ` +
      `itself is under review.\n` +
      `Supervisor diagnosis: ${diagnosis.reason}\n` +
      `Emulator-level change to make: ${diagnosis.change}\n` +
      `Apply exactly that change and rebuild. Keep every other derived value as ` +
      `it is - this is a premise correction, not a rewrite. Append the four-field ` +
      `bypass entry to bypass_records.md if the change is a bypass.\n\n`
    : '') +
  `Generate the emulator source, integrate it into QEMU and build.\n` +
  `model=${model}, machine name=${machine}, target=${target}\n` +
  `Stages (${bootStages}, schema v2): ${stageSummary(stagesNow) || '(none derived)'}\n` +
  `Boot storage: ${storageKind} (basis ${storageBasis})\n` +
  familyContext() + `\n` +
  `READ FIRST. Before you write or change anything, open every file named on the "SoC boot hangs:"\n` +
  `and "Runbook:" lines above (absolute paths; "(none)" means there is nothing to read for that\n` +
  `line). They hold shapes, the order an emulator of this kind is brought up in, and the failure\n` +
  `signatures - never values. An emulator built without reading them repeats what they already\n` +
  `explain, and the chip values still come only from ANALYSIS.md and ${bootStages}.\n\n` +
  `1. Record the phase: bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" phase ${again ? '"Rebuild"' : '"Build"'}\n` +
  (mixedChain
    ? `★ This chain has AArch32 stages. ${abs('templates/emulator.c.tmpl')} models ONE AArch64 CPU\n` +
      `   and would produce a wrong emulator rather than a failure, so do NOT use it. Start\n` +
      `   from ${abs('templates/emulator_mixed_arch.c.tmpl')}: it is STRUCTURE ONLY (which CPU is\n` +
      `   created first, the interrupt controller, the handoff between the AArch32 and the\n` +
      `   AArch64 CPU, memory, shadow windows over the peripherals, a patch-ledger engine)\n` +
      `   and every chip value in it is a {{PLACEHOLDER}}. Fill each one from ANALYSIS.md and\n` +
      `   boot_stages.json - and ONLY from those. A value not derived yet stays a comment\n` +
      `   ("undetermined - confirmed at step N"), never a plausible number.\n` +
      `   ${abs('examples/a136u-mt6833/')} shows what a filled emulator looked like for ONE device.\n` +
      `   Read it for structure; its values are not borrowable - not an address, not an\n` +
      `   offset, not a patch. The family runbook above says in what order to bring a\n` +
      `   emulator of this kind up. The core patch it needs (an AArch32 CPU under TCG) is\n` +
      `   already applied by the workflow (--family ${corePatchFamily()}); do not apply it again.\n` +
      `   ★ ADDRESS WINDOWS TABLE. Every window the emulator opens, every read override and every\n` +
      `   injected or assumed value is also one row of a table headed "address windows" in\n` +
      `   ${analysisDoc}: the classifier and the fixers read ANALYSIS.md, not the emulator source, so a\n` +
      `   fact only in the source reaches nobody. Its columns are defined once, in the Conventions\n` +
      `   block at the top of ${abs('templates/emulator_mixed_arch.c.tmpl')} - read them there and use\n` +
      `   them exactly; they are not repeated here. Append the rows (ANALYSIS.md is never overwritten),\n` +
      `   one per window, override and assumed value, and write undetermined in a cell you cannot derive.\n` +
      `   If you cannot fill the template from derived facts alone, report build_ok=false\n` +
      `   saying which values are missing - do not guess.\n`
    : `★ Single-architecture chain: ${abs('templates/emulator.c.tmpl')} models it. The core patch\n` +
      `   set is already applied by the workflow (--family ${corePatchFamily()}).\n`) +
  `★ STAGE PLACEMENT. Place each executable stage as ${bootStages} records it, by its origin:\n` +
  `   - origin "container": load the container ONCE and memcpy the stage to its load base.\n` +
  `     Do not carve the file, and do not load a stage the map marked encrypted or unconfirmed.\n` +
  `   - origin "storage": the emulator does NOT place it. An earlier stage reads it from the\n` +
  `     boot storage and loads it itself; copying it in would skip the firmware's own read.\n` +
  `   - origin "handoff": entered by the previous stage's own code (a monitor call, a warm\n` +
  `     reset). The emulator neither loads it nor jumps to it; it models what that code needs.\n` +
  `   Do not assume the chain lives in one container - the map says where each stage is.\n` +
  `★ ENTRY_PC is not LOAD_BASE. File offset 0 is the container header: entering\n` +
  `   there executes header bytes as instructions and traps on the first word.\n` +
  `   Use the first stage's derived entry_pc (absolute, in the map). If it is\n` +
  `   undetermined (the stage is unconfirmed, entry_pc is null), report build_ok=false and\n` +
  `   say so - do NOT fall back to the load address, which costs several iterations and two\n` +
  `   rebuilds to undo.\n` +
  `★ CPU STATE comes from the stage itself, per stage arch. An AArch64 stage: whichever\n` +
  `   vbar_el* its entry stub writes is the exception level it expects, and boot_stages.json\n` +
  `   records that; set has_el3 from it. An AArch32 stage: its arch and entry instruction\n` +
  `   set (entry_isa) are in the map, and the mode its start-up code sets is in ANALYSIS.md;\n` +
  `   if entry_isa is null do not set the Thumb bit by assumption. Do NOT default either\n` +
  `   way - a first stage that writes vbar_el3 needs EL3, and the opposite default breaks\n` +
  `   it silently.\n` +
  `★ SKIP REDIRECT. For each ENCRYPTED stage, redirect the previous stage's\n` +
  `   entry to the next executable stage's entry, per the skip plan in ANALYSIS.md.\n` +
  `   Record each as a four-field bypass. Never synthesise a value to stand in\n` +
  `   for a skipped stage - if a later stage needs one, that is a finding.\n` +
  `★ The emulator must not create console input, and must not create console TEXT. No\n` +
  `   function may fill the RX buffer except the chardev receive callback; the interrupt\n` +
  `   pattern and the command come from scripts/run/uart_harness.py outside QEMU. The one\n` +
  `   place the emulator writes to the UART is the single TX path; QEMU's own diagnostics\n` +
  `   go through info_report / warn_report (stderr), never printf.\n` +
  `2. Fill ` +
  `${mixedChain ? abs('templates/emulator_mixed_arch.c.tmpl')
                : abs('templates/emulator.c.tmpl') +
                  (offerStorageHci ? ` plus ${abs('templates/ufs_controller.c.tmpl')}` : '')} ` +
  `with values derived in ANALYSIS.md and write ` +
  `${workdir}/emulator/emulator.c.\n` +
  `   Never invent a value that was not derived. Mark undetermined slots with a ` +
  `   comment instead of guessing.\n` +
  `   The storage model follows the STORAGE: ${storageKind === 'emmc'
      ? 'eMMC, so model the eMMC controller (the SD/MMC host controller the DTB node names) and do ' +
        'NOT use ufs_controller.c.tmpl, which is a UFS host controller'
      : storageKind === 'ufs'
        ? 'UFS, so ufs_controller.c.tmpl applies - as a skeleton: its window names and return values are ' +
          'examples to be derived from ANALYSIS.md, not values to keep'
      : offerStorageHci
        ? 'undecided - ufs_controller.c.tmpl is offered for this family but is only a skeleton (its window ' +
          'names and return values are examples to be derived); model nothing the evidence does not ' +
          'support, and say undetermined'
        : 'undecided - no storage template is offered while the storage is open (ufs_controller.c.tmpl is ' +
          'a UFS skeleton written for one family); model nothing the evidence does not support, and say undetermined'}.\n` +
  `3. Synthesise the boot storage the bootloader reads the next stage from:\n` +
  `   bash "${PLUGIN}/scripts/env/python.sh" build/build_storage_image.py "${workdir}" --out ${workdir}/storage/storage.img${storageFlag} --family ${familyFlag()}\n` +
  `   --family ${familyFlag()} picks the default layout and the command-line fallback this family has; a family\n` +
  `   that has none gets a neutral layout and a command line written only to the partition the plan or\n` +
  `   the manifest names (otherwise warning_cmdline).\n` +
  `   Its GPT partition names must be the ones derived from the bootloader's own\n` +
  `   strings. A name we invented is a partition the firmware will never find.\n` +
  `   Set "storage" in ${workdir}/storage_layout.json to ${storageKind === 'emmc' || storageKind === 'ufs'
      ? `"${storageKind}"` : 'nothing (leave the key out while it is undecided)'}. The image keeps the\n` +
  `   name storage/storage.img whatever the storage: the run script and the emulator look it up by that.\n` +
  `   Report every warning_* key build_storage_image.py prints (an undecided storage, a zero entry with\n` +
  `   no size, duplicate names) in build_warnings, verbatim.\n` +
  (target === 'bootloader' ? ''
    : `   Kernel patch sites exist only if the analyst derived them (${workdir}/kernel_patch_sites.json).\n` +
      `   If that file is there:\n` +
      `   bash "${PLUGIN}/scripts/env/python.sh" build/patch_kernel.py ${workdir}/storage/Image ${workdir}/storage/Image.patched ` +
      `${workdir}/kernel_patch_sites.json\n` +
      `   patch_kernel.py refuses to apply on a pre-image mismatch - report that as is. If the\n` +
      `   file is not there there is nothing to patch: do not call it, and do not write an\n` +
      `   empty table. The bootloader reads the kernel from the STORAGE, so a patched file only\n` +
      `   reaches the boot if the storage is built from it - that is an image modification\n` +
      `   (kind modified, bypass type I) and bypass_records.md must say so.\n`) +
  `4. Copy it into the QEMU tree as ${machineFile} and register\n` +
  `   it in hw/arm/meson.build. That exact name matters: every later iteration syncs\n` +
  `   the workspace source to the tree with scripts/build/sync_emulator.sh, which finds\n` +
  `   the target by that name. Record what you touched, so the next firmware's Build can\n` +
  `   put the tree back (only the files you actually edited or added; the script decides\n` +
  `   modified-or-added from the pristine tarball and exits 3 if it cannot - report that):\n` +
  `   bash "${PLUGIN}/scripts/build/qemu_source.sh" record hw/arm/meson.build ${machineFile}\n` +
  `   (add hw/arm/Kconfig if you edited it). Then\n` +
  `   bash "${PLUGIN}/scripts/build/sync_emulator.sh" "${workdir}" ${machine}\n` +
  `   cd ~/qemu-build/qemu-10.2.2/build && ninja qemu-system-aarch64\n` +
  `5. A build error must be reported verbatim with build_ok=false. Never guess a fix.\n` +
  `6. Confirm registration: qemu-system-aarch64 -M help | grep ${machine}\n` +
  `7. Ensure ${workdir}/emulator/bypass_records.md exists (header only is fine).\n` +
  `   That file is user-facing.\n` + DOC_STYLE +
  `8. bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" metric phase=Build ` +
  `event=build_end tokens_total=${budget.spent()}`
  )
}

function escalationPrompt(iteration, goal, obs, focus) {
  return (
    `Run in mode=escalation. Iteration ${iteration}, goal ${goal}.\n` +
    `The run is stalled or the boot hang is unrecognised.\n` +
    `Execution state: ${executionStateText(obs)}\n` +
    `Originating exception block: ${obs?.origin_block}\n` +
    `Summary log: ${obs?.summary}\nFull trace: ${obs?.trace}\n` +
    channelsText(obs, iteration) +
    familyContext() + `\n` +
    (focus ? `FOCUS: ${focus}\n\n` : '') +
    `Start from the ORIGINATING exception, not from the last FAR in the trace. ` +
    `Under a nested abort the handler faults on its own context save and FAR ` +
    `walks for millions of iterations; that address is a consequence of the ` +
    `recursion, and deriving a mechanism for it produces a boot hang that ` +
    `cannot be fixed because it was never the cause.\n` +
    `Derive what is actually executing at that address, who called it, or where ` +
    `the value comes from. Disassemble; do not guess.\n\n` +
    `THEN WRITE WHAT YOU FOUND DOWN. Append a row to the "## Boot Hangs" table ` +
    `in ${analysisDoc} - one accumulating record for this firmware. A finding that ` +
    `stays in your answer reaches nobody: the classifier and the fixers read that ` +
    `table, so an unwritten fact is the same as no fact.\n` +
    `Columns: signature | observation | mechanism with evidence | owning fixer | ` +
    `change to try.\n` +
    `The owning-fixer column holds one of the three fixer names (${KNOWN_FIXERS.join(', ')}) or the ` +
    `literal word build. build is a build-layer row: the mechanism is a premise the emulator was ` +
    `built on (entry level, entry PC, load address, CPU creation order) and no fixer can reach ` +
    `it, so no fixer is named - a fixer is never named for a premise only a rebuild can change.\n` +
    `If the question is WHERE THE DIGEST IS COMPUTED (the stall sits at a verified-boot comparison, an SMC to a ` +
    `monitor, a crypto engine's registers), the answer is one more row, not a boot-hang row: the ` +
    `\`hash_engine\` row of ANALYSIS.md, in the shape step 14d of ${abs('agents/firmware-analyzer.md')} defines ` +
    `(\`| hash_engine | hardware or software | <evidence with a 0x function address or SMC id> |\`). Write it ` +
    `only when the digest path is read and decided; undecided means NO row. Only you write it - a fixer ` +
    `must not, and without a hardware row check_repair.sh rejects a labelled hash bypass.\n` +
    `If the mechanism is still undetermined, write no row. A row without a ` +
    `derived mechanism is a guess, and a guessed row sends a fixer down a wrong ` +
    `branch.`
  )
}

function memoryLogEvidencePrompt(iteration, plan) {
  return (
    `Record a derived fact. ${workdir}/memory_log_plan.json was just written by ` +
    `scripts/run/memory_log_observer.py derive from the bootloader's own console of iteration ${iteration}.\n` +
    `Plan: ${JSON.stringify(plan.plan ?? {})}\n` +
    `Append to ${analysisDoc} (never overwrite it) a short section "Memory-dump channel": where the ` +
    `kernel log lives in RAM (region, size, ring capacity), the evidence line it came from ` +
    `QUOTED VERBATIM (it is in the plan's "evidence" field), and what follows from it - the ` +
    `UART may stay silent while the kernel runs, the host reads the ring out of RAM instead, ` +
    `and silence is not failure. Do not re-derive and do not change the plan file; if the ` +
    `evidence line does not support the numbers, say so in the section and in your answer.\n` +
    familyContext() + DOC_STYLE
  )
}

function supervisorPrompt(iteration, goal, obs, derivedTable) {
  const recent = iterationLog.slice(-6)
  return (
    `Iteration ${iteration}, current goal "${goal}" (milestone list: ${milestonesArg}).\n` +
    `Execution state file: ${workdir}/execution_state.json\n` +
    `Execution state: ${executionStateText(obs)}\n` +
    `Stop conditions: ${JSON.stringify({
      stop: obs?.stop, stop_reason: obs?.stop_reason, stall_count: obs?.stall_count,
      escalate_to_analyst: obs?.escalate_to_analyst,
      suspect_prior_bypass: obs?.suspect_prior_bypass,
      best_milestone: obs?.best_milestone,
      best_progress: obs?.best_progress,
      futile_changes: obs?.futile_changes,
      needs_layer_review: obs?.needs_layer_review,
    })}\n` +
    `Observed milestone: ${obs?.milestone}, provenance check injected: ${obs?.injected}\n` +
    `Milestones observed so far: ${[...observedMilestones].join(', ') || '(none)'}\n` +
    (activeSurface === 'none'
      ? `Surface: none - the milestone list has NO surface milestone; autoboot is ${autobootState}. Only an iteration ` +
        `OBSERVED parked on the console (polling it, nothing new reached, iteration after iteration) counts ` +
        `as "waiting for input"; the workflow stops on that measurement alone, never on the ` +
        `derivation that there is no surface.\n`
      : '') +
    familyContext() +
    channelStateText() +
    `Boot depth this iteration: ${obs?.console_uniq ?? 0} distinct console lines ` +
    `(best so far ${obs?.best_progress?.uniq ?? 0} in iteration ${obs?.best_progress?.iteration ?? '-'}). ` +
    `On a single-milestone list this is the only measure of forward motion - a milestone ` +
    `of "none" does not mean the boot went nowhere.\n` +
    channelsText(obs, iteration) +
    (obs?.kernel_moving === true
      ? `The kernel log is moving (deeper than ever before) while the UART may sit still: ` +
        `that is a boot in progress, not a stall.\n`
      : '') +
    (obs?.timeout_bound === true
      ? `★ A longer run produced MORE console (${obs?.console_bytes}B → ` +
        `${obs?.probe_console_bytes}B). This wall is the run timeout, not the ` +
        `firmware. Do not send a fixer after a boot hang that is our own clock.\n`
      : obs?.timeout_bound === null || obs?.timeout_bound === undefined
        ? `timeout_bound is null: the longer-run probe did NOT run this iteration, so ` +
          `nothing is known about whether the wall is our clock. Treat it as ` +
          `unmeasured, not as "measured and it is the firmware".\n`
        : '') +
    (`INPUT PATH THIS ITERATION - check this BEFORE naming a boot hang.\n` +
        `  prompt observed: ${obs?.prompt_seen}   command sent: ${obs?.command_sent}\n` +
        (obs?.rx_reported
          ? `  the firmware read ${obs?.rx_served} of our bytes across ` +
            `${obs?.rx_polls} console polls\n`
          : `  the emulator does not report RX consumption, so how much of our ` +
            `input the firmware actually took is unknown (rebuild picks up the ` +
            `counters from ${abs('templates/emulator.c.tmpl')})\n`) +
        (obs?.input_starved
          ? `  ★ STARVED: the gate polled and got none of our bytes. This is the ` +
            `harness, not the firmware. Do not prescribe a fixer for it.\n`
          : '') +
        `  Details: ${obs?.input_summary ?? '(none)'}\n` +
        `BOOT STORAGE: partition table = ${obs?.storage_partition_table ?? 'unknown'}` +
        (obs?.storage_partition_table === 'missing'
          ? ` (${obs?.storage_token ?? ''})\n` +
            `  The storage is MODELLED here, so this is not a boundary: the image ` +
            `we synthesised is wrong. Route it to machine-file-fixer as ` +
            `partition_table_unavailable and check the GPT signature offset ` +
            `against the block size the controller reports. Every downstream ` +
            `failure - partition lookups, environment, loading the next stage - ` +
            `follows from this one, so do not name them separately.\n`
          : `\n`)) +
    `Recent iterations: ${JSON.stringify(recent)}\n` +
    `Derived boot hangs (${analysisDoc}):\n${derivedTable}\n` +
    `Emulator sources: ${workdir}/emulator/   Bypasses: ${workdir}/emulator/bypass_records.md\n` +
    `Emulator premises in force: has_el3, entry EL / CPU mode per stage, entry PC, load ` +
    `address, memory skeleton, the CPU types and the order they are created in, the boot ` +
    `storage kind (${storageKind}, basis ${storageBasis}) - all set at Build time, none of them ` +
    `reachable by a fixer.\n` +
    (buildWarnings.length
      ? `Build warnings (each is a premise nobody derived): ${buildWarnings.join(' / ')}\n`
      : '') +
    `Fixers implemented: ${KNOWN_FIXERS.join(', ')} ` +
    `(domains in ${abs('rules/repair_rules.yaml')} - read it before prescribing).\n` +
    `If no implemented fixer's domain contains the fault, route "firmware-analyzer" with the ` +
    `question in treatment_plan: it needs deriving before anyone can own it. Do not force a fit ` +
    `onto a fixer whose domain does not contain the fault - that produces a decline and wastes ` +
    `the iteration.\n\n` +
    (obs?.needs_layer_review
      ? `★ ${obs?.futile_changes} changes have been tried (applied, or rolled back by the check) ` +
        `and the execution state did not move. Treating the symptom is not working. READ the emulator sources ` +
        `and the derived facts and judge the layer before routing anywhere.\n`
      : '') +
    `A bypass is a hypothesis about the hardware, and some of them turn out to be ` +
    `wrong. When an iteration's evidence CONTRADICTS the mechanism an earlier bypass ` +
    `assumed - not merely "it did not help" - route "revert" with ` +
    `revert={iteration, reason}. Everything after that iteration stays; only that change ` +
    `comes out. Leaving a disproven bypass in place makes every later change rest ` +
    `on a model you know is false, and it corrupts the bypass list that ` +
    `verification reports.\n` +
    `Choose a route. If stop is true you may only answer route="stop".\n` +
    `Iteration count and elapsed time are not stop reasons: when stop is false, keep going.`
  )
}

function classifierPrompt(iteration, goal, obs, derivedTable, sup, guestResetNoKernel) {
  return (
    `Iteration ${iteration}, goal ${goal}, target ${target}.\n` +
    `Execution state: ${executionStateText(obs)}\n` +
    `(full file: ${workdir}/execution_state.json, provenance check injected=${obs?.injected})\n` +
    `Originating exception block: ${obs?.origin_block}\n` +
    `Match on the ORIGIN. A storm's trailing FAR walks with every run and is not ` +
    `the boot hang; naming it produces a category no fixer can act on.\n` +
    `Console: ${obs?.console}\nSummary: ${obs?.summary}\nFull trace if needed: ${obs?.trace}\n` +
    `Registry: ${abs('rules/repair_rules.yaml')} - only these fixers exist: ` +
    `${KNOWN_FIXERS.join(', ')}\n` +
    `Knowledge tables: ${KNOWLEDGE}. Do not match ` +
    `a class from a chain position this run has not reached yet; a boot hang ` +
    `named ahead of where the run actually is is ` +
    `not this run's fault.\n` +
    familyContext() +
    channelStateText() +
    channelsText(obs, iteration) +
    (obs?.run_fault === true
      ? `★ QEMU aborted after the guest had already printed: an emulator-source defect, not an ` +
        `environment problem (qemu_abort). The assert names the QEMU source file and function: ` +
        `${obs?.run_fault_line ?? '(not in stderr)'}\n`
      : '') +
    (guestResetNoKernel
      ? `★ guest_reset_signal is true and early_kernel was NOT reached: a reset or watchdog ` +
        `block was touched right after the kernel jump. Candidate boot hang: ` +
        `guest_reset_after_jump - a HYPOTHESIS from the family table, no fixer owns it yet. ` +
        `Name it with low confidence if the rest of the observation fits, and say it is ` +
        `unconfirmed; do not rank a fixer for it.\n`
      : '') +
    (activeSurface === 'none'
      ? `Surface: none - this milestone list has no surface milestone (autoboot ${autobootState}). A stop ` +
        `at a console prompt is not a missing surface milestone.\n`
      : '') +
    `Derived boot hangs for THIS firmware (accumulated in ${analysisDoc}):\n` +
    `${derivedTable}\n` +
    `Match against these as well as the knowledge tables - they were derived from ` +
    `this exact target, so they outrank a generic signature.\n` +
    `Already attempted changes: read change_key values from ${workdir}/iterations.jsonl\n` +
    (sup?.suspect_prior_bypass || obs?.suspect_prior_bypass
      ? `The run is stalling. Before blaming anything new, suspect the side effects ` +
        `already recorded in emulator/bypass_records.md.\n`
      : '') +
    `Name the boot hang and rank the fixers that own it. ` +
    `"unknown" is a correct answer when nothing matches - do not force a fit.`
  )
}

function fixerPrompt(iteration, goal, obs, cls, derivedTable, sup, declined) {
  return (
    `Iteration ${iteration}, goal ${goal}.\n` +
    fixerContext(iteration, obs, cls, derivedTable, sup?.suspect_prior_bypass) +
    `If one of these matches the execution state, apply its "Change to try" - it was ` +
    `derived from this exact target with evidence attached.\n` +
    (declined.length
      ? `Already declined this iteration: ${declined.join('; ')}. You are next in the ` +
        `ranking, so read the mechanism yourself before assuming it is not yours.\n`
      : '') +
    (sup?.treatment_plan
      ? `Supervisor's treatment plan: ${sup.treatment_plan}\n` +
        `That is a direction, not a patch. If it does not hold up against what you ` +
        `read, say so - you own this change, and you are the one who answers ` +
        `no_new_change.\n`
      : '') +
    `\nMake your one change now, or decline: not_mine=true when this is not your area (do not ` +
    `force a fix), no_new_change=true when you have no untried change left.\n` +
    `Answer with fixer, change (type, target, description; encoding and pre_image only for a ` +
    `byte patch, otherwise null), change_key, rationale and one_line_progress. Set not_mine or ` +
    `no_new_change only to decline.\n` + DOC_STYLE +
    FIXER_RULES
  )
}

function verifierPrompt({ negative, stage1, prep, vIteration, vTrace, hashEngineMeasured }) {
  return (
  `This is stage 2 of the provenance checks (3 blocking checks).\n\n` +
  `1. Stage 1 (the script measurement) was already run by the workflow` +
  `${negative.performed ? ', a second time after the negative iteration' : ''}; ` +
  `${workdir}/provenance_report.json is current` +
  `${stage1 ? ` (script verdict ${stage1.verdict}, checks ${stage1.checks_passed ?? '?'}/${stage1.checks_total ?? PROVENANCE_CHECKS}` +
             `, verify_bypass.count ${stage1.verify_bypass?.count ?? '?'})` : ''}.\n` +
  `   ${stage1 ? 'Read it; re-run the command below only if it looks stale.'
                : 'The workflow could NOT obtain it - run the command below yourself first.'}\n` +
  `\`\`\`bash\n${verifyCommand(vIteration, vTrace)}\n\`\`\`\n` +
  `   It writes ${workdir}/provenance_report.json. The comparison material (verify_ref/, the\n` +
  `   normalised console) was prepared by scripts/verify/prepare_evidence.py${prep?.ok === true ? '' : ' - which reported a problem: read its output'}.\n` +
  `   The iteration measured is ${vIteration}: console_${vIteration}.txt, kernel_${vIteration}.log (the memory-dump\n` +
  `   channel, when the run had one) and the trace ${vTrace || '(none recorded)'}.\n` +
  `   For the chain-trace item the script reads the stage entry PCs from boot_stages.json (v2\n` +
  `   entry_pc); if it reports it could not find them, that item is not measured: say so in\n` +
  `   VERIFICATION.md.\n\n` +
  `2. Re-verify that measurement against the raw logs and bytes.\n` +
  `   - Lowering the verdict (VERIFIED -> UNVERIFIED) is always yours to make. When in doubt, lower it.\n` +
  `   - Raising it (UNVERIFIED -> VERIFIED) is only valid with byte-level evidence. Without ` +
  `     that evidence the script verdict stands and your override is void.\n` +
  `   - The negative test: ${negative.performed
      ? `performed (logs/avb_negative.txt, ${negative.console_bytes} bytes). Read what the corrupted run printed that the intact one did not.`
      : `NOT performed - ${negative.reason}. Say the firmware's own verification is UNPROVEN; never describe it as passed.`}\n\n` +
  `3. Write ${workdir}/VERIFICATION.md - the user reads it. ` +
  `   Show both the script verdict and yours, and when they differ say which won and why.\n` +
  `   Put the verification-bypass count (verify_bypass.count, plus any bypass you found that the\n` +
  `   script did not flag) in the FIRST lines, with the label\n` +
  `   "VERIFIED (provenance checks passed) · N verification bypasses · verify_ok: reached_bypassed" when it is above\n` +
  `   zero. Report the same count as verify_bypass {count, unproven} in your answer.\n` +
  `   When a ledger entry changes a hash, digest or signature comparison, say whether ANALYSIS.md carries\n` +
  `   the \`hash_engine\` row it leans on (provenance_report.json verify_bypass.hash_engine: row, line, evidence,\n` +
  `   needed_by, unbacked - rule 5 of agents/verifier.md) and report it as verify_bypass.hash_engine {row,\n` +
  `   unbacked} in your answer. The row is a necessary condition, not a proof.\n` +
  `${hashEngineMeasured ? `   The script measured: ${hashEngineText(hashEngineMeasured)}.\n` : ''}` +
  `${mixedChain ? `   This emulator is mixed-architecture: also give the address-window table in one line ` +
    `(provenance_report.json address_windows: status, windows, security_effect_empty) - a reference item, not a blocking check` +
    `${addressWindowsText(stage1?.address_windows) ? `; the script measured: ${addressWindowsText(stage1.address_windows)}` : ''}.\n` : ''}` +
  `\n` +
  `4. Finally record:\n` +
  `   bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" metric phase=Verify ` +
  `event=verify_end tokens_total=${budget.spent()}` +
  DOC_STYLE
  )
}

function exportPrompt({ goalLabel, passes, verdict, negative, NEG_RUN, bypassCount, unproven }, analysis) {
  return (
  `Assemble the reproduction artifact in ${workdir}/artifact/.\n\n` +
  `Include:\n` +
  `- README.md (INPUT.md summary, build and run steps, goal "${goalLabel}", verdict ${passes}/${PROVENANCE_CHECKS} ${verdict})\n` +
  `- bootloader/ (copy of ${bootloader_path} - the whole container, not a carve)\n` +
  `- storage/ (the synthesised boot storage image storage.img, plus Image.patched and *.dtb if staged;\n` +
  `  storage_layout.json and storage/storage_provenance.json with it - they say which bytes are ours).\n` +
  `  NOT storage/storage_negative.img: it is a multi-GB scratch copy made for the negative test.\n` +
  `- boot_stages.json (which stages ran, which were skipped and why), memory_log_plan.json when there is one\n` +
  `- emulator/ (sources from emulator plus bypass_records.md)\n` +
  `- scripts/ (setup_env.sh, build and run scripts, uart_harness.py, input_plan.json)\n` +
  `- RESULT.md (the result summary the workflow wrote; copy it as is)\n` +
  `- evidence/ (latest console and summary, kernel_<N>.log when there is one, input log and\n` +
  `  input_summary.json, VERIFICATION.md, COST.md, ITERATIONS.md, JOURNAL.md,\n` +
  `  metrics.jsonl, iterations.jsonl, provenance_report.json, analysis.json,\n` +
  `  logs/avb_negative.txt when the negative test ran)\n\n` +
  `README.md must carry a "Run cost and duration" section built FROM ${workdir}/COST.md -\n` +
  `not a re-estimate. Quote its figures and point to it for the detail:\n` +
  `  - total iterations (${analysis?.iterations ?? '?'}), total elapsed time, total tokens\n` +
  `  - the boot hang that held longest, and its cost (COST.md section 4)\n` +
  `  - the ${analysis?.stall_stretches ?? '?'} stall stretches and what ended each (section 5)\n` +
  `  - the changes that actually moved the boot forward (section 7)\n` +
  `Do not restate a number COST.md does not contain, and do not soften one it does.\n` +
  `The section also states the cost of the verification itself: ${negative.performed
      ? `the negative test ran one extra iteration (iteration number ${NEG_RUN}, up to ${RUN_TIMEOUT}s) on a copy of the storage image and verify.py was measured twice`
      : `the negative test did not run (${negative.reason})`}.\n\n` +
  `The goal is reported as "${goalLabel}", exactly so. Reached milestones: ` +
  `${goals.filter(g => observedMilestones.has(g)).join(', ') || '(none)'}` +
  `${goals.some(g => !observedMilestones.has(g)) ? `; NOT observed: ${goals.filter(g => !observedMilestones.has(g)).join(', ')}` : ''}. ` +
  `A milestone the loop stepped over without observing it is not reached - list it as not reached.\n` +
  (earlyKernelBasis
    ? `early_kernel rests on the ${earlyKernelBasis.channel ?? 'unrecorded'} channel and the kernel banner is ` +
      `${({ observed: 'OBSERVED', not_observed: 'NOT observed (an alternate line decided it)',
           unverified: 'NOT VERIFIED (a plain UART string match: no kernel time, task or banner check)',
           unknown: 'unrecorded (the execution record carried no early_kernel evidence)' })[earlyKernelBasis.banner] ?? earlyKernelBasis.banner} - say exactly that.\n`
    : '') +
  (bypassCount > 0
    ? `Verification was bypassed ${bypassCount} time(s): write the label ` +
      `"VERIFIED (provenance checks passed) · ${bypassText(bypassCount)} · verify_ok: reached_bypassed" ` +
      `(or UNVERIFIED if that is the verdict) near the top, never "early-kernel reached" alone.\n`
    : unproven
      ? `The negative test did not run: say the firmware's own verification is UNPROVEN - it is not the same as passed.\n`
      : '') +
  (verdict === 'VERIFIED'
    ? `The verdict is VERIFIED. State it as "provenance checks passed" and nothing stronger - it does NOT mean the boot completed.\n`
    : `The verdict is UNVERIFIED. Do not write "verified" or "success" anywhere in the README.\n`) +
  DOC_STYLE +
  `\nFinally: bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" phase "Export done"`
  )
}

// ---- helpers ----
function shq(value) {
  const text = String(value ?? '').replace(/[\r\n\t]+/g, ' ').slice(0, 400)
  return "'" + text.replace(/'/g, "'\\''") + "'"
}

function shqWhole(value) {
  const text = String(value ?? '').replace(/[\r\n\t]+/g, ' ')
  return "'" + text.replace(/'/g, "'\\''") + "'"
}

function shell(label, phaseName, command, schema) {
  return agent(
    'Run the following commands exactly as written and report their output ' +
    'against the schema.\n' +
    'Do not guess, do not repair, do not smooth over failures. If a command ' +
    'fails, report the failure verbatim.\n\n' +
    '```bash\n' + command + '\n```\n',
    { label, phase: phaseName, schema }
  )
}

function inBash(script, orTrue = false) {
  return `bash <<'BW_SH'${orTrue ? ' || true' : ''}\n${script}\nBW_SH`
}

function familyContext() {
  return `SoC boot hangs: ${socBootHangs.length ? socBootHangs.map(abs).join(', ') : '(none)'}\n` +
         `Runbook: ${familyRunbook ? abs(familyRunbook) : '(none)'}\n`
}

const SCRIPT_FAMILIES = ['exynos', 'mediatek']
function familyFlag() {
  const f = String(familyName ?? '').trim().toLowerCase()
  return SCRIPT_FAMILIES.includes(f) ? f : 'generic'
}

function readSocProfile(socProfile) {
  if (!socProfile || typeof socProfile !== 'object') {
    return { family: socFamily, boot_hangs: [], runbook: '', profile: `profiles/${socFamily}.yaml`,
             warnings: ['no result from soc_profile.py - continuing without the SoC profile'] }
  }
  const warnings = []
  if (socProfile.error) warnings.push(`soc_profile.py could not read the profile: ${socProfile.error}`)
  if (socProfile.note) warnings.push(String(socProfile.note))
  const missing = (Array.isArray(socProfile.missing) ? socProfile.missing : []).filter(Boolean).map(String)
  if (missing.length) warnings.push(`files the profile points at but the plugin lacks (dropped from the list): ${missing.join(', ')}`)
  const strs = a => (Array.isArray(a) ? a : [])
    .filter(x => typeof x === 'string' && x.trim()).map(x => x.trim())
  const runbook = typeof socProfile.runbook === 'string' ? socProfile.runbook.trim() : ''
  return {
    family: String(socProfile.family || socFamily),
    profile: typeof socProfile.profile === 'string' && socProfile.profile.trim() ? socProfile.profile.trim() : `profiles/${socFamily}.yaml`,
    boot_hangs: strs(socProfile.boot_hangs).filter(f => !missing.includes(f)),
    runbook: missing.includes(runbook) ? '' : runbook,
    warnings,
  }
}

function composeKnowledge(familyTables) {
  const all = []
  for (const f of COMMON_RULES.concat(familyTables)) if (!all.includes(f)) all.push(f)
  return all.map(abs).join(', ')
}

function corePatchFamily() {
  if (familyName === 'mediatek') return 'mediatek'
  return mixedChain ? 'all' : 'exynos'
}

const RESERVED_MILESTONES = ['storage_up', 'partitions', 'verify_ok', 'kernel_handoff', 'early_kernel',
                        'userspace', 'partitions_up', 'super_mounted', 'autoboot'].concat(SURFACES)
function buildStageMilestones(stages) {
  const milestones = [], dropped = [], entries = []
  stages.forEach((x, i) => {
    const raw = String(x?.name || `stage${i}`).replace(/[^A-Za-z0-9_.-]+/g, '_')
    let milestone = `${raw}_entry`
    if (RESERVED_MILESTONES.includes(milestone) || raw === 'kernel') { dropped.push(`${x?.name ?? raw} → ${milestone}`); return }
    if (milestones.includes(milestone)) milestone = `${raw}${i}_entry`
    milestones.push(milestone)
    entries.push({ milestone, stage: x?.name ?? raw, index: i, entry_pc: x?.entry_pc ?? null })
  })
  return { milestones, dropped, entries }
}

function stageSummary(stages) {
  return stages.map(x => `${x?.name ?? '?'}(${[x?.arch, x?.origin, x?.state !== 'exec' ? x?.state : null]
    .filter(Boolean).join('/')})`).join(', ')
}

function milestoneStates(goalList, observed, bypassCount) {
  const out = {}
  for (const g of goalList) {
    out[g] = !observed.has(g) ? 'not_reached'
      : (g === 'verify_ok' && bypassCount > 0) ? 'reached_bypassed' : 'reached'
  }
  return out
}

function bypassText(n) {
  return `${n} verification bypass${n === 1 ? '' : 'es'}`
}

function goalLabelFor(targetName, goalList, bypassCount) {
  return goalList.includes('verify_ok') && bypassCount > 0
    ? `${targetName} (verify_ok bypassed: ${bypassCount})` : targetName
}

function waitingForInput(obs) {
  if (typeof obs?.waiting_for_input === 'boolean') return obs.waiting_for_input
  return obs?.rx_reported === true &&
         Number(obs?.rx_polls ?? 0) >= INPUT_WAIT_MIN_POLLS &&
         obs?.input_starved !== true && obs?.timeout_bound !== true &&
         Number(obs?.exceptions ?? 0) === 0 &&
         String(obs?.origin_type ?? 'none') === 'none'
}

function fixerContext(iteration, obs, cls, derivedTable, suspectPriorBypass) {
  return `Classification: ${cls?.category ?? 'unknown'}   Evidence: ${JSON.stringify(cls?.evidence ?? {})}\n` +
    `Execution state: ${executionStateText(obs)}\n` +
    (obs?.run_fault === true ? `QEMU assert (the guest had already printed): ${obs?.run_fault_line ?? '(not in stderr)'}\n` : '') +
    `Console: ${obs?.console}\nSummary: ${obs?.summary}\nFull trace: ${obs?.trace}\n` +
    `Derived facts: ${analysisDoc}  (read it - the analyst appends there every iteration)\n` +
    `Boot hangs derived for this firmware:\n${derivedTable}\n` +
    familyContext() +
    channelsText(obs, iteration) +
    `Emulator sources: ${workdir}/emulator/   Bypass record: ${workdir}/emulator/bypass_records.md\n` +
    `Already attempted: ${workdir}/iterations.jsonl - never repeat an existing change_key\n` +
    (suspectPriorBypass
      ? `The run is stalling. Suspect the side effects of an earlier bypass before adding a new one.\n`
      : '')
}

function executionStateText(obs) {
  return JSON.stringify({
    origin: { type: obs?.origin_type, esr: obs?.origin_esr,
              far: obs?.origin_far, elr: obs?.origin_elr },
    exceptions: obs?.exceptions,
    console_bytes: obs?.console_bytes, console_uniq: obs?.console_uniq,
    last_far_in_trace: obs?.far, last_elr_in_trace: obs?.elr,
    ...(obs?.kernel_uniq != null
      ? { kernel_uniq: obs.kernel_uniq, kernel_last_time: obs.kernel_last_time } : {}),
  }) + (obs?.origin_block ? `\nOrigin exception block: ${obs.origin_block}` : '') +
  `\n(last_far/last_elr are where the exception storm stopped. Diagnose from origin.)`
}

function channelStateText() {
  const files = `The iteration's own log files are named in execution_record.json as kernel_log and host_log ` +
                `(a path, or null when the iteration wrote none).\n`
  return (memoryLogPlanKnown
    ? `Observation channels: UART + memory dump (${workdir}/memory_log_plan.json is present, so the kernel log is read out of RAM).\n`
    : `Observation channels: UART only - there is no ${workdir}/memory_log_plan.json, so a kernel that logs ` +
      `only into RAM is invisible here and a silent console is not evidence about it.\n`) + files
}

function aliveBanner(ev) {
  if (!ev) return 'unknown'
  if (ev.via === 'alternate' || ev.banner === false || /banner not observed/i.test(String(ev.note ?? ''))) return 'not_observed'
  if (ev.via === 'banner') return 'observed'
  return 'unverified'
}

function channelsText(obs, n) {
  const ch = obs?.channels
  const parts = []
  if (ch && (ch.kernel_lines > 0 || ch.host_lines > 0)) {
    parts.push(`channels: uart_bytes=${ch.uart_bytes ?? 0}, kernel_lines=${ch.kernel_lines ?? 0} ` +
               `(memory-dump kernel log), host_lines=${ch.host_lines ?? 0} (our own emulator - ` +
               `never evidence that the guest reached anything)`)
  }
  const reported = k => obs != null && Object.prototype.hasOwnProperty.call(obs, k)
  const named = k => reported(k) && typeof obs[k] === 'string' && obs[k] !== ''
  const kernelLog = reported('kernel_log') ? (named('kernel_log') ? obs.kernel_log : null)
    : (n != null ? `${workdir}/logs/kernel_${n}.log` : null)
  const hostLog = reported('host_log') ? (named('host_log') ? obs.host_log : null)
    : (n != null ? `${workdir}/logs/host_${n}.txt` : null)
  if (kernelLog && (named('kernel_log') || memoryLogPlanKnown || ch?.kernel_lines > 0)) {
    parts.push(`kernel log: ${kernelLog} - the memory-dump channel, GUEST evidence, one line per ` +
               `entry as "<kernel_seconds> <text>" (${ch?.kernel_lines ?? 0} lines this iteration). ` +
               `Read it: with a silent UART it is the only place the kernel's own text can be ` +
               `matched, and a boot hang named from the UART console alone says nothing about it ` +
               `(execution_record.json field kernel_log)`)
  } else if (reported('kernel_log') && !kernelLog && memoryLogPlanKnown) {
    parts.push(`kernel log: none - execution_record.json kernel_log is null, so this iteration wrote no kernel ` +
               `log file (the memory-dump channel is on); there is no file to look for`)
  }
  if (hostLog && (named('host_log') || ch?.host_lines > 0)) {
    parts.push(`host log: ${hostLog} - QEMU's own diagnostics (the emulator speaking): context ` +
               `for what it modelled or refused, never evidence about the guest ` +
               `(execution_record.json field host_log)`)
  }
  const ev = obs?.early_kernel_evidence
  if (ev) {
    const banner = aliveBanner(ev)
    parts.push(`early_kernel evidence: ${JSON.stringify(ev)}` +
               (banner === 'not_observed'
                 ? ' — the kernel banner itself was NOT observed; report it as such'
                 : banner === 'unverified'
                   ? ' — whether the kernel banner was observed is NOT verified (a plain string ' +
                     'match; no kernel time, task or banner check on this channel); do not report ' +
                     'the banner as observed'
                   : ''))
  }
  const gaps = obs?.kernel?.gaps
  if (gaps && gaps.count > 0) {
    parts.push(`kernel log gaps: ${gaps.count} (total ${gaps.total_s}s of ${gaps.span_s}s) - ` +
               `suspected loss between memory dumps, not a statement about the guest`)
  }
  if (obs?.guest_reset_signal === true) {
    parts.push(`guest_reset_signal=true: a reset/watchdog block was touched right after the ` +
               `kernel jump (${JSON.stringify(obs?.guest_reset ?? {})}). It supports the ` +
               `HYPOTHESIS guest_reset_after_jump; it does not confirm it.`)
  }
  if (obs?.early_exit) parts.push(`early_exit: ${JSON.stringify(obs.early_exit)} (the iteration was cut short)`)
  return parts.length ? parts.map(p => `  ${p}`).join('\n') + '\n' : ''
}

function recordIterationCmd(iteration, goal, state, category, fixer, changeKey, effect,
                       analystFacts, noNewChange, rationale) {
  const fields = [
    `iteration=${iteration}`,
    `goal=${shq(goal)}`,
    `state_exceptions=${Number(state?.exceptions ?? 0)}`,
    `state_far=${shq(state?.far ?? 'none')}`,
    `state_elr=${shq(state?.elr ?? 'none')}`,
    `state_origin_esr=${shq(state?.origin_esr ?? 'none')}`,
    `state_origin_far=${shq(state?.origin_far ?? 'none')}`,
    `state_origin_elr=${shq(state?.origin_elr ?? 'none')}`,
    `state_milestone=${shq(state?.milestone ?? 'none')}`,
    `state_console_bytes=${Number(state?.console_bytes ?? 0)}`,
    `state_console_unique=${Number(state?.console_uniq ?? 0)}`,
    ...(state?.kernel_uniq != null
      ? [`state_kernel_last=${Number(state?.kernel_last_time ?? 0)}`, `state_kernel_unique=${Number(state.kernel_uniq)}`]
      : []),
    `category=${shq(category ?? 'none')}`,
    `fixer=${shq(fixer ?? 'none')}`,
    `change_key=${shq(changeKey ?? 'none')}`,
    `effect=${shq(effect)}`,
    `analyst_new_facts=${Number(analystFacts)}`,
    `fixer_no_new_change=${noNewChange === true}`,
    ...(rationale ? [`rationale=${shq(String(rationale).slice(0, 500))}`] : []),
    `tokens_total=${budget.spent()}`,
  ].join(' ')
  return `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" iteration ${fields}`
}

function journalTryEnd(iteration, cause, analysis, fix, evidence) {
  return `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" try-end ${iteration} ` +
         `${shq(cause)} ${shq(analysis)} ${shq(fix)} ${shq(evidence)}`
}

const OK_SCHEMA = { type: 'object', properties: { ok: { type: 'boolean' } } }

function renderDerived(rows) {
  return rows.length
    ? rows.map(r => `- ${r.signature}: ${r.observation} → ${r.mechanism} ` +
                    `[owner ${r.fixer}] try: ${r.treatment}`).join('\n')
    : '(no boot hangs derived yet)'
}

const isExec = x => x.state === 'exec'
const isUnconfirmed = x => x.state === 'unconfirmed'

function reachedGoals() {
  return goals.filter(g => observedMilestones.has(g))
}

function observedCount() {
  return reachedGoals().length
}

// ---- schemas ----
const DERIVED_SCHEMA = {
  type: 'object',
  properties: {
    total: { type: 'integer' },
    new: { type: 'integer' },
    new_signatures: { type: 'array' },
    hangs: { type: 'array' },
  },
  required: ['total', 'new'],
}

const ANALYST_SCHEMA = {
  type: 'object',
  properties: {
    mode: { type: 'string' },
    carve_is_full: { type: ['boolean', 'null'] },
    carve_note: { type: ['string', 'null'] },
    assets_ok: { type: ['boolean', 'null'] },
    bl_surface: { type: ['string', 'null'] },
    stages: { type: ['array', 'null'] },
    arch_supported: { type: ['boolean', 'null'] },
    storage_driver: { type: ['object', 'null'] },
    undetermined_count: { type: 'integer' },
    new_facts_count: { type: 'integer' },
    facts: { type: 'array' },
    escalation_answer: { type: ['object', 'null'] },
  },
  required: ['new_facts_count'],
}

const RUN_SCHEMA = {
  type: 'object',
  properties: {
    run_ok: { type: 'boolean' },
    run_fault: { type: 'boolean' },
    run_fault_line: { type: 'string' },
    run_error: { type: 'string' },
    milestone: { type: 'string' },
    milestones_reached: { type: 'array' },
    injected: { type: 'boolean' },
    exceptions: { type: 'integer' },
    console_bytes: { type: 'integer' },
    console_uniq: { type: 'integer' },
    origin_type: { type: 'string' },
    origin_esr: { type: 'string' },
    origin_far: { type: 'string' },
    origin_elr: { type: 'string' },
    origin_block: { type: 'string' },
    timeout_bound: { type: ['boolean', 'null'] },
    probe_console_bytes: { type: 'integer' },
    input_offered: { type: 'boolean' },
    prompt_seen: { type: 'boolean' },
    command_sent: { type: 'boolean' },
    input_starved: { type: 'boolean' },
    rx_reported: { type: 'boolean' },
    rx_served: { type: ['integer', 'null'] },
    rx_polls: { type: ['integer', 'null'] },
    input_summary: { type: 'string' },
    storage_partition_table: { type: 'string' },
    storage_token: { type: 'string' },
    far: { type: 'string' },
    elr: { type: 'string' },
    console: { type: 'string' },
    summary: { type: 'string' },
    trace: { type: 'string' },
    stop: { type: 'boolean' },
    stop_reason: { type: ['string', 'null'] },
    stall_count: { type: 'integer' },
    escalate_to_analyst: { type: 'boolean' },
    suspect_prior_bypass: { type: 'boolean' },
    best_milestone: { type: ['string', 'null'] },
    best_progress: { type: 'object' },
    tried_changes: { type: 'array' },
    futile_changes: { type: 'integer' },
    needs_layer_review: { type: 'boolean' },
    channels: { type: ['object', 'null'] },
    early_kernel_evidence: { type: ['object', 'null'] },
    guest_reset_signal: { type: 'boolean' },
    guest_reset: { type: ['object', 'null'] },
    kernel_last_time: { type: ['number', 'null'] },
    kernel_uniq: { type: ['integer', 'null'] },
    kernel: { type: ['object', 'null'] },
    early_exit: { type: ['object', 'string', 'null'] },
    kernel_moving: { type: 'boolean' },
    kernel_log: { type: ['string', 'null'] },
    host_log: { type: ['string', 'null'] },
    waiting_for_input: { type: ['boolean', 'null'] },
  },
  required: ['milestone', 'stop'],
}

const SUPERVISOR_SCHEMA = {
  type: 'object',
  properties: {
    route: { type: 'string' },
    layer: { type: ['string', 'null'] },
    build_change: { type: ['object', 'null'] },
    revert: { type: ['object', 'null'] },
    treatment_plan: { type: ['string', 'null'] },
    prescribed_fixer: { type: ['string', 'null'] },
    progress: { type: 'boolean' },
    stop_reason: { type: ['string', 'null'] },
    suspect_prior_bypass: { type: 'boolean' },
    decision_note: { type: 'string' },
  },
  required: ['route'],
}

const CLASSIFIER_SCHEMA = {
  type: 'object',
  properties: {
    category: { type: 'string' },
    confidence: { type: 'string' },
    milestone_reached: { type: ['string', 'null'] },
    evidence: { type: 'object' },
    novelty: { type: 'object' },
    fixer_ranking: { type: 'array' },
    escalation_request: { type: 'object' },
    note: { type: ['string', 'null'] },
  },
  required: ['category'],
}

const FIXER_SCHEMA = {
  type: 'object',
  properties: {
    fixer: { type: 'string' },
    not_mine: { type: 'boolean' },
    no_new_change: { type: 'boolean' },
    change: { type: ['object', 'null'] },
    change_key: { type: ['string', 'null'] },
    rationale: { type: 'string' },
    one_line_progress: { type: 'string' },
  },
  required: ['fixer'],
}

const BUILD_SCHEMA = {
  type: 'object',
  properties: {
    build_ok: { type: 'boolean' },
    build_error: { type: ['string', 'null'] },
    emulator_registered: { type: 'boolean' },
    build_warnings: { type: 'array' },
  },
  required: ['build_ok'],
}

const APPLY_SCHEMA = {
  type: 'object',
  properties: {
    check_pass: { type: 'boolean' },
    check_reason: { type: 'string' },
    sync_ok: { type: 'boolean' },
    sync_reason: { type: ['string', 'null'] },
    build_ok: { type: 'boolean' },
    build_error: { type: ['string', 'null'] },
  },
  required: ['check_pass', 'build_ok'],
}

const VERIFIER_SCHEMA = {
  type: 'object',
  properties: {
    script_passes: { type: 'integer' },
    final_passes: { type: 'integer' },
    final_verdict: { type: 'string' },
    override: { type: 'object' },
    failed_items: { type: 'array' },
    next_iteration_recommendation: { type: ['string', 'null'] },
    verify_bypass: { type: ['object', 'null'] },
  },
  required: ['final_passes', 'final_verdict'],
}

const VERIFY_SCHEMA = {
  type: 'object',
  properties: {
    verdict: { type: 'string' },
    verdict_label: { type: 'string' },
    checks_passed: { type: 'integer' },
    checks_total: { type: 'integer' },
    verify_bypass: { type: ['object', 'null'] },
    address_windows: { type: ['object', 'null'] },
  },
  required: ['verdict'],
}

const SOC_PROFILE_SCHEMA = {
  type: 'object',
  properties: {
    family: { type: 'string' },
    profile: { type: 'string' },
    boot_hangs: { type: 'array' },
    runbook: { type: 'string' },
    note: { type: ['string', 'null'] },
    missing: { type: 'array' },
    error: { type: ['string', 'null'] },
  },
}

const DETECT_ARCH_SCHEMA = {
  type: 'object',
  properties: {
    arch: { type: ['string', 'null'] },
    entry_signature: { type: ['string', 'null'] },
    basis: { type: 'array' },
    confidence: { type: ['string', 'null'] },
    exit_code: { type: 'integer' },
  },
  required: ['exit_code'],
}

const ARCH_PROBE_SCHEMA = {
  type: 'object',
  properties: {
    arm32_exit: { type: ['integer', 'null'] },
    arm32_entry_stubs: { type: ['integer', 'null'] },
    arm64_exit: { type: ['integer', 'null'] },
    arm64_entry_stubs: { type: ['integer', 'null'] },
  },
}

const ASSET_STAGE_SCHEMA = {
  type: 'object',
  properties: {
    staging: { type: 'string' },
    exit_code: { type: ['integer', 'null'] },
    image: { type: ['boolean', 'null'] },
    dtb: { type: ['boolean', 'null'] },
    initrd: { type: ['boolean', 'null'] },
    super: { type: ['boolean', 'null'] },
    super_source: { type: ['string', 'null'] },
    summary: { type: ['string', 'null'] },
    log: { type: ['string', 'null'] },
  },
  required: ['staging'],
}

const ITERATION_BASE_SCHEMA = {
  type: 'object',
  properties: {
    last_iteration: { type: 'integer' },
    iterations_jsonl: { type: ['integer', 'null'] },
    logs: { type: ['integer', 'null'] },
  },
  required: ['last_iteration'],
}

const TREE_SCHEMA = {
  type: 'object',
  properties: {
    exit_code: { type: 'integer' },
    noop: { type: ['boolean', 'null'] },
    restored: { type: 'array' },
    removed: { type: 'array' },
    error: { type: ['string', 'null'] },
  },
  required: ['exit_code'],
}

const STORAGE_SCHEMA = {
  type: 'object',
  properties: {
    hci_kind: { type: 'string' },
    basis: { type: 'string' },
    confidence: { type: 'string' },
    reason: { type: ['string', 'null'] },
    evidence: { type: 'array' },
    notes: { type: 'array' },
  },
  required: ['hci_kind'],
}

const PLAN_SCHEMA = {
  type: 'object',
  properties: {
    present: { type: 'boolean' },
    derived: { type: 'boolean' },
    plan: { type: ['object', 'null'] },
    reason: { type: ['string', 'null'] },
  },
  required: ['present', 'derived'],
}

const LEDGER_BYPASS_SCHEMA = {
  type: 'object',
  properties: {
    f_rows: { type: 'integer' },
    ledger: { type: ['string', 'null'] },
  },
  required: ['f_rows'],
}

const TOKEN_CHECK_SCHEMA = {
  type: 'object',
  properties: {
    tokens_file: { type: 'string' },
    unknown_milestones: { type: 'array' },
    first_milestone_token: { type: ['boolean', 'null'] },
  },
  required: ['tokens_file'],
}

// ---- command builders and shared steps ----
function detectArchCmd() {
  return `bash "${PLUGIN}/scripts/env/python.sh" analysis/boot_stages.py --detect-arch ${shq(bootloader_path)}; RC=$?\n` +
         `echo "detect_arch_exit=$RC"\n` +
         `# Report exit_code from the detect_arch_exit= line, and arch, entry_signature, basis and\n` +
         `# confidence from the ONE JSON object it printed on stdout (leave them out when it printed none).`
}
const archDecisionCmd = (what, why) =>
  `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ${shq('architecture')} ${shqWhole(what)} ${shqWhole(why)} || true`

function archProbeCmd() {
  return inBash(
    `IMG=${shq(bootloader_path)}\n` +
    `OUT=${shq(`${workdir}/notes`)}\n` +
    `mkdir -p "$OUT"\n` +
    `for A in arm32 arm64; do\n` +
    `  F="$OUT/arch_probe_$A.json"; rm -f "$F"\n` +
    `  bash "${PLUGIN}/scripts/env/python.sh" analysis/boot_stages.py "$IMG" --arch "$A" --quiet --out "$F" >/dev/null 2>"$OUT/arch_probe_$A.err"; RC=$?\n` +
    `  N=-\n` +
    `  if [ -s "$F" ]; then\n` +
    `    N=$(awk '/^  "entry_stubs":/ { seen = 1; if ($0 ~ /\\[\\],?[ ]*$/) { inb = 0 } else { inb = 1 }; next }\n` +
    `             inb && /^  "/ { inb = 0 }\n` +
    `             inb && /^    \\{/ { n++ }\n` +
    `             END { if (seen) print n + 0; else print "-" }' "$F")\n` +
    `  fi\n` +
    `  echo "probe_$A exit=$RC entry_stubs=$N"\n` +
    `done\n` +
    `# Report arm32_exit and arm64_exit from the exit= values, arm32_entry_stubs and arm64_entry_stubs\n` +
    `# from the entry_stubs= values (null where it printed -). Do not read the JSON files yourself.`)
}

function archProbeVerdict(p) {
  const num = v => (v === null || v === undefined || v === '' || !Number.isFinite(Number(v))) ? null : Number(v)
  const r32 = { exit: num(p?.arm32_exit), stubs: num(p?.arm32_entry_stubs) }
  const r64 = { exit: num(p?.arm64_exit), stubs: num(p?.arm64_entry_stubs) }
  const s32 = r32.exit === 0 ? 'found' : r32.exit === 3 ? 'none' : 'failed'
  const s64 = r64.exit === 3 ? 'none'
    : r64.exit !== 0 || r64.stubs === null ? 'failed'
    : r64.stubs > 0 ? 'found' : 'none'
  const say = [
    s32 === 'found' ? 'arm32 reading: exit code 0 - entry signature present'
      : s32 === 'none' ? 'arm32 reading: exit code 3 - no entry signature'
      : `arm32 reading: did not run or the result could not be read (exit code ${r32.exit ?? 'not reported'})`,
    s64 === 'found' ? `arm64 reading: exit code 0, ${r64.stubs} entry stubs - entry signature present`
      : s64 === 'none' ? `arm64 reading: exit code ${r64.exit}, 0 entry stubs - no entry signature ` +
                         '(this mode never exits 3, so the stub count decides)'
      : `arm64 reading: did not run or the result could not be read (exit code ${r64.exit ?? 'not reported'}, stub count ${r64.stubs ?? 'not reported'})`,
  ]
  const states = { arm32: s32, arm64: s64 }
  if (s32 === 'failed' || s64 === 'failed') return { outcome: 'unconfirmable', arch: null, say, states }
  if (s32 === 'found' && s64 === 'found') return { outcome: 'both', arch: null, say, states }
  if (s32 === 'none' && s64 === 'none') return { outcome: 'none', arch: null, say, states }
  return { outcome: 'one', arch: s32 === 'found' ? 'arm32' : 'arm64', say, states }
}

function archProbeBlocker(v) {
  const head = `the architecture was not derived (boot_stages.py --detect-arch: unknown - basis ${archBasis.join(' / ') || 'none'}) ` +
               `and the stage deriver was run under both the arm32 and arm64 readings, but `
  const resume = 'Next: give arch=arm32 or arch=arm64 as input and the run continues under that reading'
  if (v.outcome === 'none') {
    return head + `neither reading found an entry signature (entry point declared by a container header · vector table at payload start · start code · ` +
      `AArch64 CurrentEL/VBAR stub) - ${v.say.join('; ')}. arm64 is not taken as a default, so the run goes neither way ` +
      `and stops. This is a tool gap, not a firmware limit - ${resume}`
  }
  if (v.outcome === 'both') {
    return head + `both readings found an entry signature, so neither could be chosen - ${v.say.join('; ')}. ` +
      `Stopping without picking a default. The deriver could not decide; this is not a verdict that the firmware cannot run - ${resume}`
  }
  return head + `the result could not be confirmed - ${v.say.join('; ')}. The image could not be read or the tool failed, so ` +
    `the absence of a signature cannot be concluded and the run stops (notes/arch_probe_<arch>.err is the tool's stderr). ${resume}`
}

function stageAssetsCmd() {
  return inBash(
    `WD=${shq(workdir)}\n` +
    `UP="$WD/unpacked"; FW="$WD/storage"; LOG="$WD/notes/assets_staging.txt"\n` +
    `BOOT="$UP/boot.img"\n` +
    `SUPER=""; for f in "$UP/super.img" "$UP/super.img.lz4"; do if [ -f "$f" ]; then SUPER="$f"; break; fi; done\n` +
    `DTB=""; for f in "$UP"/*.dtb; do if [ -f "$f" ]; then DTB="$f"; break; fi; done\n` +
    `STATE=""; RC=""; SUM=""\n` +
    `if [ ! -f "$BOOT" ]; then\n` +
    `  STATE="no_boot_img"\n` +
    `else\n` +
    `  mkdir -p "$FW" "$WD/notes"\n` +
    `  bash "${PLUGIN}/scripts/analysis/extract_boot_assets.sh" "$WD" "$BOOT" "$SUPER" "$DTB" > "$LOG" 2>&1; RC=$?\n` +
    `  case "$RC" in 0) STATE="staged";; 4) STATE="partial";; *) STATE="failed";; esac\n` +
    `  if [ "$STATE" != "staged" ]; then tail -n 5 "$LOG" >&2; fi\n` +
    `  SUM=$(grep '^assets: ' "$LOG" 2>/dev/null | tail -n 1)\n` +
    `fi\n` +
    `echo "assets_staging=$STATE"\n` +
    `if [ -n "$RC" ]; then echo "assets_exit=$RC"; fi\n` +
    `yn() { if [ -s "$1" ]; then echo yes; else echo no; fi; }\n` +
    `echo "staged_image=$(yn "$FW/Image")"\n` +
    `DT=no; for f in "$FW"/*.dtb "$FW/dtb"; do if [ -s "$f" ]; then DT=yes; break; fi; done\n` +
    `echo "staged_dtb=$DT"\n` +
    `echo "staged_initrd=$(yn "$FW/initramfs.cpio.gz")"\n` +
    `echo "staged_super=$(yn "$FW/super.img")"\n` +
    `echo "super_source=\${SUPER:-none}"\n` +
    `echo "script_summary=$SUM"\n` +
    `echo "staging_log=$LOG"\n` +
    `# Report staging from assets_staging=, exit_code from assets_exit= (null when absent), image / dtb /\n` +
    `# initrd / super as true for yes and false for no, super_source, summary and log from their lines.`)
}

const ASSET_EXIT_MEANING = {
  1: 'the script was called with too few arguments (a workflow fault, not the package)',
  2: 'an input file is missing or unreadable (boot.img, or the super image it was given)',
  3: 'boot.img could not be parsed (not an Android boot image, truncated, no kernel in it, or a corrupt gzip kernel) - storage/ keeps what it held before',
  4: 'the super image could not be unpacked (lz4 missing, or the unpack failed)',
}
const assetExitText = code => (ASSET_EXIT_MEANING[Number(code)] ? `: ${ASSET_EXIT_MEANING[Number(code)]}` : '')

function assetStagingText(st) {
  if (!st) return 'the workflow could not report the staging result - look at what is in storage/ yourself'
  if (st.staging === 'skipped_bootloader') return 'not staged: the target is bootloader, which needs no kernel side'
  const have = `Image ${st.image ? 'yes' : 'no'}, dtb ${st.dtb ? 'yes' : 'no'}, ` +
               `initrd ${st.initrd ? 'yes' : 'no'}, super ${st.super ? 'yes' : 'no'}`
  const sparse = /super=sparse\b/.test(st.summary ?? '')
    ? '; the super image is still SPARSE, not converted to raw (the script retries on the next run)' : ''
  return ({
    staged: `staged from unpacked/boot.img by scripts/analysis/extract_boot_assets.sh (${have}${st.summary ? `; script: ${st.summary}` : ''}${sparse})`,
    partial: `staged PARTIALLY: the kernel side is in storage/ but the super image could not be unpacked ` +
             `(exit ${st.exit_code ?? 4}${assetExitText(st.exit_code ?? 4)}; log ${st.log ?? 'notes/assets_staging.txt'}) (${have})`,
    no_boot_img: `NOT staged: the package has no unpacked/boot.img (${have})`,
    failed: `staging FAILED (exit ${st.exit_code ?? '?'}${assetExitText(st.exit_code)}; log ${st.log ?? 'notes/assets_staging.txt'}) (${have})`,
  })[st.staging] ?? `staging reported "${st.staging}" (${have})`
}

const archBlocker = why => ['BLOCKED_ARCH',
  archUnresolved
    ? `the architecture was not derived (boot_stages.py --detect-arch: unknown - basis ${archBasis.join(' / ') || 'none'}) ` +
      `the run continued provisionally as ${arch}, but ${why || 'no entry signature was found (entry point declared by a container header · vector table at payload start · start code)'}. ` +
      'This is a tool gap, not a firmware limit - Next: give arch=arm32 or arch=arm64 as input and the run continues under that reading'
    : `no entry signature was found in the ${arch} image (entry point declared by a container header · vector table at payload ` +
      'start · start code) - there is no way to derive a stage. ' +
      'This is a tool gap, not a firmware limit' +
      (archBasis.length ? ` (detect-arch basis: ${archBasis.join(' / ')})` : '')]

function storageEvidenceText(ev) {
  if (ev === null || ev === undefined) return ''
  const t = String(typeof ev === 'string' ? ev : JSON.stringify(ev) ?? '').trim()
  return ['', '{}', '[]', 'null', '""', "''"].includes(t) ? '' : t
}

async function stopForBlocker(code, detail, noteOverride = null) {
  await shell('record-blocker', 'Analyze',
    `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" blocker code=${code} detail=${shqWhole(detail)}\n` +
    `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" note ${shqWhole(`hard blocker ${code}: ${detail}`)}`,
    OK_SCHEMA)
  log(`[bootweaver] stop: ${code}: ${detail}`)
  log(`[bootweaver] stop: Next: ${nextAction(code)}`)
  return {
    success: false, stopped: true, stop_reason: code, detail,
    note: noteOverride ?? (code === 'BLOCKED_ARCH'
      ? 'A tool gap - the deriver that looks for an entry signature does not know this image\'s shape yet. ' +
        'This is not a verdict that the firmware cannot run. Next: extend the deriver and run the same command again; the run continues.'
      : code === 'BLOCKED_ASSET'
        ? 'The workflow staged the kernel assets from unpacked (staging result above) and they are still missing, so the run stopped. ' +
          'The package has no boot.img or the extraction failed. Next: put the assets in unpacked and run the same command again; ' +
          'the run continues (bootloader runs without assets).'
      : code === 'BLOCKED_KO'
        ? 'The driver that handles the storage exists neither as a module nor built in, so the milestones up to rootfs cannot be reached. ' +
          'Next: if the firmware-analyzer derivation (the evidence in ANALYSIS.md) is wrong, correct it and run the same command again; the run continues.'
      : 'The goal is structurally unreachable. Next: obtain the assets and run the same command again; the run continues.'),
  }
}

function tokenCheckCmd() {
  const valid = [...new Set(goals.concat(RESERVED_MILESTONES))].join(',')
  return inBash(
    `TOK=${shq(`${workdir}/milestone_tokens.txt`)}\n` +
    `if [ ! -s "$TOK" ]; then echo "tokens_file=missing"; exit 0; fi\n` +
    `echo "tokens_file=present"\n` +
    `awk -F'\\t' -v valid=${shq(`,${valid},`)} -v first=${shq(firstStageEntry?.milestone ?? '')} '\n` +
    `{ sub(/\\r$/, "") }\n` +
    `NF >= 2 && $1 != "" {\n` +
    `  if (index(valid, "," $1 ",") == 0 && !(seen[$1]++)) print "unknown_milestone=" $1\n` +
    `  if (first != "" && $1 == first && $2 != "") has_first = 1\n` +
    `}\n` +
    `END { if (first != "") print "first_milestone_token=" (has_first ? "yes" : "no") }\n` +
    `' "$TOK"\n` +
    `# Report tokens_file from the tokens_file= line, unknown_milestones as the list of every unknown_milestone=\n` +
    `# value (empty when there is none), and first_milestone_token as true for first_milestone_token=yes, false\n` +
    `# for first_milestone_token=no and null when that line is not printed.`)
}

function tokenProblemsOf(r) {
  if (!r || typeof r.tokens_file !== 'string') return null
  if (r.tokens_file !== 'present') return ['milestone_tokens.txt is missing or empty']
  const out = []
  const unknown = (Array.isArray(r.unknown_milestones) ? r.unknown_milestones : []).filter(Boolean)
  if (unknown.length) out.push(`milestone names not on the milestone list: ${unknown.join(', ')}`)
  if (firstStageEntry && r.first_milestone_token === false) {
    out.push(`no token line for the first-stage milestone ${firstStageEntry.milestone} (this milestone does not count by an entry PC)`)
  }
  return out
}

const HOST_LINE_RE = '^([0-9]+(\\.[0-9]+)?[[:space:]]+)?qemu-system-[A-Za-z0-9_-]+: '

function guestLinesCmd(src, dst) {
  return `LC_ALL=C grep -a -v -E ${shq(HOST_LINE_RE)} "${src}" > "${dst}"; GRC=$?\n` +
         `if [ "$GRC" -gt 1 ]; then : > "${dst}"; echo "guest_filter=failed grep_exit=$GRC (could not separate guest lines from the console)" >&2; fi\n`
}

function detectStorageCmd(consoleSpec) {
  return inBash(
    `WD=${shq(workdir)}\n` +
    `set -- --dtb ${shq(bootloader_path)}\n` +
    `for f in "$WD"/storage/*.dtb "$WD"/unpacked/*.dtb; do [ -f "$f" ] && set -- "$@" --dtb "$f"; done\n` +
    (consoleSpec
      ? (consoleSpec === 'latest'
          ? `CON=$(ls -t "$WD"/logs/console_[0-9]*.txt 2>/dev/null | head -n 1)\n`
          : `CON=${shq(consoleSpec)}\n`) +
        `GUEST="$WD/logs/.guest_for_detect.txt"\n` +
        `if [ -n "$CON" ] && [ -s "$CON" ]; then\n` +
        guestLinesCmd('$CON', '$GUEST') +
        `  if [ ! -s "$GUEST" ]; then echo "guest_filter=empty: no guest lines left in $CON - judging by the device tree alone, without a bootloader log" >&2; fi\n` +
        `  set -- "$@" --bootloader-log "$GUEST"\n` +
        `fi\n`
      : '') +
    `bash "${PLUGIN}/scripts/env/python.sh" analysis/detect_storage.py "$@"\n` +
    (consoleSpec ? `rm -f "$GUEST"\n` : ''))
}

function recordStorageCmd(label, m) {
  const lines = [
    '', `### Boot storage verdict (${label}) - detect_storage.py`, '',
    `- hci_kind: ${m.hci_kind} (basis ${m.basis ?? '?'}, confidence ${m.confidence ?? '?'})`,
    `- reason: ${m.reason ?? ''}`,
    ...(m.evidence ?? []).slice(0, 20).map(e => `  - ${e}`),
    ...(m.notes ?? []).map(n => `- note: ${n}`),
  ]
  return `printf '%s\\n' ${lines.map(shq).join(' ')} "- time: $(date +%Y-%m-%dT%H:%M:%S%z)" ` +
         `>> "${analysisDoc}"`
}

async function generateEmulator(diagnosis) {
  const again = diagnosis != null
  return agent(buildPrompt(diagnosis),
    { schema: BUILD_SCHEMA, label: again ? `rebuild-${diagnosis.iteration}` : 'build',
      phase: again ? 'Repair' : 'Build' })
}

function derivePlanCmd(n) {
  return inBash(
    `WD=${shq(workdir)}\n` +
    `PLAN="$WD/memory_log_plan.json"\n` +
    `if [ -s "$PLAN" ]; then echo "plan_status=present"; cat "$PLAN"; exit 0; fi\n` +
    `CON="$WD/logs/console_${n}.txt"\n` +
    `if [ ! -s "$CON" ]; then echo "plan_status=none"; echo "reason: console_${n}.txt is not there"; exit 0; fi\n` +
    `GUEST="$WD/.memory_log_guest.tmp"; CAND="$WD/.memory_log_plan.candidate.json"; ERR="$WD/.memory_log_derive.err"\n` +
    guestLinesCmd('$CON', '$GUEST') +
    `if [ "$GRC" -gt 1 ]; then echo "plan_status=none"; echo "reason: could not separate guest lines from the console (grep exit code $GRC)"; rm -f "$GUEST"; exit 0; fi\n` +
    `if [ ! -s "$GUEST" ]; then echo "plan_status=none"; echo "reason: console_${n}.txt has no guest lines (all QEMU host lines)"; rm -f "$GUEST"; exit 0; fi\n` +
    `rm -f "$CAND"\n` +
    `if bash "${PLUGIN}/scripts/env/python.sh" run/memory_log_observer.py derive --bootloader-log "$GUEST" ` +
    `--cmdline-file "$GUEST" --out "$CAND" >/dev/null 2>"$ERR"; then\n` +
    `  if grep -Eq '"region_size": *[1-9]' "$CAND" && grep -Eq '"console_size": *[1-9]' "$CAND"; then\n` +
    `    mv "$CAND" "$PLAN"; echo "plan_status=derived"; cat "$PLAN"\n` +
    `  else\n` +
    `    echo "plan_status=none"\n` +
    `    echo "reason: a region was found but not its console_size - no plan written (the ring capacity is not guessed)"\n` +
    `  fi\n` +
    `else\n` +
    `  echo "plan_status=none"; echo "reason: $(tail -n 1 "$ERR" 2>/dev/null)"\n` +
    `fi\n` +
    `rm -f "$GUEST" "$CAND" "$ERR"\n` +
    `# Report present=true for plan_status=present or derived, derived=true only for\n` +
    `# derived, plan = the JSON printed (null when none), reason = the reason line.`)
}

function noteDecline(iteration, fixerName, answer) {
  const why = String(answer?.rationale ?? '').replace(/\s+/g, ' ').trim()
  if (!why) return
  openQuestions.push({ iteration, fixer: fixerName, kind: answer?.not_mine ? 'not_mine' : 'no_new_change', why: why.slice(0, 500) })
  if (openQuestions.length > 5) openQuestions.splice(0, openQuestions.length - 5)
}

function escalationFocus(base) {
  if (!openQuestions.length) return base ?? null
  const lines = openQuestions.splice(0).map(q => `  - iteration ${q.iteration}, ${q.fixer} (${q.kind}): ${q.why}`)
  return (base ? `${base}\n\n` : '') +
    `Open questions from fixers that declined (each answered no_new_change or not_mine and wrote what it ` +
    `could not settle). Answer them from the binary or the trace; write a derived-boot-hang row only for a ` +
    `mechanism you can establish - an answer that is a guess is not a row:\n${lines.join('\n')}`
}

async function runEscalation(iteration, goal, obs, tag, focus) {
  focus = escalationFocus(focus)
  const esc = await agent(escalationPrompt(iteration, goal, obs, focus),
    { agentType: 'firmware-analyzer', schema: ANALYST_SCHEMA,
      label: `escalate-${iteration}${tag}`, phase: 'Repair' }
  )
  const measured = await shell(`derived-${iteration}${tag}`, 'Repair',
    `bash "${PLUGIN}/scripts/env/python.sh" analysis/count_new_findings.py "${workdir}"\n` +
    `# Move old evidence prose to notes/ once the record gets large, keeping\n` +
    `# every derived ROW in the table. The analyst re-reads this file each\n` +
    `# escalation, so unbounded growth makes every later iteration cost more.\n` +
    `bash "${PLUGIN}/scripts/env/python.sh" analysis/rotate_analysis.py "${workdir}" >/dev/null 2>&1 || true`,
    DERIVED_SCHEMA)
  return { esc, measured }
}

async function escalateInIteration(ctx, tag, focus, what) {
  const { esc, measured } = await runEscalation(iteration, ctx.goal, ctx.obs, tag, focus)
  ctx.escalated = true
  ctx.derivedRows = measured?.hangs ?? ctx.derivedRows
  ctx.derivedTable = renderDerived(ctx.derivedRows)
  ctx.analystNewFacts = measured?.new ?? 0
  log(`[bootweaver] repair: ${what} - ${ctx.analystNewFacts} new boot hangs recorded ` +
      `(${measured?.total ?? 0} in total)` +
      (esc?.new_facts_count > 0 && ctx.analystNewFacts === 0
        ? ' · the analyst claimed new facts but no row was added to the table, so 0 is counted' : ''))
}

function iterationBaseCmd() {
  return inBash(
    `WD=${shq(workdir)}\n` +
    `LIM=${NEGATIVE_RUN_BASE}\n` +
    `RJ=0; LG=0\n` +
    `if [ -f "$WD/iterations.jsonl" ]; then\n` +
    `  RJ=$(grep -o '"iteration": *[0-9][0-9]*' "$WD/iterations.jsonl" 2>/dev/null | sed -E 's/[^0-9]//g' | ` +
    `awk -v lim="$LIM" '$1 + 0 < lim && $1 + 0 > m { m = $1 + 0 } END { print m + 0 }')\n` +
    `fi\n` +
    `if [ -d "$WD/logs" ]; then\n` +
    `  LG=$(ls "$WD/logs" 2>/dev/null | sed -nE 's/^[A-Za-z_]+_([0-9]+)[._].*$/\\1/p' | ` +
    `awk -v lim="$LIM" '$1 + 0 < lim && $1 + 0 > m { m = $1 + 0 } END { print m + 0 }')\n` +
    `fi\n` +
    `echo "iterations_jsonl=$RJ"; echo "logs=$LG"\n` +
    `if [ "$RJ" -gt "$LG" ]; then echo "last_iteration=$RJ"; else echo "last_iteration=$LG"; fi\n` +
    `# Report last_iteration, iterations_jsonl and logs from those three lines, as integers.`)
}

function applyChangeCmd(c) {
  return `# 1) Change check. On violation the edit is rolled back and the iteration is void.\n` +
    `bash "${PLUGIN}/scripts/repair/check_repair.sh" "${workdir}" verify; CHECK_RC=$?\n` +
    `if [ $CHECK_RC -ne 0 ]; then bash "${PLUGIN}/scripts/repair/check_repair.sh" "${workdir}" restore; fi\n` +
    `# 2) Carry the edit into the tree ninja compiles. The fixer edits\n` +
    `#    emulator/emulator.c; hw/arm/ holds the copy that is actually built.\n` +
    `#    Without this the iteration rebuilds and runs the PREVIOUS binary, the\n` +
    `#    execution state does not move, and a fix that was never in the image is\n` +
    `#    recorded as futile.\n` +
    `bash "${PLUGIN}/scripts/build/sync_emulator.sh" "${workdir}" ${machine}; SYNC=$?\n` +
    `# 3) Rebuild. Report build errors verbatim; never guess a fix.\n` +
    `if [ $SYNC -eq 0 ]; then cd ~/qemu-build/qemu-10.2.2/build && ninja qemu-system-aarch64; ` +
    `else echo "SYNC FAILED - build skipped (report sync_ok=false)"; fi\n` +
    `# 4) Human-readable one-line history\n` +
    `echo ${shq(c.progress ?? '')} >> "${workdir}/ITERATIONS.md"\n` +
    `# 5) Journal entry\n` +
    journalTryEnd(c.iteration, c.category ?? 'unknown', c.cause ?? '', c.fixText ?? '', c.obs?.summary ?? '') + `\n` +
    `# 6) Machine-readable iteration record - exactly one line per iteration.\n` +
    `#    The branch is bash, not a judgement call: recording both would put two\n` +
    `#    identical execution states in iterations.jsonl and fake a stall.\n` +
    `if [ $CHECK_RC -eq 0 ]; then\n` +
    `  ` + recordIterationCmd(c.iteration, c.goal, c.obs, c.category, c.fixer, c.changeKey,
                          'applied', c.newFacts, false, c.rationale) + `\n` +
    `else\n` +
    `  ` + recordIterationCmd(c.iteration, c.goal, c.obs, c.category, c.fixer, c.changeKey,
                          'reverted', c.newFacts, false, c.rationale) + `\n` +
    `fi\n` +
    `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" metric phase=Repair iteration=${c.iteration} ` +
    `event=apply_end tokens_total=${budget.spent()}\n` +
    `\n# Report check_pass from the check_repair JSON, sync_ok from the ` +
    `sync_emulator.sh JSON (synced/unmapped), and build_ok from ninja.`
}

async function applyChange(c) {
  const applied = await shell(`apply-${c.iteration}`, 'Repair', applyChangeCmd(c), APPLY_SCHEMA)
  c.outcome = applied?.check_pass === false ? 'reverted' : 'applied'
  if (applied && applied.check_pass === false) {
    log(`[bootweaver] repair: iteration ${c.iteration}: ★ one-change check failed - ${applied.check_reason ?? ''} (rolled back)`)
  }
  if (applied && applied.sync_ok === false) {
    await shell(`sync-blocker-${c.iteration}`, 'Repair',
      `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" blocker code=BLOCKED_BUILD ` +
      `detail=${shq(`iteration ${c.iteration}: could not sync the emulator source into the QEMU tree: ${applied.sync_reason ?? ''}`)}`,
      OK_SCHEMA)
    log(`[bootweaver] stop: the emulator source did not reach the QEMU tree (${applied.sync_reason ?? ''}). ` +
        `Continuing like this would measure the previous binary after every fix.`)
    stopped = true; stopReason = 'BLOCKED_BUILD'
    return 'break'
  }
  if (applied && applied.build_ok === false) {
    log(`[bootweaver] stop: BLOCKED_BUILD: iteration ${c.iteration}: the rebuild after ${c.fixer}'s change failed.`)
    await shell(`build-blocker-${c.iteration}`, 'Repair',
      `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" blocker code=BLOCKED_BUILD ` +
      `detail=${shq(`iteration ${c.iteration} ${c.fixer} rebuild failed`)}`,
      OK_SCHEMA)
    stopped = true; stopReason = 'BLOCKED_BUILD'
    return 'break'
  }
  iterationLog.push({ iteration: c.iteration, goal: c.goal, category: c.category, fixer: c.fixer,
                  change_key: c.changeKey, rationale: c.rationale })
  return 'continue'
}

function ledgerBypassCmd() {
  return inBash(
    `LEDGER=${shq(`${workdir}/emulator/bypass_records.md`)}\n` +
    `if [ ! -f "$LEDGER" ]; then echo "ledger=absent"; echo "f_rows=0"; exit 0; fi\n` +
    `echo "ledger=present"\n` +
    `awk '\n` +
    `/^[[:space:]]*[\`][\`][\`]/ { fence = !fence; next }\n` +
    `fence { next }\n` +
    `/^[[:space:]]*#+[[:space:]]/ { flagged = 0; next }\n` +
    `/^[[:space:]>*+-]*Meta[[:space:]]*[*]*[[:space:]]*(:|：)/ {\n` +
    `  if (flagged || !match($0, /mark[[:space:]]*=[[:space:]]*[A-Za-z, ]*/)) next\n` +
    `  marks = substr($0, RSTART, RLENGTH); sub(/^mark[[:space:]]*=[[:space:]]*/, "", marks)\n` +
    `  if (marks ~ /(^|,)[[:space:]]*F[[:space:]]*(,|$)/) { flagged = 1; rows++ }\n` +
    `}\n` +
    `END { print "f_rows=" rows + 0 }\n` +
    `' "$LEDGER"\n` +
    `# Report f_rows from the f_rows= line and ledger from the ledger= line.`)
}

async function stopBypassState() {
  if (!observedMilestones.has('verify_ok')) return { count: 0, assessed: true, basis: 'verify_ok not observed' }
  const r = await shell('stop-bypass-count', 'Repair', ledgerBypassCmd(), LEDGER_BYPASS_SCHEMA)
  const n = Number(r?.f_rows)
  if (!r || !Number.isInteger(n) || n < 0) {
    log('[bootweaver] stop: ⚠ the bypass ledger could not be read, so whether verify_ok rests on a verification bypass is not judged - ' +
        "'reached' in milestone_states does not mean there is no bypass (the Verify phase did not run).")
    return { count: null, assessed: false, basis: 'bypass ledger unreadable' }
  }
  const basis = r.ledger === 'absent' ? 'no bypass ledger' : 'ledger mark F entries (a floor at the stop - the Verify phase sets the final count)'
  if (n > 0) {
    log(`[bootweaver] stop: verify_ok was observed but the ledger holds ${bypassText(n)} (mark F), reported as reached_bypassed.`)
  }
  return { count: n, assessed: true, basis }
}

function verifyCommand(vIteration, vTrace) {
  const surfaceArgs = activeSurface === 'none'
    ? ''
    : `set -- "$@" --surface ${activeSurface} ` +
      `--input-token ${shq(activeSurface === 'fastboot' ? 'getvar:' : 'help')}\n`
  return inBash(
    `WD=${shq(workdir)}\n` +
    `set -- "$WD" --target ${target} --container ${shq(bootloader_path)} --iteration ${vIteration} \\\n` +
    `  --shape-budget 120 --boot-stages "$WD/boot_stages.json" \\\n` +
    `  --bypass-ledger "$WD/emulator/bypass_records.md" \\\n` +
    `  --negative-console "$WD/logs/avb_negative.txt"\n` +
    `TRACE=${shq(vTrace)}\n` +
    `if [ -n "$TRACE" ]; then set -- "$@" --trace "$TRACE"; fi\n` +
    `if [ -s "$WD/logs/kernel_${vIteration}.log" ]; then set -- "$@" --memory-log "$WD/logs/kernel_${vIteration}.log"; fi\n` +
    `if [ -f "$WD/verify_ref/kernel_Image.img" ]; then set -- "$@" --kernel "$WD/verify_ref/kernel_Image.img"; fi\n` +
    `VOK=$(awk -F'\\t' '{ gsub(/\\r/, "") } $1=="verify_ok" { print $2; exit }' "$WD/milestone_tokens.txt" 2>/dev/null)\n` +
    `if [ -n "$VOK" ]; then set -- "$@" --verify-ok-token "$VOK"; fi\n` +
    surfaceArgs +
    `bash "${PLUGIN}/scripts/env/python.sh" verify/verify.py "$@"\n` +
    `# Report verdict, verdict_label, checks_passed, checks_total, verify_bypass and address_windows from the JSON.`)
}

function hashEngineSummary(vb) {
  const he = vb && typeof vb === 'object' ? vb.hash_engine : null
  if (!he || typeof he !== 'object') return null
  const idOf = n => String(n && typeof n === 'object' ? (n.id ?? n.heading ?? '?') : n)
  const needed = (Array.isArray(he.needed_by) ? he.needed_by : []).map(idOf)
  const unbacked = (Array.isArray(he.unbacked) ? he.unbacked : []).map(idOf)
  if (!needed.length && !unbacked.length) return null
  return { row: he.row === true, status: he.status ?? null, value: he.value ?? null,
           line: he.line ?? null, needed_by: needed, unbacked }
}
const hashEngineText = h =>
  `hash_engine row: ${h.row ? `present (${h.value ?? 'hardware'}, ANALYSIS.md line ${h.line ?? '?'})` : `absent (status ${h.status ?? '?'})`}` +
  ` · entries leaning on this row: ${h.needed_by.join(', ') || 'none'}` +
  ` · unbacked entries: ${h.unbacked.join(', ') || 'none'}` +
  (h.unbacked.length ? ' - hash bypasses written without the precondition (do not describe the hardware-hash path as justified)' : '')

function addressWindowsText(w) {
  if (!w || typeof w !== 'object' || w.applicable !== true) return null
  const missing = Array.isArray(w.missing_columns) && w.missing_columns.length
    ? ` · missing columns ${w.missing_columns.join(', ')}` : ''
  return `Address windows table (mixed-architecture emulator, reference): ${w.status ?? '?'} · ${w.windows ?? '?'} window rows · ` +
         `${w.security_effect_empty ?? '?'} rows with an empty security_effect${missing}`
}

function writeResultCmd(summary) {
  return inBash(
    `bash "${PLUGIN}/scripts/env/python.sh" records/write_result.py ${shq(workdir)} --summary - <<'BW_JSON'\n` +
    `${JSON.stringify(summary, null, 2)}\n` +
    `BW_JSON`, true)
}

function stopResultSummary(result) {
  return {
    goal: target, goals, reached_milestones: result.reached_milestones, milestone_states: result.milestone_states,
    stop_reason: result.stop_reason, verdict: null, verification_bypasses: result.verify_bypass?.count ?? null,
    early_kernel_basis: earlyKernelBasis, evidence_iteration: reachedIteration || iteration,
    iterations_run: iteration, negative_test: null,
  }
}

async function writeResult(summary) {
  const r = await shell('write-result', 'Verify', writeResultCmd(summary) +
    '\n# Report ok=true when it printed the RESULT.md path, ok=false otherwise.', OK_SCHEMA)
  if (r?.ok === false) log('[bootweaver] verify: ⚠ RESULT.md could not be written - see the command output.')
}

// ---- phase 1: analyze firmware ----
async function checkPreconditions() {
  await shell('workspace-marker', 'Analyze', inBash(
    `WS=${shq(workdir)}\n` +
    `if [ -e "$WS/.bootweaver_version" ]; then echo "workspace marker: present"; exit 0; fi\n` +
    `for f in ANALYSIS.md iterations.jsonl boot_stages.json metrics.jsonl execution_record.json execution_state.json; do\n` +
    `  if [ -e "$WS/$f" ]; then\n` +
    `    echo "workspace marker: not written - this workspace already holds a run, made by an earlier release; it stays unmarked on purpose"\n` +
    `    exit 0\n` +
    `  fi\n` +
    `done\n` +
    `VER=$(grep -m1 '"version"' "${PLUGIN}/.claude-plugin/plugin.json" 2>/dev/null | ` +
    `sed -E 's/.*"version"[[:space:]]*:[[:space:]]*"([^"]*)".*/\\1/')\n` +
    `if [ -z "$VER" ]; then echo "workspace marker: not written - plugin.json has no version"; exit 0; fi\n` +
    `printf '%s\\n' "$VER" > "$WS/.bootweaver_version" && echo "workspace marker: wrote $VER"`, true),
    OK_SCHEMA)

  await shell('session-open', 'Analyze',
    `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" session-start ` +
    `${shq('/bootweaver:start')} ${shq(`target=${target} soc=${socFamily} arch=${archGiven ? arch : 'auto (derived in Analyze)'}`)} || true\n` +
    (INVOKED_WITH
      ? `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" prompt ${shq(INVOKED_WITH)} ` +
        `${shq('Analyze')} 0 || true\n` +
        `printf '%s' ${shq(INVOKED_WITH)} | bash "${PLUGIN}/scripts/env/python.sh" records/record.py ` +
        `"${workdir}" prompt --stdin=text phase=Analyze iteration=0 || true`
      : `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" note ` +
        `${shq('the user input verbatim was not passed (invoked_with not set) - ' +
               'the instruction context of this run is not recorded')} || true`),
    OK_SCHEMA)

  const ver = await shell('check-version', 'Analyze',
    `bash "${PLUGIN}/scripts/env/check_version.sh" "${PLUGIN}"`,
    {
      type: 'object',
      properties: {
        ok: { type: 'boolean' },
        state: { type: 'string' },
        running: { type: ['string', 'null'] },
        registered: { type: ['string', 'null'] },
        available: { type: ['string', 'null'] },
        problems: { type: 'array' },
        notes: { type: 'array' },
        hint: { type: 'string' },
      },
      required: ['ok'],
    })

  if (ver && ver.ok === false) {
    const problems = (ver.problems ?? []).join(' / ')
    await shell('record-version-blocker', 'Analyze',
      `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" blocker code=BLOCKED_VERSION ` +
      `detail=${shq(problems)} 2>/dev/null || true\n` +
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" note ` +
      `${shq(`stopped on version drift: ${problems}`)} 2>/dev/null || true`,
      OK_SCHEMA)
    log('[bootweaver] stop: BLOCKED_VERSION - this session is not running the latest plugin.')
    log(`    running ${ver.running ?? '?'} · loaded by the session ${ver.registered ?? '?'} · ` +
        `latest on this computer ${ver.available ?? '?'}`)
    ;(ver.problems ?? []).forEach(p => log(`    · ${p}`))
    log('')
    ;(ver.hint ?? '').split('\n').forEach(line => log(`    ${line}`))
    return {
      success: false, stopped: true, stop_reason: 'BLOCKED_VERSION',
      running: ver.running, registered: ver.registered, available: ver.available,
      problems: ver.problems ?? [],
      note: 'Running an old version makes every iteration, log and verdict follow the old rules. ' +
            'Next: update in the order above, then run the same command again - ' +
            'the workspace and INPUT.md are reused as they are.',
    }
  }
  if (ver && Array.isArray(ver.notes) && ver.notes.length) {
    ver.notes.forEach(t => log(`[bootweaver] analyze: ${t}`))
  }
  if (ver && ver.state === 'dev') {
    log(`[bootweaver] analyze: running from a working copy (${ver.running}) - the checkout, not the cache, is the reference.`)
  }

  const env = await shell('check-env', 'Analyze',
    `bash "${PLUGIN}/scripts/env/check_env.sh" "${workdir}" ${target}`,
    {
      type: 'object',
      properties: {
        ok: { type: 'boolean' },
        os: { type: 'string' },
        problems: { type: 'array' },
        hint: { type: 'string' },
      },
      required: ['ok'],
    })

  if (!env || env.ok !== true) {
    const problems = (env?.problems ?? []).join(' / ')
    await shell('record-env-blocker', 'Analyze',
      `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" blocker code=BLOCKED_ENV ` +
      `detail=${shq(problems)} 2>/dev/null || true\n` +
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" note ` +
      `${shq(`environment blocker: ${problems}`)} 2>/dev/null || true`,
      OK_SCHEMA)
    log(`[bootweaver] stop: BLOCKED_ENV (${env?.os ?? '?'}): the runtime environment is not ready.`)
    ;(env?.problems ?? []).forEach(p => log(`    · ${p}`))
    return {
      success: false, stopped: true, stop_reason: 'BLOCKED_ENV',
      os: env?.os, problems: env?.problems ?? [],
      note: (env?.hint || 'Set up the runtime environment, then try again.') +
            ' This is a runtime environment problem, not a verdict on the goal; once the environment is ready ' +
            'the same command resumes as is (workspace and INPUT.md reused). Next: run /bootweaver:init.',
    }
  }
  return null
}

async function loadSocProfile() {
  const socProfileRaw = await shell('soc-profile', 'Analyze',
    `bash "${PLUGIN}/scripts/env/python.sh" analysis/soc_profile.py ${shq(socFamily)}`,
    SOC_PROFILE_SCHEMA)
  const socProfile = readSocProfile(socProfileRaw)
  familyName = socProfile.family
  socBootHangs = socProfile.boot_hangs
  familyRunbook = socProfile.runbook
  familyProfile = socProfile.profile
  KNOWLEDGE = composeKnowledge(socBootHangs)
  socProfile.warnings.forEach(w => log(`[bootweaver] analyze: ⚠ ${w}`))
  log(`[bootweaver] analyze: ${familyName} - ${KNOWLEDGE.split(', ').length} boot-hang tables ` +
      `(${socBootHangs.length} family-specific), runbook ${familyRunbook || 'none'}`)
  await shell('family-decision', 'Analyze',
    `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ${shq('SoC profile')} ` +
    `${shqWhole(`${familyName}: family boot-hang tables ${socBootHangs.join(', ') || 'none'} · ` +
           `runbook ${familyRunbook || 'none'}`)} ` +
    `${shqWhole(`profile of soc_family=${socFamily} (soc_profile.py)` +
           (socProfile.warnings.length ? ` - note: ${socProfile.warnings.join(' / ')}` : ''))} || true`,
    OK_SCHEMA)
}

async function settleArchitecture() {
  if (archGiven) {
      log(`[bootweaver] analyze: architecture ${arch} - given as the arch input (not derived)`)
    await shell('arch-decision', 'Analyze',
      archDecisionCmd(`${arch} (given as input)`,
        'the arch input is explicit and is followed as is - boot_stages.py --detect-arch was not run'), OK_SCHEMA)
  } else {
    if (archInput && archInput !== 'auto' && archInput !== 'unknown') {
      log(`[bootweaver] analyze: ⚠ arch input "${archInput}" is neither arm32 nor arm64, so it is not used and the architecture is derived`)
    }
    const det = await shell('detect-arch', 'Analyze', detectArchCmd(), DETECT_ARCH_SCHEMA)
    const found = String(det?.arch ?? '').trim().toLowerCase()
    const exitOk = !!det && Number(det.exit_code ?? 0) === 0
    archBasis = (Array.isArray(det?.basis) ? det.basis : []).map(x => String(x).trim()).filter(Boolean)
    const signature = det?.entry_signature ?? 'none'
    if (exitOk && ARCHES.includes(found)) {
      arch = found
      log(`[bootweaver] analyze: architecture ${arch} - derived by boot_stages.py --detect-arch (entry signature ${signature}, ` +
          `confidence ${det?.confidence ?? '?'}): ${archBasis.join(' / ') || '(no basis line)'}`)
      await shell('arch-decision', 'Analyze',
        archDecisionCmd(`${arch} (derived - entry signature ${signature}, confidence ${det?.confidence ?? '?'})`,
                        archBasis.join(' / ') || 'no basis line (detect-arch gave no basis)'), OK_SCHEMA)
    } else {
      archUnresolved = true
      const reason = !det ? 'no result from boot_stages.py --detect-arch'
        : !exitOk ? `boot_stages.py --detect-arch ended with exit code ${det.exit_code} (it could not read the image)`
        : found === 'unknown' ? 'detect-arch answered unknown'
        : `the detect-arch answer "${det.arch}" is not one of arm32, arm64, unknown`
      if (!archBasis.length || !exitOk || found !== 'unknown') archBasis.unshift(reason)
      log(`[bootweaver] analyze: ★ the architecture was not derived - ${reason}. Basis: ${archBasis.join(' / ')}. ` +
          `arm64 is not taken as a default: boot_stages.py runs under both the arm32 and arm64 readings, and only the one that finds an entry signature ` +
          `is followed provisionally; with none, both, or a failed run it stops with BLOCKED_ARCH.`)
      await shell('arch-decision', 'Analyze',
        archDecisionCmd('unknown - no default, decided by comparing the stage deriver under both readings (arm32, arm64)',
                        `${reason}. Basis: ${archBasis.join(' / ')}`), OK_SCHEMA)
    }
  }

  if (archUnresolved) {
    const probeRaw = await shell('arch-probe', 'Analyze', archProbeCmd(), ARCH_PROBE_SCHEMA)
    archProbe = archProbeVerdict(probeRaw)
    log(`[bootweaver] analyze: stage maps drawn under both readings - ${archProbe.say.join('; ')}`)
    if (archProbe.outcome !== 'one') {
      const detail = archProbeBlocker(archProbe)
      await shell('arch-probe-decision', 'Analyze',
        archDecisionCmd(`not decided (${archProbe.outcome}) - BLOCKED_ARCH`, detail), OK_SCHEMA)
      return await stopForBlocker('BLOCKED_ARCH', detail,
        archProbe.outcome === 'both'
          ? 'both readings found an entry signature, so the deriver could not decide. This is not a verdict that the firmware cannot run. ' +
            'Next: give arch=arm32 or arch=arm64 as input and run the same command again; the run continues under that reading.'
          : null)
    }
    arch = archProbe.arch
    log(`[bootweaver] analyze: only the ${arch} reading found an entry signature - continuing as ${arch}. detect-arch did not confirm it, ` +
        `so it is provisional (the analyst's stage derivation is checked again under the same reading).`)
    await shell('arch-probe-decision', 'Analyze',
      archDecisionCmd(`${arch} provisional - of the two readings only ${arch} found an entry signature`,
        `detect-arch was unknown (${archBasis.join(' / ')}). boot_stages.py under both readings: ` +
        `${archProbe.say.join('; ')}. Whether a signature exists was read from the exit codes and entry stub counts, not from the analyst answer ` +
        `(maps in notes/arch_probe_arm32.json · arch_probe_arm64.json). Provisional, because detect-arch did not confirm the value`),
      OK_SCHEMA)
  }
  return null
}

async function stageKernelAssets() {
  assetStaging = target === 'bootloader' ? { staging: 'skipped_bootloader' } : null
  if (target !== 'bootloader') {
    assetStaging = await shell('stage-assets', 'Analyze', stageAssetsCmd(), ASSET_STAGE_SCHEMA)
    if (!assetStaging) log('[bootweaver] analyze: ⚠ no kernel asset staging result - the analyst judges by what storage/ actually holds.')
  }
  log(`[bootweaver] analyze: kernel assets: ${assetStagingText(assetStaging)}`)
  await shell('assets-decision', 'Analyze',
    `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ${shq('kernel asset staging')} ` +
    `${shqWhole(assetStagingText(assetStaging))} ` +
    `${shq('a standard boot image unpack, not a derivation, done by the workflow (scripts/analysis/extract_boot_assets.sh). ' +
           'The analyst decides assets_ok from what storage/ actually holds after staging')} || true`,
    OK_SCHEMA)
}

function priorBlockers() {
  const blockers = []
  if (archUnresolved) {
    const why = !prior
        ? 'no answer from the analyst, so whether the stage derivation succeeded cannot be confirmed'
      : prior.arch_supported === false
        ? 'the stage derivation found no entry signature (arch_supported=false)'
      : prior.carve_is_full === false
        ? `the carve verdict says partial extraction (the ${arch} yardstick may not fit the image)`
      : (prior.stages ?? []).filter(Boolean).length === 0
        ? 'the stage map is empty (boot_stages.py produced no map)'
      : null
    if (why) blockers.push(archBlocker(why))
  }
  if (prior?.carve_is_full === false && !blockers.length) {
    blockers.push(['BLOCKED_CARVE', 'the bootloader container was judged a carve (too few known ASCII strings)'])
  }
  if (prior?.arch_supported === false) blockers.push(archBlocker())
  if (target !== 'bootloader' && prior?.assets_ok === false) {
    blockers.push(['BLOCKED_ASSET',
                   `goal ${target} needs kernel assets, but they are still missing after staging (Image/DTB). ` +
                   `Staging result: ${assetStagingText(assetStaging)}. ` +
                   'Next: lower the goal to bootloader and the bootloader chain still runs as is'])
  }
  let koUnconfirmed = null
  if (target !== 'bootloader' && String(prior?.storage_driver?.form ?? '').toLowerCase() === 'absent') {
    const ev = storageEvidenceText(prior.storage_driver.evidence)
    if (ev && /\d/.test(ev)) {
      blockers.push(['BLOCKED_KO',
                     `the kernel has no storage driver - no vendor .ko and none built into the kernel image ` +
                     `(storage_driver.form=absent, evidence: ${ev.slice(0, 300)}). ` +
                     'Next: lower the goal to bootloader and the bootloader chain still runs as is'])
    } else {
      koUnconfirmed = ev
        ? `storage_driver.form=absent was reported but the evidence has no hit count (evidence: ${ev.slice(0, 200)})`
        : 'storage_driver.form=absent was reported without evidence'
    }
  }
  return { blockers, koUnconfirmed }
}

async function settleStages(blockers) {
  stagesNow = (prior?.stages ?? []).filter(Boolean)

  if (!blockers.length && !stagesNow.some(isExec) && stagesNow.some(isUnconfirmed)) {
    const open = stagesNow.filter(isUnconfirmed)
    log(`[bootweaver] analyze: no stage has a settled load base and ${open.length} are unconfirmed (${open.map(x => x.name).join(', ')}) ` +
        `- deriving once more from the candidates and the rejected anchors.`)
    const redo = await agent(rederivePrompt(open),
      { agentType: 'firmware-analyzer', schema: ANALYST_SCHEMA, label: 'analyze-rederive', phase: 'Analyze' })
    if (redo?.arch_supported === false) {
      blockers.push(archBlocker())
    } else if (Array.isArray(redo?.stages) && redo.stages.length) {
      stagesNow = redo.stages.filter(Boolean)
    }
  }
  const execStages = stagesNow.filter(isExec)
  mixedChain = arch === 'arm32' || execStages.some(x => x.arch === 'aarch32')
  const unconfirmedStages = stagesNow.filter(isUnconfirmed)
  const skippedStages = stagesNow.filter(x => !isExec(x) && !isUnconfirmed(x))
  if (execStages.length) {
    const built = buildStageMilestones(execStages)
    if (built.milestones.length) stageMilestones = built.milestones
    stageMilestoneEntries = built.entries
    stagesWithoutMilestone = built.dropped
    goals = goalsFor(activeSurface)
    milestonesArg = goals.join(',')
    log(`[bootweaver] analyze: ${execStages.length} runnable stages (${stageSummary(execStages)}) → ` +
        `milestone list ${goals.join(' → ')}`)
    if (built.dropped.length) {
      log(`[bootweaver] analyze: stages that got no milestone: ${built.dropped.join(', ')} - they clash with milestone names of the common tail ` +
          `(the kernel is covered by kernel_handoff / early_kernel).`)
    }
    if (built.entries.length) {
      await shell('stage-milestones', 'Analyze', inBash(
        `cat > ${shq(`${workdir}/stage_milestones.json`)} <<'BW_JSON'\n` +
        `${JSON.stringify({ schema: 1, milestones: built.entries }, null, 2)}\n` +
        `BW_JSON`, true), OK_SCHEMA)
    }
  } else if (!blockers.length) {
    log(unconfirmedStages.length
      ? `[bootweaver] analyze: ⚠ no runnable stage, only ${unconfirmedStages.length} unconfirmed ` +
        `(${stageSummary(unconfirmedStages)}). The milestone list is one placeholder milestone, and Build must report that the entry point ` +
        `is not settled - no entry by guess.`
      : '[bootweaver] analyze: ⚠ no runnable stage was derived. ' +
        'The milestone list stays one placeholder milestone - judge again from the execution state of the first iteration.')
  }
  if (unconfirmedStages.length && execStages.length) {
    log(`[bootweaver] analyze: stages with an undetermined load base (${unconfirmedStages.length}): ` +
        `${unconfirmedStages.map(x => `${x.name}(${x.arch ?? '?'}/${x.origin ?? '?'})`).join(', ')} ` +
        `- left non-runnable and to be re-analyzed. Not documented as a bypass.`)
  }
  if (skippedStages.length) {
    log(`[bootweaver] analyze: stages skipped (${skippedStages.length}): ` +
        skippedStages.map(x => `${x.name}(${x.state})`).join(', ') +
        ` - each must be documented as a bypass.`)
  }

  const derivedSurface = String(prior?.bl_surface ?? '').toLowerCase()
  if (SURFACES.includes(derivedSurface) && derivedSurface !== activeSurface) {
    const before = activeSurface
    activeSurface = derivedSurface
    goals = goalsFor(activeSurface)
    milestonesArg = goals.join(',')
    log(`[bootweaver] analyze: surface corrected: hint "${before}" → derived "${activeSurface}". ` +
        `Continuing with the milestone list ${goals.join(' → ')}.`)
    await shell('surface-correction', 'Analyze',
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ` +
      `${shq('bootloader interactive surface')} ${shq(activeSurface)} ` +
      `${shq(`the setup hint was ${before}; the firmware-analyzer derived the input path and corrected it`)}`,
      OK_SCHEMA)
  }

  autobootState = activeSurface === 'none' ? 'pending' : 'not_applicable'
  if (activeSurface === 'none') {
    log('[bootweaver] analyze: no surface (none) - the surface milestone leaves the milestone list and autoboot is recorded as pending. ' +
        'The run stops with BLOCKED_NO_INPUT_PATH only when an iteration is observed waiting for input.')
    await shell('autoboot-pending', 'Analyze',
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ` +
      `${shq('bootloader surface')} ${shq('none - surface milestone dropped, autoboot: pending')} ` +
      `${shq('a derivation that there is no input path does not stop the run by itself (only running shows whether it waits for input)')} || true`,
      OK_SCHEMA)
  }
}

async function journalOpenFindings(koUnconfirmed) {
  if (koUnconfirmed) {
    log(`[bootweaver] analyze: ⚠ ${koUnconfirmed} - left undetermined; not stopping with BLOCKED_KO. Whether the storage driver is really missing ` +
        `shows again when the run stops at a storage milestone.`)
    await shell('ko-unconfirmed', 'Analyze',
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ${shq('BLOCKED_KO')} ` +
      `${shqWhole(`undetermined - ${koUnconfirmed}. Not stopping, continuing`)} ` +
      `${shqWhole('for absent to be a stop, the evidence must carry the command run and its hit count. Whether the search used the driver names of this storage kind is not confirmed either')} || true`,
      OK_SCHEMA)
  }

  if (prior && typeof prior.carve_is_full !== 'boolean') {
    const why = String(prior.carve_note ?? '').replace(/\s+/g, ' ').trim() ||
      (prior.carve_is_full === null ? 'carve_check printed is_full null and no note was reported'
                                    : 'the analyst reported no carve verdict')
    log(`[bootweaver] analyze: carve undetermined - ${why}. BLOCKED_CARVE stands only on false, so the run continues.`)
    await shell('carve-undetermined', 'Analyze',
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ${shq('carve verdict')} ` +
      `${shqWhole(`undetermined (carve undetermined) - continuing. Reason: ${why}`)} ` +
      `${shqWhole(`BLOCKED_CARVE stands only when the verdict is false (null when --family ${familyFlag()} has no yardstick and there is no container-header basis)`)} || true`,
      OK_SCHEMA)
  }

  if (archUnresolved) {
    log(`[bootweaver] analyze: detect-arch did not derive the architecture and ${arch} was provisional - comparing both readings, only ${arch} found an entry signature ` +
        `and the analyst's stage derivation under ${arch} finished without refuting it, so the run continues ` +
        `(${stageSummary(stagesNow) || 'no stage'}). The map sets each stage's arch.`)
    await shell('arch-provisional-kept', 'Analyze',
      archDecisionCmd(`${arch} kept provisional - decided by comparing both readings, not refuted by the analyst's stage derivation`,
                      `detect-arch was unknown. Checked: ${(archProbe?.say ?? ['no comparison of the two readings']).join('; ')} ` +
                      `(entry signatures read from the exit codes and entry stub counts). The analyst's stage derivation: ` +
                      `${stageSummary(stagesNow) || 'no stage'} (arch_supported is not false and the carve verdict is not a partial extraction). ` +
                      `From here on the architecture follows each stage's arch in boot_stages.json`),
      OK_SCHEMA)
  }
}

async function checkMilestoneTokens() {
  firstStageEntry = stageMilestoneEntries.find(e => e.index === 0) ?? null
  if (stageMilestoneEntries.length) {
    let tokenAnswer = await shell('milestone-token-check', 'Analyze', tokenCheckCmd(), TOKEN_CHECK_SCHEMA)
    let found = tokenProblemsOf(tokenAnswer)
    if (found === null) {
      log('[bootweaver] analyze: ⚠ could not compare milestone_tokens.txt against the milestone list - whether the milestone names match is not confirmed.')
    } else if (found.length) {
      log(`[bootweaver] analyze: the milestone token file does not match the milestone list - ${found.join(' / ')}. Giving the exact milestone names for one correction.`)
      await agent(tokenFixPrompt(found),
        { agentType: 'firmware-analyzer', schema: ANALYST_SCHEMA, label: 'analyze-tokens', phase: 'Analyze' })
      tokenAnswer = await shell('milestone-token-recheck', 'Analyze', tokenCheckCmd(), TOKEN_CHECK_SCHEMA)
      found = tokenProblemsOf(tokenAnswer)
    }
    tokenProblems = found ?? []
    if (tokenProblems.length) {
      log(`[bootweaver] analyze: ★ warning - the milestone tokens still do not match the milestone list after the correction: ${tokenProblems.join(' / ')}. ` +
          'Milestones that do not match stay unobserved (no means of observation, not a verdict of unreachable).')
      await shell('token-mismatch-decision', 'Analyze',
        `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ${shq('milestone token mismatch')} ` +
        `${shq(tokenProblems.join(' / '))} ` +
        `${shq('the milestone names and milestone_tokens.txt still disagree after the correction request - those milestones continue unobserved')} || true`,
        OK_SCHEMA)
    }
  }
}

async function analyzeFirmware() {
  phase('Analyze')
  log(`[bootweaver] analyze: goal ${target} - milestone list: ${goals.join(' → ')} (stage milestones are settled after analysis)`)
  let stop = await checkPreconditions()
  if (stop) return stop
  await loadSocProfile()
  stop = await settleArchitecture()
  if (stop) return stop
  await stageKernelAssets()
  prior = await agent(priorAnalysisPrompt(),
    { agentType: 'firmware-analyzer', schema: ANALYST_SCHEMA, label: 'analyze', phase: 'Analyze' })
  const { blockers, koUnconfirmed } = priorBlockers()
  await settleStages(blockers)
  if (blockers.length) {
    const [code, detail] = blockers[0]
    return await stopForBlocker(code, detail)
  }
  await journalOpenFindings(koUnconfirmed)
  await checkMilestoneTokens()
  log(`[bootweaver] analyze: done - ${prior?.new_facts_count ?? 0} newly settled facts, ${prior?.undetermined_count ?? 0} undetermined`)
  return null
}

// ---- phase 2: build emulator ----
async function resetQemuTree() {
  const treeReset = await shell('qemu-tree-reset', 'Build',
    `bash "${PLUGIN}/scripts/build/qemu_source.sh" reset; RC=$?\n` +
    `echo "qemu_source_exit=$RC"\n` +
    `# Report exit_code from the qemu_source_exit= line, noop/restored/removed from the JSON\n` +
    `# on stdout, and the sentence qemu_source.sh printed on stderr as error.`,
    TREE_SCHEMA)
  if (!treeReset || treeReset.exit_code !== 0) {
    const why = treeReset?.error ||
      (treeReset ? `qemu_source.sh reset ended with exit code ${treeReset.exit_code}`
                 : 'no result from qemu_source.sh reset')
    await shell('record-tree-blocker', 'Build',
      `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" blocker code=BLOCKED_ENV ` +
      `detail=${shq(`could not restore the QEMU tree: ${why}`)} 2>/dev/null || true\n` +
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" note ` +
      `${shq(`stopped because the QEMU tree could not be restored: ${why}`)} 2>/dev/null || true`,
      OK_SCHEMA)
    log(`[bootweaver] stop: BLOCKED_ENV: could not restore the QEMU tree to pristine - ${why}`)
    log('    Next: rebuild the environment with /bootweaver:init, then run the same command again ' +
        '(the workspace is reused as is).')
    return {
      success: false, stopped: true, stop_reason: 'BLOCKED_ENV', detail: why,
      note: 'What the previous firmware left in the QEMU tree could not be undone, so nothing was built on this tree. ' +
            'A runtime environment problem, not a firmware verdict. Next: run /bootweaver:init, then the same command resumes.',
    }
  }
  if (treeReset.noop !== true) {
    log(`[bootweaver] build: QEMU tree restored - ${(treeReset.restored ?? []).length} reverted, ` +
        `${(treeReset.removed ?? []).length} removed`)
  }
  return null
}

async function applyCorePatch() {
  const coreFamily = corePatchFamily()
  const corePatch = await shell('core-patch', 'Build',
    `bash "${PLUGIN}/scripts/env/python.sh" build/patch_qemu.py --family ${coreFamily}; RC=$?\n` +
    `echo "patch_exit=$RC"\n` +
    `# Report exit_code from the patch_exit= line and the script's own output as output.`,
    { type: 'object',
      properties: { exit_code: { type: 'integer' }, output: { type: ['string', 'null'] } },
      required: ['exit_code'] })
  if (!corePatch || corePatch.exit_code !== 0) {
    const why = corePatch ? `exit code ${corePatch.exit_code}: ${String(corePatch.output ?? '').slice(0, 300)}`
                          : 'no result'
    await shell('record-core-blocker', 'Build',
      `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" blocker code=BLOCKED_BUILD ` +
      `detail=${shq(`patch_qemu.py --family ${coreFamily} failed: ${why}`)} 2>/dev/null || true`,
      OK_SCHEMA)
    log(`[bootweaver] stop: BLOCKED_BUILD: could not apply the QEMU core patch (${coreFamily}) - ${why}`)
    log(`[bootweaver] stop: Next: ${nextAction('BLOCKED_BUILD')}`)
    return {
      success: false, stopped: true, stop_reason: 'BLOCKED_BUILD', detail: why,
      note: 'A core patch applies only when its anchor occurs exactly once (the QEMU source may have changed). ' +
            'Nothing is fixed by guess. Next: check the output verbatim.',
    }
  }
  log(`[bootweaver] build: QEMU core patch set ${coreFamily} applied (family ${familyName})`)
  return null
}

async function detectStorageBeforeBuild() {
  const storage0 = await shell('detect-storage', 'Build', detectStorageCmd('latest'), STORAGE_SCHEMA)
  if (storage0?.hci_kind) {
    storageKind = storage0.hci_kind
    storageBasis = storage0.basis ?? 'none'
    if (storageBasis === 'bootloader_log') storageTried = 1
    await shell('record-storage', 'Build', recordStorageCmd(
      storageBasis === 'bootloader_log' ? 'before Build - the bootloader log of a previous run' : 'before Build - the device tree',
      storage0), OK_SCHEMA)
    log(`[bootweaver] build: boot storage ${storageKind} (basis ${storageBasis}, confidence ${storage0.confidence ?? '?'})` +
        (storageKind === 'unknown' ? ' - undetermined: the first bootloader log decides' : ''))
  } else {
    log('[bootweaver] build: ⚠ no result from detect_storage.py - the storage kind stays undetermined.')
  }
}

async function buildEmulator() {
  phase('Build')
  let stop = await resetQemuTree()
  if (stop) return stop
  stop = await applyCorePatch()
  if (stop) return stop
  await detectStorageBeforeBuild()
  const built = await generateEmulator(null)
  buildWarnings = Array.isArray(built?.build_warnings) ? built.build_warnings : []
  if (buildWarnings.length) {
    log(`[bootweaver] build: ${buildWarnings.length} storage synthesis warnings: ${buildWarnings.join(' / ')}`)
  }

  if (built && built.build_ok === false) {
    await shell('record-build-blocker', 'Build',
      `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" blocker code=BLOCKED_BUILD detail=${shq('ninja build failed')}`,
      OK_SCHEMA)
    log(`[bootweaver] stop: BLOCKED_BUILD: ${built.build_error ?? 'build failed'}`)
    log(`[bootweaver] stop: Next: ${nextAction('BLOCKED_BUILD')}`)
    return {
      success: false, stopped: true, stop_reason: 'BLOCKED_BUILD',
      detail: built.build_error,
      note: 'A build error is never fixed by guess. Next: check the output verbatim.',
    }
  }
  return null
}

// ---- phase 3: repair loop ----
async function readIterationBase() {
  const iterationBaseAnswer = await shell('iteration-base', 'Repair', iterationBaseCmd(), ITERATION_BASE_SCHEMA)
  const lastIterationRaw = iterationBaseAnswer?.last_iteration
  const lastIteration = lastIterationRaw == null || lastIterationRaw === '' ? NaN : Number(lastIterationRaw)
  const iterationBaseOk = Number.isInteger(lastIteration) && lastIteration >= 0 && lastIteration < NEGATIVE_RUN_BASE
  iterationBase = iterationBaseOk ? lastIteration : 0
  if (!iterationBaseOk) {
    log('[bootweaver] repair: ⚠ could not read the last iteration number of this workdir - starting at iteration 1. Iteration logs ' +
        'of a previous run with the same numbers may be overwritten.')
  } else if (iterationBase > 0) {
    log(`[bootweaver] repair: resuming - this workdir has records up to iteration ${iterationBase}, numbering continues from iteration ${iterationBase + 1} ` +
        `(iterations.jsonl ${iterationBaseAnswer.iterations_jsonl ?? '?'} · logs ${iterationBaseAnswer.logs ?? '?'}). ` +
        `The runtime iteration cap ${ITERATION_CAP} applies only to iterations run in this execution.`)
    await shell('iteration-base-decision', 'Repair',
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ${shq('iteration number')} ` +
      `${shq(`continuing from ${iterationBase + 1}`)} ` +
      `${shq(`the previous run left iterations up to ${iterationBase} - numbering from 1 again would overwrite the earlier console, kernel logs and traces ` +
             `and put the same number twice into iterations.jsonl`)} || true`,
      OK_SCHEMA)
  }
  iteration = iterationBase
}

function creditObservedMilestones(obs) {
  const newlyObserved = []
  if (obs && obs.run_ok !== false) {
    const seen = obs.milestones_reached?.length ? obs.milestones_reached : [obs.milestone ?? 'none']
    for (const g of seen) {
      if (goals.includes(g) && !observedMilestones.has(g)) { observedMilestones.add(g); newlyObserved.push(g) }
    }
  }
  return newlyObserved
}

async function checkRunOutcome(ctx) {
  const { obs } = ctx
  if (obs?.run_fault === true) {
    log(`[bootweaver] repair: iteration ${iteration}: QEMU exited abnormally - after console output, so an emulator defect (qemu_abort)`)
    await shell(`run-fault-${iteration}`, 'Repair',
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" note ` +
      `${shq(`iteration ${iteration} qemu_abort: ${obs?.run_fault_line ?? ''}`)}`,
      OK_SCHEMA)
  }

  if (obs?.run_ok === false) {
    log(`[bootweaver] repair: iteration ${iteration}: ★ the run itself failed - ${obs?.run_error ?? 'no execution_state.json'}`)
    await shell(`run-blocker-${iteration}`, 'Repair',
      `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" blocker code=BLOCKED_ENV ` +
      `detail=${shq(`iteration ${iteration} QEMU run failed: ${obs?.run_error ?? 'execution_state.json not written'}`)}\n` +
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" note ` +
      `${shq(`stopped on a run failure (iteration ${iteration}) - a harness or environment problem, not a firmware verdict`)}`,
      OK_SCHEMA)
    stopped = true; stopReason = 'BLOCKED_ENV'
    return 'break'
  }

  if (obs?.input_starved === true) {
    if (starvedRetries < STARVED_RETRIES) {
      starvedRetries += 1
      log(`[bootweaver] repair: iteration ${iteration}: ★ the input did not reach the gate ` +
          `(${obs?.rx_polls ?? '?'} polls, 0 bytes read). Not a firmware verdict, so ` +
          `the iteration is re-run without classification (${starvedRetries}/${STARVED_RETRIES}).`)
      await shell(`starved-${iteration}`, 'Repair',
        `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ` +
        `${shq(`iteration ${iteration}`)} ${shq('input starved - re-run')} ` +
        `${shq(`the firmware never read the bytes uart_harness sent ` +
               `(${obs?.input_summary ?? ''})`)}`,
        OK_SCHEMA)
      iteration -= 1
      ctx.skipSummary = true
      return 'continue'
    }
    log(`[bootweaver] repair: iteration ${iteration}: input starvation persists after ${STARVED_RETRIES} re-runs - ` +
        `treated as an observation and classified, but suspect input_plan's contiguous/empty_poll_budget ` +
        `and the gate supply window too.`)
  } else {
    starvedRetries = 0
  }
  return null
}

function noteIterationObservations(obs, goal) {
  if (obs?.storage_partition_table === 'missing' || obs?.storage_partition_table === 'ok') {
    if (storageVerdict !== obs.storage_partition_table) {
      storageVerdict = obs.storage_partition_table
      if (storageVerdict === 'missing') {
        log(`[bootweaver] repair: iteration ${iteration}: the firmware reported it could not read the partition table ` +
            `(${obs?.storage_token ?? ''}). This flow models the storage directly, so this is ` +
            `not a track boundary but **a defect of the storage we synthesized** - ` +
            `owned by machine-file-fixer (partition_table_unavailable).`)
      }
    }
  }

  log(`[bootweaver] repair: iteration ${iteration} (goal ${goal}) - milestone ${obs?.milestone ?? '?'}, ` +
      `${obs?.console_uniq ?? 0} distinct console lines, ${obs?.exceptions ?? '?'} exceptions, ` +
      `first ${obs?.origin_type ?? 'none'}@${obs?.origin_elr ?? 'none'}, ` +
      `stalled ${obs?.stall_count ?? 0}` +
      (obs?.injected ? ' ★ self-injection detected' : '') +
      ` · input: ${obs?.prompt_seen ? 'prompt seen' : 'prompt not seen'}` +
      `${obs?.rx_reported ? `, bytes read by the firmware ${obs?.rx_served ?? '?'}` : ''}` +
      (obs?.timeout_bound === true ? ' ★ timeout bound (running longer gives more)' : '') +
      (obs?.channels?.kernel_lines > 0
        ? ` · kernel channel ${obs.channels.kernel_lines} lines (last kernel time ${obs?.kernel_last_time ?? '?'}s, ` +
          `${obs?.kernel_uniq ?? '?'} distinct)`
        : '') +
      (obs?.early_exit ? ' ★ early exit on the exception-count limit' : ''))
  if (obs?.kernel?.gaps?.count > 0) {
    log(`[bootweaver] repair: iteration ${iteration}: suspected kernel log loss in ${obs.kernel.gaps.count} gaps, ` +
        `total ${obs.kernel.gaps.total_s}s / ${obs.kernel.gaps.span_s}s (gaps between memory dumps - ` +
        `not what the guest said but what we did not see)`)
  }
  if (obs?.guest_reset_signal === true) {
    log(`[bootweaver] repair: iteration ${iteration}: ★ reset/watchdog block access right after the kernel jump - hypothesis guest_reset_after_jump ` +
        `(undetermined). Passed to the classifier as a candidate.`)
  }
}

async function checkInputWait(ctx) {
  const { obs, newlyObserved } = ctx
  if (activeSurface === 'none' && !observedMilestones.has('kernel_handoff')) {
    if (newlyObserved.length === 0 && waitingForInput(obs)) inputWaitIterations += 1
    else inputWaitIterations = 0
    if (inputWaitIterations >= INPUT_WAIT_ITERATIONS) {
      const detail =
        `a bootloader derived as having no input path (autoboot) was observed waiting for input for ${inputWaitIterations} ` +
        `consecutive iterations - ${obs?.rx_polls ?? '?'} console receive polls, ${obs?.exceptions ?? '?'} exceptions, ` +
        `no new milestone reached. ` +
        `Either the derivation that there is no surface is wrong, or it stopped at a step that needs input`
      await shell(`record-input-blocker-${iteration}`, 'Repair',
        `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" blocker code=BLOCKED_NO_INPUT_PATH ` +
        `detail=${shq(detail)}\n` +
        `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" note ${shq(`hard blocker BLOCKED_NO_INPUT_PATH: ${detail}`)}`,
        OK_SCHEMA)
      log(`[bootweaver] stop: BLOCKED_NO_INPUT_PATH (iteration ${iteration}): ${detail}`)
      log(`[bootweaver] stop: Next: ${nextAction('BLOCKED_NO_INPUT_PATH')}`)
      stopped = true; stopReason = 'BLOCKED_NO_INPUT_PATH'
      return 'break'
    }
  } else {
    inputWaitIterations = 0
  }
  return null
}

async function noteAutoboot(obs) {
  if (autobootState === 'pending' && observedMilestones.has('kernel_handoff')) {
    autobootState = 'observed'
    log(`[bootweaver] repair: iteration ${iteration}: autoboot observed - the kernel jump (kernel_handoff) was reached without an input command.` +
        (obs?.rx_reported && Number(obs?.rx_served ?? 0) > 0
          ? ` Note: the firmware read ${obs.rx_served} bytes the harness sent - this does not mean there was no input at all.`
          : ''))
    await shell(`autoboot-observed-${iteration}`, 'Repair',
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ${shq('autoboot')} ` +
      `${shq('pending → observed')} ` +
      `${shq(`kernel_handoff reached in iteration ${iteration} (command sent: ${obs?.command_sent ? 'yes' : 'no'}` +
             `${obs?.rx_reported ? `, harness bytes read by the firmware ${obs?.rx_served ?? '?'}` : ''})`)} || true`,
      OK_SCHEMA)
  }
}

async function deriveMemoryLogPlan(ctx) {
  const { obs, newlyObserved } = ctx
  if (!memoryLogPlanKnown && target !== 'bootloader' && Number(obs?.console_bytes ?? 0) > 0 &&
      (memoryLogAttempts === 0 || newlyObserved.length > 0)) {
    memoryLogAttempts += 1
    const plan = await shell(`memory-log-plan-${iteration}`, 'Repair', derivePlanCmd(iteration), PLAN_SCHEMA)
    if (plan?.present === true) memoryLogPlanKnown = true
    if (plan?.derived === true) {
      log(`[bootweaver] repair: iteration ${iteration}: memory-dump region derived - ${JSON.stringify(plan.plan ?? {})} ` +
          `(the kernel log is read from RAM from the next iteration)`)
      await agent(memoryLogEvidencePrompt(iteration, plan),
        { agentType: 'firmware-analyzer', schema: OK_SCHEMA, label: `memory-log-evidence-${iteration}`, phase: 'Repair' })
    } else if (plan && plan.present !== true && plan.reason) {
      log(`[bootweaver] repair: iteration ${iteration}: memory-dump region not derived yet - ${plan.reason}`)
    }
  }
}

async function recheckBootStorage(ctx) {
  const { goal, obs, newlyObserved } = ctx
  if (storageBasis !== 'bootloader_log' && Number(obs?.console_bytes ?? 0) > 0 &&
      (storageTried === 0 || newlyObserved.length > 0)) {
    storageTried += 1
    const m = await shell(`detect-storage-${iteration}`, 'Repair',
      detectStorageCmd(`${workdir}/logs/console_${iteration}.txt`), STORAGE_SCHEMA)
    if (m?.hci_kind && m.basis === 'bootloader_log') {
      await shell(`record-storage-${iteration}`, 'Repair',
        recordStorageCmd(`iteration ${iteration} - bootloader log`, m), OK_SCHEMA)
      const before = storageKind
      storageKind = m.hci_kind
      storageBasis = 'bootloader_log'
      log(`[bootweaver] repair: iteration ${iteration}: boot storage verdict ${before} → ${storageKind} (bootloader log, confidence ${m.confidence ?? '?'})`)
      const key = `storage_kind:${before}->${storageKind}`
      if (before !== storageKind && !(obs?.tried_changes ?? []).includes(key)) {
        const why = `the emulator and the storage were built for boot storage ${before}, but the bootloader's own log ` +
                    `says ${storageKind}: ${(m.evidence ?? [])[0] ?? m.reason ?? ''}`
        log(`[bootweaver] repair: iteration ${iteration}: ★ layer verdict - build-layer premise (boot storage) corrected, rebuilding the emulator and the storage`)
        await shell(`storage-decision-${iteration}`, 'Repair',
          `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ` +
          `${shq(`iteration ${iteration}`)} ${shq(`emulator regeneration (${key})`)} ${shq(why)} || true`,
          OK_SCHEMA)
        const rebuilt = await generateEmulator({
          iteration, reason: why,
          change: `Rebuild the boot storage for ${storageKind} (build_storage_image.py --family ${familyFlag()} --storage ${storageKind}, and ` +
                  `"storage" in storage_layout.json) and use the storage model that matches: ` +
                  (storageKind === 'emmc'
                    ? 'the eMMC controller model - not the UFS host controller of ufs_controller.c.tmpl'
                    : 'the UFS host controller model') +
                  `. Keep every other derived value as it is.`,
        })
        buildWarnings = Array.isArray(rebuilt?.build_warnings) ? rebuilt.build_warnings : buildWarnings
        if (rebuilt && rebuilt.build_ok === false) {
          await shell(`storage-rebuild-blocker-${iteration}`, 'Repair',
            `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" blocker code=BLOCKED_BUILD ` +
            `detail=${shq(`iteration ${iteration}: emulator regeneration after the boot storage correction failed`)}`,
            OK_SCHEMA)
          log(`[bootweaver] stop: BLOCKED_BUILD: iteration ${iteration}: the rebuild after the boot storage correction failed.`)
          stopped = true; stopReason = 'BLOCKED_BUILD'
          return 'break'
        }
        await shell(`storage-rebuild-record-${iteration}`, 'Repair',
          journalTryEnd(iteration, 'build_layer', why, `boot storage ${before} → ${storageKind}`, obs?.summary ?? '') + `\n` +
          recordIterationCmd(iteration, goal, obs, 'build_layer', 'build', key, 'applied', -1, false,
                         `boot storage settled as ${storageKind} by the bootloader log`),
          OK_SCHEMA)
        iterationLog.push({ iteration, goal, category: 'build_layer', fixer: 'build', change_key: key,
                        rationale: `boot storage ${before} -> ${storageKind}` })
        ctx.hang = 'build_layer'; ctx.fixer = 'build'; ctx.result = 'rebuilt'
        return 'continue'
      }
    }
  }
  return null
}

async function readDerivedHangs(ctx) {
  const derived = await shell(`derived-peek-${iteration}`, 'Repair',
    `bash "${PLUGIN}/scripts/env/python.sh" analysis/count_new_findings.py "${workdir}" --peek`,
    DERIVED_SCHEMA)
  ctx.derivedRows = derived?.hangs ?? []
  ctx.derivedTable = renderDerived(ctx.derivedRows)
}

async function superviseIteration(ctx) {
  const { goal, obs } = ctx
  ctx.sup = await agent(supervisorPrompt(iteration, goal, obs, ctx.derivedTable),
    { agentType: 'supervisor', schema: SUPERVISOR_SCHEMA, label: `supervisor-${iteration}`,
      phase: 'Repair', model: 'opus', effort: obs?.needs_layer_review ? 'high' : 'medium' })
  ctx.route = ctx.sup?.route ?? 'fault-classifier'
  if (obs?.stop === true && ctx.route !== 'stop') {
    await shell(`force-stop-${iteration}`, 'Repair',
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ` +
      `${shq(`supervisor iteration ${iteration}`)} ${shq('forced stop')} ` +
      `${shq(`the stop conditions say stop=true (${obs?.stop_reason}) but the supervisor tried to route around it with ${ctx.route}; the fact wins`)}`,
      OK_SCHEMA)
    log(`[bootweaver] stop: the supervisor tried to route around a stop, forcing the stop (${obs?.stop_reason})`)
    ctx.route = 'stop'
  }

  if (ctx.route === 'stop') {
    stopped = true
    stopReason = obs?.stop_reason ?? 'EXHAUSTED'
    return 'break'
  }
  return null
}

async function withdrawBypass(ctx) {
  const { goal, obs, sup } = ctx
  const revertIteration = Number(sup?.revert?.iteration ?? 0)
  const key = `revert:${revertIteration}`
  if (!revertIteration || (obs?.tried_changes ?? []).includes(key)) {
    log(`[bootweaver] repair: iteration ${iteration}: nothing to revert, or that iteration was already reverted - sending to classification.`)
    ctx.route = 'fault-classifier'
  } else {
    log(`[bootweaver] repair: iteration ${iteration}: ★ Bypass withdrawn (iteration ${revertIteration}) - ${sup?.revert?.reason ?? ''}`)
    const rev = await shell(`revert-${iteration}`, 'Repair',
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ` +
      `${shq(`supervisor iteration ${iteration}`)} ${shq(`Bypass withdrawn (iteration ${revertIteration})`)} ` +
      `${shq(sup?.revert?.reason ?? '')}\n` +
      `bash "${PLUGIN}/scripts/repair/revert_repair.sh" "${workdir}" ${revertIteration} ` +
      `${shq(sup?.revert?.reason ?? '')}; REV=$?\n` +
      `if [ $REV -eq 0 ]; then\n` +
      `  bash "${PLUGIN}/scripts/build/sync_emulator.sh" "${workdir}" ${machine} && ` +
      `(cd ~/qemu-build/qemu-10.2.2/build && ninja qemu-system-aarch64)\n` +
      `fi\n` +
      `# Report reverted/reason from the revert_repair.sh JSON, build_ok from ninja.`,
      {
        type: 'object',
        properties: {
          reverted: { type: 'boolean' },
          reason: { type: ['string', 'null'] },
          build_ok: { type: ['boolean', 'null'] },
        },
        required: ['reverted'],
      })

    if (!rev || rev.reverted !== true) {
      log(`[bootweaver] repair: iteration ${iteration}: cannot revert - ${rev?.reason ?? ''} · classification continues.`)
      ctx.route = 'fault-classifier'
    } else {
      if (rev.build_ok === false) {
        await shell(`revert-build-blocker-${iteration}`, 'Repair',
          `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" blocker code=BLOCKED_BUILD ` +
          `detail=${shq(`iteration ${iteration}: rebuild after the bypass withdrawal failed`)}`,
          OK_SCHEMA)
        log(`[bootweaver] stop: BLOCKED_BUILD: iteration ${iteration}: the rebuild after the bypass withdrawal failed.`)
        stopped = true; stopReason = 'BLOCKED_BUILD'
        return 'break'
      }
      await shell(`revert-record-${iteration}`, 'Repair',
        `echo ${shq(`| run ${iteration} | Bypass withdrawn (iteration ${revertIteration}) | ${sup?.revert?.reason ?? ''} |`)} ` +
        `>> "${workdir}/ITERATIONS.md"\n` +
        journalTryEnd(iteration, 'bypass_revert', sup?.revert?.reason ?? '',
                      `change of iteration ${revertIteration} removed`, obs?.summary ?? '') + `\n` +
        recordIterationCmd(iteration, goal, obs, 'bypass_revert', 'supervisor', key,
                       'applied', ctx.analystNewFacts, false),
        OK_SCHEMA)
      iterationLog.push({ iteration, goal, category: 'bypass_revert', fixer: 'supervisor',
                        change_key: key })
      ctx.hang = 'bypass_revert'; ctx.fixer = 'supervisor'; ctx.result = 'bypass withdrawn'
      return 'continue'
    }
  }
  return null
}

async function rebuildForLayer(ctx) {
  const { goal, obs, sup } = ctx
  const key = sup?.build_change?.change_key
  const tried = (obs?.tried_changes ?? [])
  if (!key || !sup?.build_change?.change) {
    log(`[bootweaver] repair: iteration ${iteration}: rebuild was requested without a concrete change, back to classification.`)
    ctx.route = 'fault-classifier'
  } else if (tried.includes(key)) {
    log(`[bootweaver] repair: iteration ${iteration}: rebuild ${key} was already tried, refused and sent to classification.`)
    ctx.route = 'fault-classifier'
  } else {
    log(`[bootweaver] repair: iteration ${iteration}: ★ layer verdict - judged a ${sup?.layer ?? 'build'}-layer problem, regenerating the emulator`)
    log(`         basis: ${sup?.build_change?.reason ?? sup?.decision_note ?? ''}`)
    await shell(`rebuild-decision-${iteration}`, 'Repair',
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ` +
      `${shq(`supervisor iteration ${iteration}`)} ${shq(`emulator regeneration (${key})`)} ` +
      `${shq(sup?.build_change?.reason ?? '')}`,
      OK_SCHEMA)

    const rebuilt = await generateEmulator({
      iteration, reason: sup?.build_change?.reason ?? sup?.decision_note ?? '',
      change: sup?.build_change?.change,
    })
    if (Array.isArray(rebuilt?.build_warnings)) buildWarnings = rebuilt.build_warnings

    if (rebuilt && rebuilt.build_ok === false) {
      await shell(`rebuild-blocker-${iteration}`, 'Repair',
        `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" blocker code=BLOCKED_BUILD ` +
        `detail=${shq(`iteration ${iteration}: emulator regeneration failed`)}`,
        OK_SCHEMA)
      log(`[bootweaver] stop: BLOCKED_BUILD: iteration ${iteration}: emulator regeneration failed.`)
      stopped = true; stopReason = 'BLOCKED_BUILD'
      return 'break'
    }

    await shell(`rebuild-record-${iteration}`, 'Repair',
      journalTryEnd(iteration, 'build_layer',
                    sup?.build_change?.reason ?? '',
                    sup?.build_change?.change ?? '', obs?.summary ?? '') + `\n` +
      recordIterationCmd(iteration, goal, obs, 'build_layer', 'build', key,
                     'applied', ctx.analystNewFacts, false),
      OK_SCHEMA)
    iterationLog.push({ iteration, goal, category: 'build_layer', fixer: 'build',
                    change_key: key })
    ctx.hang = 'build_layer'; ctx.fixer = 'build'; ctx.result = 'rebuilt'
    return 'continue'
  }
  return null
}

async function advanceGoal(ctx) {
  const { goal, obs } = ctx
  const reachedList = (obs?.milestones_reached?.length ? obs.milestones_reached
                                                       : [obs?.milestone ?? 'none'])
  const reachedIndex = reachedList.reduce(
    (best, name) => Math.max(best, goals.indexOf(name)), -1)
  const goalMet = reachedIndex >= goalIndex

  if (goalMet) {
    const cleared = goals.slice(goalIndex, reachedIndex + 1)
    const clearedSeen = cleared.filter(g => observedMilestones.has(g))
    const clearedPassed = cleared.filter(g => !observedMilestones.has(g))
    clearedPassed.forEach(g => passedOverMilestones.add(g))
    goalIndex = reachedIndex + 1
    reachedObs = obs
    reachedIteration = iteration
    log(`[bootweaver] repair: ★ goal ${clearedSeen.map(g => `"${g}"`).join(', ')} reached` +
        (clearedPassed.length
          ? ` (passed without observation: ${clearedPassed.map(g => `"${g}"`).join(', ')} - a higher milestone was observed, ` +
            `so the loop moved on; not counted as reached)`
          : '') + ' — ' +
        (goalIndex >= goals.length ? 'The whole milestone list is cleared.' : `The next goal is "${goals[goalIndex]}".`))
    let aliveNote = null
    if (cleared.includes('early_kernel')) {
      const ev = obs?.early_kernel_evidence
      if (ev) {
        const banner = aliveBanner(ev)
        if (observedMilestones.has('early_kernel')) earlyKernelBasis = { channel: ev.channel ?? null, banner, iteration }
        aliveNote = `early_kernel evidence: channel ${ev.channel ?? '?'}` +
          (ev.token ? `, token "${ev.token}"` : '') +
          (ev.kernel_time != null ? `, kernel time ${ev.kernel_time}s` : '') +
          (ev.task ? `, task ${ev.task}` : '') +
          (banner === 'not_observed' ? ' - banner not observed (judged by an alternate token)'
            : banner === 'observed' ? ' - banner observed'
            : ' - banner not checked (string match only)')
        if (ev.note && banner !== 'not_observed') aliveNote += ` (${ev.note})`
      } else {
        if (observedMilestones.has('early_kernel')) earlyKernelBasis = { channel: null, banner: 'unknown', iteration }
        aliveNote = 'no early_kernel evidence record - the execution record has no early_kernel_evidence'
      }
      log(`[bootweaver] repair: ${aliveNote}`)
    }
    const spent = iterationLog.filter(r => r.goal === goal)
    const last = spent[spent.length - 1]
    const tried = spent.length
      ? spent.map(r => `${r.category ?? '?'}→${r.change_key ?? '-'}`).join(' · ')
      : 'reached without a change (the changes of earlier iterations opened up to this milestone)'
    const rangeText = spent.length
      ? `${spent[0].iteration}-${spent[spent.length - 1].iteration}` : String(iteration)
    const fixText = last?.change_key
      ? `${last.change_key}${last.rationale ? ` — ${last.rationale}` : ''}`
      : 'reached by the changes accumulated up to the previous iteration'

    await shell(`goal-${iteration}`, 'Repair',
      journalTryEnd(iteration, 'goal reached', `${obs?.milestone} milestone confirmed in the firmware output`,
                    'moving on to the next goal', obs?.console ?? '') + `\n` +
      recordIterationCmd(iteration, goal, obs, 'reached', null, null, 'progress', -1, false) + `\n` +
      (aliveNote
        ? `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ${shq('early_kernel evidence')} ` +
          `${shq(aliveNote)} ${shq(`iteration ${iteration}`)} || true\n`
        : '') +
      (clearedPassed.length
        ? `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" note ` +
          `${shq(`iteration ${iteration}: milestones passed without observation ${clearedPassed.join(', ')} (a higher milestone was observed)`)} || true\n`
        : '') +
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" resolution ` +
      `${shq(goal)} ${shq(tried)} ${shq(fixText)} ${shq(obs?.console ?? '')} || true\n` +
      `bash "${PLUGIN}/scripts/env/python.sh" records/record.py "${workdir}" resolution ` +
      `stop=${shq(goal)} tried=${shq(tried)} fix=${shq(fixText)} ` +
      `iterations=${shq(rangeText)} evidence=${shq(obs?.console ?? '')} || true`,
      OK_SCHEMA)
    ctx.hang = 'none'; ctx.result = 'advanced'
    return 'continue'
  }
  return null
}

async function classifyBootHang(ctx) {
  const { goal, obs, sup } = ctx
  const guestResetNoKernel = obs?.guest_reset_signal === true &&
    !(obs?.milestones_reached ?? []).includes('early_kernel')
  ctx.cls = await agent(classifierPrompt(iteration, goal, obs, ctx.derivedTable, sup, guestResetNoKernel),
    { agentType: 'fault-classifier', schema: CLASSIFIER_SCHEMA, label: `classify-${iteration}`, phase: 'Repair' })
  ctx.hang = ctx.cls?.category ?? 'unknown'
  ctx.ranked = (ctx.cls?.fixer_ranking ?? [])
    .filter(f => KNOWN_FIXERS.includes(f?.fixer))
    .sort((a, b) => (a?.rank ?? 99) - (b?.rank ?? 99))
  if (ctx.cls?.category === 'guest_reset_after_jump' && ctx.ranked.length === 0 && !ctx.escalated) {
    log(`[bootweaver] repair: iteration ${iteration}: classified guest_reset_after_jump (hypothesis) - no owner fixer, requesting analysis.`)
    await escalateInIteration(ctx, '-reset',
      'the classifier named guest_reset_after_jump, a hypothesis in the family table (see ' +
      '"SoC boot hangs"). Do NOT fix it and do not name a cause in advance: follow the ' +
      "row's own steps - when the reset/watchdog access appears after the jump, the guest PC " +
      'that performs it (a narrow trace), and the call path of that function. If no access ' +
      'appears after the jump, drop the hypothesis and say so. Write a derived-boot-hang row ' +
      'only once a mechanism is established.',
      'analysis escalation (guest_reset_after_jump)')
  }
}

async function repairWithFixers(ctx) {
  const { goal, obs, sup, cls, ranked } = ctx
  const derivedOwner = ctx.derivedRows
    .map(r => r.fixer)
    .find(f => KNOWN_FIXERS.includes(f))

  if (ranked.length === 0 && !derivedOwner) {
    log(`[bootweaver] repair: iteration ${iteration}: unclassifiable (unknown) and no derived owner - handing to re-analysis.`)
    await shell(`unknown-${iteration}`, 'Repair',
      journalTryEnd(iteration, 'unknown',
                    cls?.novelty?.why ?? 'signature matches no known category',
                    'handed to firmware-analyzer re-analysis', obs?.summary ?? '') + `\n` +
      recordIterationCmd(iteration, goal, obs, cls?.category ?? 'unknown', null, null,
                     'stall', ctx.analystNewFacts, false),
      OK_SCHEMA)
    ctx.result = 'no change (re-analysis)'
    return 'continue'
  }
  const prescribed = KNOWN_FIXERS.includes(sup?.prescribed_fixer)
    ? sup.prescribed_fixer : null

  await shell(`hypothesis-${iteration}`, 'Repair',
    `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" hypothesis ` +
    `${shq(`iteration ${iteration}: the boot hang is "${cls?.category ?? 'unknown'}"` +
           (cls?.why ? ` — ${cls.why}` : ''))} ` +
    `${shq(`apply the remedy of ${prescribed ?? ranked[0]?.fixer ?? derivedOwner ?? 'no fixer yet'} and ` +
           `judge by whether the next iteration's execution state moves`)} || true`,
    OK_SCHEMA)

  const candidates = []
  const addCandidate = f => {
    if (f && KNOWN_FIXERS.includes(f) && !candidates.includes(f)) candidates.push(f)
  }
  addCandidate(prescribed)
  ranked.forEach(r => addCandidate(r?.fixer))
  addCandidate(derivedOwner)

  if (prescribed) {
    log(`[bootweaver] repair: iteration ${iteration}: supervisor prescription - ${prescribed}`)
  } else if (!ranked.length) {
    log(`[bootweaver] repair: iteration ${iteration}: classified unknown, but the derived table names ${candidates[0]} as owner - handing over.`)
  }

  let fix = null
  let chosen = candidates[0]
  const declined = []
  for (const candidate of candidates) {
    chosen = candidate
    const attempt = await agent(fixerPrompt(iteration, goal, obs, cls, ctx.derivedTable, sup, declined),
      { agentType: candidate, schema: FIXER_SCHEMA, label: `${candidate}-${iteration}`, phase: 'Repair' }
    )
    if (attempt && !attempt.not_mine && !attempt.no_new_change && attempt.change) {
      fix = attempt
      break
    }
    declined.push(`${candidate}(not_mine=${attempt?.not_mine === true}, ` +
                  `no_new_change=${attempt?.no_new_change === true})`)
    noteDecline(iteration, candidate, attempt)
    log(`[bootweaver] repair: iteration ${iteration}: ${candidate} declined ` +
        `(not_mine=${attempt?.not_mine === true}, no_new_change=${attempt?.no_new_change === true})`)
  }

  if (!fix) {
    log(`[bootweaver] repair: iteration ${iteration}: every fixer asked declined (${declined.join('; ')}) - handing to re-analysis.`)
    if (!ctx.escalated) {
      await escalateInIteration(ctx, '-declined',
        `every fixer asked declined this boot hang (${declined.join('; ')}). Derive the mechanism ` +
        `and its owner; write a derived-boot-hang row only once a mechanism is established.`,
        'analysis escalation (all declined)')
    }
    await shell(`decline-${iteration}`, 'Repair',
      journalTryEnd(iteration, cls?.category ?? 'unknown', `every fixer declined (${declined.join('; ')})`,
                    'handed to firmware-analyzer re-analysis', obs?.summary ?? '') + `\n` +
      recordIterationCmd(iteration, goal, obs, cls?.category ?? 'unknown', null, null,
                         'stall', ctx.analystNewFacts, true),
      OK_SCHEMA)
    ctx.fixer = 'none (all declined)'; ctx.result = 'no change'
    return 'continue'
  }
  const change = {
    iteration, goal, obs, category: cls?.category, fixer: chosen, changeKey: fix?.change_key,
    rationale: fix?.rationale, progress: fix?.one_line_progress ?? '',
    cause: fix?.rationale ?? '', fixText: fix?.change?.description ?? '',
    newFacts: ctx.analystNewFacts }
  ctx.fixer = chosen
  const flow = await applyChange(change)
  ctx.result = change.outcome
  return flow
}

async function repairIterationSteps(ctx) {
  const { obs } = ctx
  let flow = await checkRunOutcome(ctx)
  if (flow) return flow
  noteIterationObservations(obs, ctx.goal)
  flow = await checkInputWait(ctx)
  if (flow) return flow
  await noteAutoboot(obs)
  await deriveMemoryLogPlan(ctx)
  flow = await recheckBootStorage(ctx)
  if (flow) return flow
  await readDerivedHangs(ctx)
  flow = await superviseIteration(ctx)
  if (flow) return flow
  if (ctx.route === 'revert') {
    flow = await withdrawBypass(ctx)
    if (flow) return flow
  }
  if (ctx.route === 'rebuild') {
    flow = await rebuildForLayer(ctx)
    if (flow) return flow
  }
  flow = await advanceGoal(ctx)
  if (flow) return flow
  if (ctx.route === 'verify' || ctx.route === 'next_goal') {
    log(`[bootweaver] repair: the supervisor claimed the goal was reached (${ctx.route}) but the observed milestone is ` +
        `"${obs?.milestone}", so it is not accepted and classification continues.`)
  }
  if (ctx.route === 'firmware-analyzer' || obs?.escalate_to_analyst) {
    await escalateInIteration(ctx, '', null, 'analysis escalation')
  }
  await classifyBootHang(ctx)
  return await repairWithFixers(ctx)
}

async function runRepairIteration(goal) {
  const obs = await shell(`run-${iteration}`, 'Repair',
    `${MAX_EXCEPTIONS > 0 ? `MAX_EXCEPTIONS=${MAX_EXCEPTIONS} ` : ''}TIMEOUT=${RUN_TIMEOUT} ` +
    `bash "${PLUGIN}/scripts/run/run_iteration.sh" "${workdir}" ${machine} ${iteration} ` +
    `${shq(goal)} ${shq(milestonesArg)} ${shq(bootloader_path)} help ${shq(activeSurface)}\n` +
    `\n# This prints ONE execution record, also saved to ${workdir}/execution_record.json.\n` +
    `# Relay it as-is. Do not merge, re-derive or adjust any field - above all\n` +
    `# stop and stop_reason, which the workflow enforces against your route.\n` +
    `# kernel_log and host_log are file paths or null: relay a null as null, never as a path you made up.`,
    RUN_SCHEMA)
  const ctx = {
    goal, obs, newlyObserved: creditObservedMilestones(obs), route: null, sup: null, cls: null, ranked: [],
    analystNewFacts: -1, derivedRows: [], derivedTable: '', escalated: false,
    hang: null, fixer: null, result: null, skipSummary: false,
  }
  const flow = await repairIterationSteps(ctx)
  if (!ctx.skipSummary) {
    const result = stopped ? `stopped (${stopReason})` : (ctx.result ?? 'no change')
    log(`[bootweaver] repair: iteration ${iteration} | hang: ${ctx.hang ?? 'unclassified'} | ` +
        `fixer: ${ctx.fixer ?? 'none'} | result: ${result}`)
  }
  return flow
}

async function finishRepairLoop() {
  const reachedAll = goalIndex >= goals.length
  if (iteration - iterationBase >= ITERATION_CAP && !reachedAll && !stopped) {
    log(`[bootweaver] repair: runtime iteration cap ${ITERATION_CAP} reached (iterations ${iterationBase + 1}-${iteration} of this execution). Not a verdict that the goal is unreachable but ` +
        `a runtime limit. Next: run the same command again and the run continues.`)
  }

  if (stopped) {
    const summary = await shell('stop-report', 'Repair',
      `bash "${PLUGIN}/scripts/env/python.sh" run/stop_conditions.py "${workdir}" --milestones "${milestonesArg}"\n` +
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" note ` +
      `${shq(`stop: ${stopReason} - the goal is structurally unreachable. Resumable.`)}`,
      {
        type: 'object',
        properties: {
          best_milestone: { type: ['string', 'null'] },
          best_progress: { type: 'object' },
          tried_changes: { type: 'array' },
        },
      })
    const depth = summary?.best_progress ?? {}
    log(`[bootweaver] stop: ${stopReason}. Best milestone reached: ${summary?.best_milestone ?? 'none'}` +
        (depth?.uniq ? ` · deepest boot: ${depth.uniq} distinct console lines (iteration ${depth.iteration ?? '-'})` : ''))

    await shell('write-resume', 'Repair',
      `bash "${PLUGIN}/scripts/env/python.sh" records/make_resume.py "${workdir}" ` +
      `--milestones ${shq(milestonesArg)} ` +
      `--command ${shq(`/bootweaver:start ${target}`)} || true\n` +
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" note ` +
      `${shq(`stop (${stopReason}) - RESUME.md written. Before resuming, read the "Execution state moved = unchanged" rows first.`)} || true`,
      OK_SCHEMA)
    const stopBypass = await stopBypassState()
    await shell('session-close-stop', 'Repair',
      (stopBypass.count > 0
        ? `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" note ` +
          `${shq(`at the stop (${stopReason}): verify_ok observed, ${bypassText(stopBypass.count)} (mark F) in the ledger - reached_bypassed`)} || true\n`
        : '') +
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" session-end ` +
      `${shq('/bootweaver:start')} ` +
      `${shq(`stop ${stopReason} · reached ${observedCount()}/${goals.length} · iteration ${iteration}`)} || true`,
      OK_SCHEMA)
    log(`[bootweaver] stop: handover written to ${workdir}/RESUME.md.`)
    log(`[bootweaver] stop: Next: ${nextAction(stopReason)}`)
    const result = {
      success: false, stopped: true, stop_reason: stopReason,
      iterations_run: iteration, iterations_this_invocation: iteration - iterationBase, iteration_start: iterationBase + 1,
      goals, reached_milestones: reachedGoals(),
      passed_over: goals.filter(g => passedOverMilestones.has(g)),
      milestone_states: milestoneStates(goals, observedMilestones, stopBypass.count ?? 0), autoboot: autobootState,
      verify_bypass: stopBypass,
      milestone_token_problems: tokenProblems,
      early_kernel_basis: earlyKernelBasis,
      best_milestone: summary?.best_milestone ?? null,
      best_progress: depth,
      tried_changes: summary?.tried_changes ?? [],
      resume_file: `${workdir}/RESUME.md`,
      note: 'Do not report this as verified. It is an honest incomplete run; Next: run the same command again and it continues. ' +
            `What was tried and what is left is in ${workdir}/RESUME.md.`,
    }
    await writeResult(stopResultSummary(result))
    return result
  }

  if (!reachedAll) {
    const capBypass = await stopBypassState()
    await shell('resume-iteration-cap', 'Repair',
      `bash "${PLUGIN}/scripts/env/python.sh" records/make_resume.py "${workdir}" ` +
      `--milestones ${shq(milestonesArg)} ` +
      `--command ${shq(`/bootweaver:start ${target}`)} || true\n` +
      (capBypass.count > 0
        ? `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" note ` +
          `${shq(`at the iteration cap: verify_ok observed, ${bypassText(capBypass.count)} (mark F) in the ledger - reached_bypassed`)} || true\n`
        : '') +
      `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" session-end ` +
      `${shq('/bootweaver:start')} ` +
      `${shq(`runtime iteration cap (${ITERATION_CAP}) · reached ${observedCount()}/${goals.length}`)} || true`,
      OK_SCHEMA)
    log(`[bootweaver] stop: iteration cap - handover written to ${workdir}/RESUME.md.`)
    log(`[bootweaver] stop: Next: ${nextAction('RUNTIME_ITERATION_CAP')}`)
    const result = {
      success: false, stopped: false, stop_reason: 'RUNTIME_ITERATION_CAP',
      iterations_run: iteration, iterations_this_invocation: iteration - iterationBase, iteration_start: iterationBase + 1,
      goals, reached_milestones: reachedGoals(),
      passed_over: goals.filter(g => passedOverMilestones.has(g)),
      milestone_states: milestoneStates(goals, observedMilestones, capBypass.count ?? 0), autoboot: autobootState,
      verify_bypass: capBypass,
      milestone_token_problems: tokenProblems,
      early_kernel_basis: earlyKernelBasis,
      resume_file: `${workdir}/RESUME.md`,
      note: `The runtime iteration cap (${ITERATION_CAP}). Not a verdict that the goal is unreachable; Next: run again and it ` +
            `continues. What was tried is in ${workdir}/RESUME.md.`,
    }
    await writeResult(stopResultSummary(result))
    return result
  }
  return null
}

async function repairLoop() {
  phase('Repair')
  await readIterationBase()
  while (goalIndex < goals.length && !stopped && iteration - iterationBase < ITERATION_CAP) {
    iteration += 1
    if (await runRepairIteration(goals[goalIndex]) === 'break') break
  }
  return await finishRepairLoop()
}

// ---- phase 4: verify ----
async function verify() {
  phase('Verify')
  await shell('verify-phase', 'Verify',
    `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" phase "Verify" || true`, OK_SCHEMA)
  const vIteration = reachedIteration || iteration
  const vTrace = reachedObs?.trace ?? ''
  const prep = await shell('verify-prep', 'Verify',
    `bash "${PLUGIN}/scripts/env/python.sh" verify/prepare_evidence.py "${workdir}" --iteration ${vIteration} ` +
    `--flatten "${workdir}/unpacked" --label unpacked || true\n` +
    `# Report the "ok" field of the JSON it printed (false when it printed none).`,
    { type: 'object', properties: { ok: { type: 'boolean' }, notes: { type: 'array' } }, required: ['ok'] })
  if (!prep || prep.ok !== true) {
    log('[bootweaver] verify: ⚠ prepare_evidence.py did not prepare all comparison material - check 2 compares only what was prepared. ' +
        'This narrows the comparison; it is not a pass.')
  }
  await shell('verify-clear-negative', 'Verify',
    `rm -f "${workdir}/logs/avb_negative.txt" || true`, OK_SCHEMA)

  let stage1 = await shell('verify-stage1', 'Verify', verifyCommand(vIteration, vTrace), VERIFY_SCHEMA)
  if (!stage1) {
    log('[bootweaver] verify: ⚠ no result from step 1 (verify.py) - the verifier runs it itself.')
  }
  const NEG_RUN = NEGATIVE_RUN_BASE + vIteration
  let negative = { performed: false, reason: !NEGATIVE_TEST
    ? 'turned off with negative_test=false'
    : target === 'bootloader' ? 'goal bootloader has no verification milestone (verify_ok)'
    : !stage1 ? 'no result from step 1 (verify.py), so the negative test was not run'
    : 'the step 1 verdict is not VERIFIED, so the negative test was not run' }
  if (NEGATIVE_TEST && target !== 'bootloader' && stage1?.verdict === 'VERIFIED') {
    log(`[bootweaver] verify: negative test - corrupting one bit of a storage-image copy and running one more iteration ` +
        `(at most ${RUN_TIMEOUT}s + the storage-image copy; the original storage/storage.img is not touched).`)
    const neg = await shell('verify-negative-iteration', 'Verify', inBash(
      `WD=${shq(workdir)}\n` +
      `N=${NEG_RUN}\n` +
      `bash "${PLUGIN}/scripts/env/python.sh" verify/make_negative_image.py "$WD" > "$WD/.negative_image.json"; MK=$?\n` +
      `cat "$WD/.negative_image.json"; rm -f "$WD/.negative_image.json"\n` +
      `if [ $MK -ne 0 ]; then echo "negative_iteration=skipped make_negative_image.py exit=$MK"; exit 0; fi\n` +
      `# run_emulator.sh overwrites these at the workspace root: put them back afterwards, so the\n` +
      `# damaged-storage run never reads as the last real iteration.\n` +
      `for f in execution_state.json execution_state.prev.json input_summary.json; do\n` +
      `  [ -f "$WD/$f" ] && cp "$WD/$f" "$WD/$f.pre_negative"\n` +
      `done\n` +
      `STORAGE_IMAGE="$WD/storage/storage_negative.img" TIMEOUT=${RUN_TIMEOUT} TIMEOUT_PROBE=0 \\\n` +
      `  bash "${PLUGIN}/scripts/run/run_emulator.sh" "$WD" ${machine} ${shq(bootloader_path)} help $N ` +
      `${shq(activeSurface)} ${shq(milestonesArg)} >/dev/null 2>"$WD/logs/qemu_negative.stderr.txt"; RC=$?\n` +
      `# The guest console of that iteration: the UART plus the kernel log, as everywhere else.\n` +
      `# Saved as avb_negative.txt and NOT as console_$N.txt - the verifier would take that for\n` +
      `# the latest iteration.\n` +
      `# kernel_N.log holds "<kernel_seconds> <text>" lines and only the text is the guest's: the\n` +
      `# intact iteration is judged with that prefix taken off (check_provenance.read_guest_console), so it\n` +
      `# comes off here too. Left on, one and the same line is a different shape in the two runs and\n` +
      `# every failure line the intact run printed as well reads as NEW - a corrupted image the\n` +
      `# firmware never rejected would be reported as rejected. (The sed is that function's _KLINE.)\n` +
      `# A UART console with no final newline would otherwise swallow the first kernel line.\n` +
      `{ cat "$WD/logs/console_$N.txt" 2>/dev/null\n` +
      `  [ -n "$(tail -c 1 "$WD/logs/console_$N.txt" 2>/dev/null)" ] && echo\n` +
      `  LC_ALL=C sed -E 's/^[[:space:]]*[0-9]+(\\.[0-9]+)?[[:space:]]//' "$WD/logs/kernel_$N.log" 2>/dev/null; } ` +
      `> "$WD/logs/avb_negative.txt"\n` +
      `for f in execution_state.json execution_state.prev.json input_summary.json; do\n` +
      `  if [ -f "$WD/$f.pre_negative" ]; then mv "$WD/$f.pre_negative" "$WD/$f"; else rm -f "$WD/$f"; fi\n` +
      `done\n` +
      `rm -f "$WD"/logs/*_$N.*\n` +
      `rm -f "\${TRACE_DIR:-$HOME/.bootweaver/traces}/run_$N.log"; rm -rf "\${TRACE_DIR:-$HOME/.bootweaver/traces}/memory_log_$N"\n` +
      `echo "negative_iteration=done exit=$RC console_bytes=$(wc -c < "$WD/logs/avb_negative.txt" | tr -d ' ')"\n` +
      `# Report performed=true for negative_iteration=done, run_exit and console_bytes from that\n` +
      `# line, and skipped_reason for negative_iteration=skipped.`),
      { type: 'object',
        properties: {
          performed: { type: 'boolean' }, run_exit: { type: ['integer', 'null'] },
          console_bytes: { type: ['integer', 'null'] }, skipped_reason: { type: ['string', 'null'] },
        },
        required: ['performed'] })
    negative = neg?.performed === true && Number(neg?.console_bytes ?? 0) > 0
      ? { performed: true, run_exit: neg.run_exit ?? null, console_bytes: neg.console_bytes }
      : { performed: false,
          reason: neg?.performed === true
            ? 'the iteration on the corrupted storage image produced no console (it did not get to verification)'
            : (neg?.skipped_reason || 'could not build the corrupted image') }
    if (negative.performed) {
      stage1 = await shell('verify-stage1-final', 'Verify', verifyCommand(vIteration, vTrace), VERIFY_SCHEMA) ?? stage1
    }
  }
  if (!negative.performed) {
    log(`[bootweaver] verify: negative test not run - ${negative.reason}. firmware verification not proven ` +
        `(this does not mean it passed).`)
  }
  await shell('verify-negative-record', 'Verify',
    `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" decision ${shq('negative test')} ` +
    `${shq(negative.performed ? `run (iteration number ${NEG_RUN}, console ${negative.console_bytes} bytes)` : 'not run')} ` +
    `${shq(negative.performed
            ? `after verification, one bit of a storage-image copy was corrupted and the run repeated - cost: 1 iteration + storage-image copy + verify.py re-measurement`
            : negative.reason)} || true`,
    OK_SCHEMA)

  const hashEngineMeasured = hashEngineSummary(stage1?.verify_bypass)
  const verifier = await agent(verifierPrompt({ negative, stage1, prep, vIteration, vTrace, hashEngineMeasured }),
  { agentType: 'verifier', schema: VERIFIER_SCHEMA, label: 'verify', phase: 'Verify' })
  const passes = verifier?.final_passes ?? 0
  const verdict = verifier?.final_verdict ?? 'UNVERIFIED'
  const bypassCount = Math.max(Number(stage1?.verify_bypass?.count ?? 0),
                               Number(verifier?.verify_bypass?.count ?? 0))
  const unproven = verifier?.verify_bypass?.unproven ?? stage1?.verify_bypass?.unproven ?? !negative.performed
  const finalStates = milestoneStates(goals, observedMilestones, bypassCount)
  const goalLabel = goalLabelFor(target, goals, bypassCount)
  log(`[bootweaver] verify: script ${verifier?.script_passes ?? stage1?.checks_passed ?? '?'}/${PROVENANCE_CHECKS} → ` +
      `final ${passes}/${PROVENANCE_CHECKS} (${verdict}) · ${bypassText(bypassCount)}` +
      (unproven ? ' · negative test not run - firmware verification not proven' : ''))
  if (bypassCount > 0) {
    log(`[bootweaver] verify: ${stage1?.verdict_label ?? `${verdict} · ${bypassText(bypassCount)} · verify_ok: reached_bypassed`}`)
  }
  const hashEngine = hashEngineMeasured ?? hashEngineSummary(verifier?.verify_bypass)
  if (hashEngine) log(`[bootweaver] verify: ${hashEngineText(hashEngine)}`)
  const windowsLine = addressWindowsText(stage1?.address_windows)
  if (windowsLine) log(`[bootweaver] verify: ${windowsLine}`)
  log(`[bootweaver] verify: goal reported: ${goalLabel}` +
      (finalStates.verify_ok === 'reached_bypassed'
        ? ' - verify_ok was reached with verification bypassed (reached_bypassed)' : ''))
  await writeResult({
    goal: target, goals, reached_milestones: reachedGoals(), milestone_states: finalStates, stop_reason: null,
    verdict, verdict_label: stage1?.verdict_label ?? null, verification_bypasses: bypassCount, unproven,
    early_kernel_basis: earlyKernelBasis, evidence_iteration: vIteration, iterations_run: iteration,
    negative_test: negative, goal_label: goalLabel,
  })
  return { verifier, verdict, passes, bypassCount, unproven, finalStates, goalLabel, hashEngine, negative, NEG_RUN }
}

// ---- phase 5: export artifact ----
async function exportArtifact(v) {
  phase('Export')
  const { verifier, verdict, passes, bypassCount, unproven, finalStates, goalLabel, hashEngine, negative } = v
  const analysis = await shell('analyze-run', 'Export',
    `bash "${PLUGIN}/scripts/env/python.sh" records/report_cost.py "${workdir}"\n` +
    `# Writes ${workdir}/COST.md (for people) and analysis.json (numbers).\n` +
    `# Report the JSON it prints.`,
    {
      type: 'object',
      properties: {
        iterations: { type: 'integer' },
        series: { type: 'integer' },
        total_seconds: { type: 'integer' },
        total_tokens: { type: 'integer' },
        stall_stretches: { type: 'integer' },
        findings: { type: 'integer' },
      },
    })
  log(`[bootweaver] analyze: ${analysis?.iterations ?? '?'} iterations · ${analysis?.stall_stretches ?? '?'} stall stretches · ` +
      `${analysis?.findings ?? '?'} cause findings → ${workdir}/COST.md`)
  await agent(exportPrompt(v, analysis), { label: 'export', phase: 'Export' })
  await shell('session-close', 'Export',
    `bash "${PLUGIN}/scripts/records/journal.sh" "${workdir}" session-end ` +
    `${shq('/bootweaver:start')} ` +
    `${shq(`${verdict} (${passes}/${PROVENANCE_CHECKS}) · ${goalLabel} · ${bypassText(bypassCount)} · ` +
           `reached ${goals.filter(g => observedMilestones.has(g)).length}/${goals.length} · iteration ${iteration}`)} || true`,
    OK_SCHEMA)

  return {
    success: verdict === 'VERIFIED',
    verdict,
    passes,
    target, goal_label: goalLabel, goals, stages: stagesNow,
    reached_milestones: reachedGoals(),
    passed_over: goals.filter(g => passedOverMilestones.has(g)),
    milestone_states: finalStates,
    autoboot: autobootState,
    early_kernel_basis: earlyKernelBasis,
    verify_bypass: { count: bypassCount, unproven, hash_engine: hashEngine },
    milestone_token_problems: tokenProblems,
    negative_test: negative,
    iterations_run: iteration, iterations_this_invocation: iteration - iterationBase, iteration_start: iterationBase + 1,
    iterations_detail: iterationLog,
    failed_items: verifier?.failed_items ?? [],
    override: verifier?.override ?? null,
    next_recommendation: verifier?.next_iteration_recommendation ?? null,
    reproduce_dir: `${workdir}/artifact/`,
    result_file: `${workdir}/RESULT.md`,
    records: {
      metrics: `${workdir}/metrics.jsonl`,
      iterations: `${workdir}/iterations.jsonl`,
      blockers: `${workdir}/blockers.jsonl`,
    },
    note: verdict === 'VERIFIED'
      ? (bypassCount > 0
          ? `provenance checks passed, but with ${bypassText(bypassCount)} (verify_ok: reached_bypassed). ` +
            'Reach is judged separately by milestone.'
          : 'provenance checks passed. Reach is judged separately by milestone.') +
        (unproven ? ' The negative test did not run, so firmware verification not proven.' : '')
      : 'UNVERIFIED. The provenance checks failed; do not report it as verified or successful.',
  }
}

// ---- main ----
let stop = await analyzeFirmware()
if (stop) return stop
stop = await buildEmulator()
if (stop) return stop
stop = await repairLoop()
if (stop) return stop
return await exportArtifact(await verify())
