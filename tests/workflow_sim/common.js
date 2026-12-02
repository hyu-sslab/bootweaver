// common.js - what the scenario files in this folder share: the workflow compiled (with the mutation named by
// BOOTWEAVER_MUTATE applied), the scripted-agent responder, the execution-record builder and the small helpers.
// Not run by itself: the scenario files require it. tests/parts/workflow.sh runs them and lists the mutations
// with `node tests/workflow_sim/common.js <repo> --list-mutations flow|neutral`.
const path = require('path')
const { load, run, realSocProfile } = require('./harness.js')

const repo = process.argv[2]
const PJ = process.env.WORKFLOW_JS || path.join(repo, 'workflows', 'orchestration.js')
const MUT = process.env.BOOTWEAVER_MUTATE || ''
// Each mutation breaks one behavior of the workflow; the scenarios must notice.
const MUTATIONS = {
  'agent-type-without-namespace': [['const pluginAgent = name => `bootweaver:${name}`', 'const pluginAgent = name => name']],
  'missing-run-record-not-stopped': [['  if (obs == null) {\n    log(`[bootweaver] repair: iteration ${iteration}: ★ BLOCKED_ENV', '  if (false) {\n    log(`[bootweaver] repair: iteration ${iteration}: ★ BLOCKED_ENV']],
  'classifier-without-soc-profile': [["familyContext() +\n    channelStateText() +\n    channelsText(obs, iteration) +\n    (obs?.run_fault === true", "channelStateText() +\n    channelsText(obs, iteration) +\n    (obs?.run_fault === true"]],
  'reached-goals-overreports': [["function reachedGoals() {\n  return goals.filter(g => observedMilestones.has(g))", "function reachedGoals() {\n  return goals.slice(0, goalIndex)"]],
  'surface-none-is-a-static-blocker': [["if (prior?.arch_supported === false) blockers.push(archBlocker())", "if (prior?.arch_supported === false) blockers.push(archBlocker())\nif (String(prior?.bl_surface ?? '').toLowerCase() === 'none') blockers.push(['BLOCKED_NO_INPUT_PATH', 'x'])"]],
  'arm32-alone-blocks': [["if (prior?.arch_supported === false) blockers.push(archBlocker())", "if (prior?.arch_supported === false || arch === 'arm32') blockers.push(archBlocker())"]],
  'negative-console-saved-as-a-iteration': [['> "$WD/logs/avb_negative.txt"', '> "$WD/logs/console_$N.txt"']],
  'script-bypass-count-ignored': [["Math.max(Number(stage1?.verify_bypass?.count ?? 0),", "Math.max(0 * Number(stage1?.verify_bypass?.count ?? 0),"]],
  'unprovable-tree-is-built-on': [["if (!treeReset || treeReset.exit_code !== 0) {", "if (false) {"]],
  'host-lines-read-as-bootloader': [src => { const i = src.indexOf('function derivePlanCmd'); const t = "guestLinesCmd('$CON', '$GUEST')"; const j = src.indexOf(t, i); return j < 0 ? src : src.slice(0, j) + "'cp \"$CON\" \"$GUEST\"; GRC=0\\n'" + src.slice(j + t.length) }],
  'kernel-metrics-always-recorded': [["...(state?.kernel_uniq != null\n      ? [`state_kernel_last", "...(true\n      ? [`state_kernel_last"]],
  'negative-test-before-a-passing-stage-1': [["if (NEGATIVE_TEST && target !== 'bootloader' && stage1?.verdict === 'VERIFIED') {", "if (NEGATIVE_TEST && target !== 'bootloader' && true) {"]],
  'verify-trace-not-passed': [['if [ -n "$TRACE" ]; then set -- "$@" --trace "$TRACE"; fi', ':']],
  'uart-alive-reads-as-banner-observed': [["  if (ev.via === 'banner') return 'observed'\n  return 'unverified'", "  return 'observed'"]],
  'stop-reports-no-verification-bypass': [['milestone_states: milestoneStates(goals, observedMilestones, stopBypass.count ?? 0)', 'milestone_states: milestoneStates(goals, observedMilestones, 0)']],
  'iteration-cap-reports-no-verification-bypass': [['milestone_states: milestoneStates(goals, observedMilestones, capBypass.count ?? 0)', 'milestone_states: milestoneStates(goals, observedMilestones, 0)']],
  'guest-filter-reads-console-as-text': [['LC_ALL=C grep -a -v -E', 'grep -v -E']],
  'negative-console-keeps-kernel-timestamps': [src => src.replace(/LC_ALL=C sed -E '[^']*' "\$WD\/logs\/kernel_\$N\.log"/, 'cat "$WD/logs/kernel_$N.log"')],
  'token-names-never-checked': [["  if (stageMilestoneEntries.length) {\n", "  if (false) {\n"]],
  'family-lines-relative': [["socBootHangs.map(abs).join(', ')", "socBootHangs.join(', ')"]],
  'detected-arch-ignored': [["if (exitOk && ARCHES.includes(found)) {", "if (false) {"]],
  'unknown-arch-never-blocks': [["if (why) blockers.push(archBlocker(why))", "if (false) blockers.push(archBlocker(why))"]],
  'explicit-arch-derived-anyway': [["const archGiven = ARCHES.includes(archInput)", "const archGiven = false"]],
  'kernel-assets-never-staged': [["  if (target !== 'bootloader') {\n    assetStaging = await shell(", "  if (false) {\n    assetStaging = await shell("]],
  'staging-exit-4-reads-as-failure': [['4) STATE="partial";;', '4) STATE="failed";;']],
  'iteration-restarts-at-one': [["  iteration = iterationBase\n", "  iteration = 0\n"]],
  'iteration-cap-counts-the-absolute-number': [["iteration - iterationBase < ITERATION_CAP) {", "iteration < ITERATION_CAP) {"]],
  'iteration-base-ignores-the-logs': [['if [ -d "$WD/logs" ]; then', 'if false; then']],
  'iteration-base-counts-the-negative-range': [['LIM=${NEGATIVE_RUN_BASE}', 'LIM=99999']],
  'ko-without-an-emitter': [["if (target !== 'bootloader' && String(prior?.storage_driver?.form ?? '').toLowerCase() === 'absent') {", "if (false) {"]],
  'hash-engine-unbacked-not-reported': [["  if (!needed.length && !unbacked.length) return null\n", "  return null\n"]],
  'arch-probe-never-run': [["if (archUnresolved) {\n    const probeRaw = await shell('arch-probe'", "if (false) {\n    const probeRaw = await shell('arch-probe'"]],
  'arm64-exit-zero-is-a-signature': [["    : r64.stubs > 0 ? 'found' : 'none'", "    : 'found'"]],
  'probe-stub-count-never-read': [['END { if (seen) print n + 0; else print "-" }', 'END { print 0 }']],
  'probe-failure-reads-as-no-signature': [["  if (s32 === 'failed' || s64 === 'failed') return { outcome: 'unconfirmable', arch: null, say, states }\n", ""]],
  'both-signatures-pick-a-reading': [["  if (s32 === 'found' && s64 === 'found') return { outcome: 'both', arch: null, say, states }\n", ""]],
  'probe-always-answers-arm64': [["return { outcome: 'one', arch: s32 === 'found' ? 'arm32' : 'arm64', say, states }", "return { outcome: 'one', arch: 'arm64', say, states }"]],
  'absent-without-evidence-stops': [['if (ev && /\\d/.test(ev)) {', 'if (true) {']],
  'build-storage-image-without-family': [["${storageFlag} --family ${familyFlag()}\\n`", "${storageFlag}\\n`"]],
  'family-flag-passes-any-family': [["return SCRIPT_FAMILIES.includes(f) ? f : 'generic'", "return f || 'generic'"]],
  'disassemble-null-blocks': [["if (prior?.carve_is_full === false && !blockers.length) {", "if (prior && prior.carve_is_full !== true && !blockers.length) {"]],
  'storage-template-for-emmc': [["const offerStorageHci = storageKind === 'ufs' ||", 'const offerStorageHci = true ||']],
  'check-bypassed-for-one-fixer': [['`bash "${PLUGIN}/scripts/repair/check_repair.sh" "${workdir}" verify; CHECK_RC=$?\\n` +', '(c.fixer === \'boot-flow-fixer\' ? `CHECK_RC=0\\n` : `bash "${PLUGIN}/scripts/repair/check_repair.sh" "${workdir}" verify; CHECK_RC=$?\\n`) +']],
  'check-limits-loosened-for-one-fixer': [['`bash "${PLUGIN}/scripts/repair/check_repair.sh" "${workdir}" verify; CHECK_RC=$?\\n` +', '`${c.fixer === \'machine-file-fixer\' ? \'MAX_FILES=99 MAX_HUNKS=99 \' : \'\'}bash "${PLUGIN}/scripts/repair/check_repair.sh" "${workdir}" verify; CHECK_RC=$?\\n` +']],
  'all-declined-skips-reanalysis': [["    if (!ctx.escalated) {\n      await escalateInIteration(ctx, '-declined',", "    if (false) {\n      await escalateInIteration(ctx, '-declined',"]],
  'all-declined-not-recorded-dry': [["'stall', ctx.analystNewFacts, true, declineReasons", "'stall', ctx.analystNewFacts, false, declineReasons"]],
  'all-declined-stops-the-run': [["    ctx.fixer = 'none (all declined)'; ctx.result = 'no change'\n    return 'continue'", "    stopped = true; stopReason = 'EXHAUSTED'\n    return 'break'"]],
  'candidates-capped-at-two': [['for (const candidate of candidates) {', 'for (const candidate of candidates.slice(0, 2)) {']],
  'rejected-change-not-rolled-back': [['`if [ $CHECK_RC -ne 0 ]; then bash "${PLUGIN}/scripts/repair/check_repair.sh" "${workdir}" restore; fi\\n` +', '`:\\n` +']],
  'rejected-change-recorded-as-applied': [["'reverted', c.newFacts, false, c.rationale", "'applied', c.newFacts, false, c.rationale"]],
  'fixer-rules-missing-in-fixer-prompt': [["    FIXER_RULES\n  )\n}", "    ''\n  )\n}"]],
  'declined-questions-dropped': [["  if (!why) return\n  openQuestions.push", "  return\n  openQuestions.push"]],
  'declined-questions-never-cleared': [['const lines = openQuestions.splice(0).map(', 'const lines = openQuestions.slice(0).map(']],
  'escalation-never-takes-the-questions': [['  focus = escalationFocus(focus)\n', '']],
}
// Mutations guarded by scenarios_neutral.js; every other one is guarded by scenarios_flow.js and scenarios_guide.js.
const NEUTRAL_MUTATIONS = ['build-storage-image-without-family', 'family-flag-passes-any-family', 'disassemble-null-blocks', 'storage-template-for-emmc', 'check-bypassed-for-one-fixer', 'check-limits-loosened-for-one-fixer', 'rejected-change-not-rolled-back', 'rejected-change-recorded-as-applied', 'all-declined-skips-reanalysis', 'all-declined-not-recorded-dry', 'all-declined-stops-the-run', 'candidates-capped-at-two', 'fixer-rules-missing-in-fixer-prompt', 'declined-questions-dropped', 'declined-questions-never-cleared', 'escalation-never-takes-the-questions']
const fn = load(PJ, MUTATIONS[MUT] || null)
if (MUT && !MUTATIONS[MUT]) { console.log('FAIL unknown mutation ' + MUT); process.exit(0) }
const out = []
const check = (what, ok, detail) => out.push((ok ? 'PASS ' : 'FAIL ') + what + (ok ? '' : ' :: ' + String(detail ?? '').replace(/\s*\n\s*/g, ' / ').slice(0, 300)))
const has = (s, t) => typeof s === 'string' && s.includes(t)


const fs = require('fs')
const os = require('os')
const { spawnSync } = require('child_process')
const TMPROOT = process.env.BOOTWEAVER_TEST_TMP || os.tmpdir()
const tmpdirs = []
const mktmp = name => { const d = fs.mkdtempSync(path.join(TMPROOT, name + '.')); tmpdirs.push(d); return d }
const W = (f, t) => { fs.mkdirSync(path.dirname(f), { recursive: true }); fs.writeFileSync(f, t) }
/* the command a shell() call asked an agent to run: the ```bash block of its prompt */
const cmdOf = call => { const a = call.prompt.indexOf('```bash\n') + 8, b = call.prompt.lastIndexOf('\n```'); return call.prompt.slice(a, b) }
const sh = (cmd, cwd, env) => spawnSync('bash', ['-c', cmd], { cwd, encoding: 'utf8', env: Object.assign({}, process.env, env || {}) })
/* every shell command the workflow emitted must at least parse as bash - and so must the
 * script inside each heredoc the command wraps */
function bashSyntax(call) {
  const cmd = cmdOf(call)
  const errs = []
  let r = spawnSync('bash', ['-n'], { input: cmd, encoding: 'utf8' })
  if (r.status !== 0) errs.push(r.stderr)
  const m = /<<'BW_SH'[^\n]*\n([\s\S]*)\nBW_SH/.exec(cmd)
  if (m) { r = spawnSync('bash', ['-n'], { input: m[1], encoding: 'utf8' }); if (r.status !== 0) errs.push(r.stderr) }
  return errs.join('\n')
}
/* a plugin tree with the REAL python.sh / platform.sh and stand-in scripts, so a command the
 * workflow emitted can be executed for real without a QEMU */
const SCRIPT_DIRS = Object.fromEntries(['env', 'analysis', 'build', 'run', 'repair', 'verify', 'records']
  .flatMap(sub => fs.readdirSync(path.join(repo, 'scripts', sub)).map(f => [f, sub])))
const scriptPath = (root, name) => path.join(root, 'scripts', SCRIPT_DIRS[name] || '', name)
function fakePlugin(extra) {
  const d = mktmp('plug')
  fs.mkdirSync(path.join(d, '.claude-plugin'), { recursive: true })
  for (const f of ['python.sh', 'platform.sh']) {
    fs.mkdirSync(path.dirname(scriptPath(d, f)), { recursive: true })
    fs.copyFileSync(scriptPath(repo, f), scriptPath(d, f))
  }
  W(path.join(d, '.claude-plugin', 'plugin.json'), '{\n  "name": "x",\n  "version": "9.9.9"\n}\n')
  for (const [f, t] of Object.entries(extra || {})) { W(scriptPath(d, f), t); fs.chmodSync(scriptPath(d, f), 0o755) }
  return d
}

const SOC_PROFILE = realSocProfile(repo, 'mediatek')
// the workflow hands agents ABSOLUTE paths (the plugin root joined with soc_profile.py's relative ones);
// BASE_ARGS names '/plug' as the plugin root
const plugAbs = p => '/plug/' + p
const FAM_LINE = 'SoC boot hangs: ' + (SOC_PROFILE.boot_hangs || []).map(plugAbs).join(', ')
const RB_LINE = 'Runbook: ' + (SOC_PROFILE.runbook ? plugAbs(SOC_PROFILE.runbook) : '(none)')
const COMMON = ['rules/boot_hangs.md', 'rules/boot_hangs_storage.md', 'rules/kernel_checks.md']
const OK = { ok: true }
function mkObs(o = {}) {
  return Object.assign({
    run_ok: true, run_fault: false, milestone: 'none', milestones_reached: [], injected: false,
    exceptions: 0, console_bytes: 500, console_uniq: 10, origin_type: 'none', origin_esr: 'none',
    origin_far: 'none', origin_elr: 'none', origin_block: '', timeout_bound: false,
    input_starved: false, rx_reported: false, rx_served: null, rx_polls: null,
    storage_partition_table: 'unknown', console: '/c', summary: '/s', trace: '/trace/run.log',
    stop: false, stop_reason: null, stall_count: 0, escalate_to_analyst: false,
    suspect_prior_bypass: false, best_milestone: null, best_progress: {}, tried_changes: [],
    futile_changes: 0, needs_layer_review: false, channels: { uart_bytes: 500, kernel_lines: 0, host_lines: 0 },
    early_kernel_evidence: null, guest_reset_signal: false, kernel_uniq: null, kernel_last_time: null,
  }, o)
}
const MT_STAGES = [
  { name: 'preloader', arch: 'aarch32', origin: 'container', state: 'exec', entry_pc: '0x201004', confidence: 'cross_checked' },
  { name: 'bl31', arch: 'aarch64', origin: 'handoff', state: 'exec', entry_pc: '0x48c03000', confidence: 'observed' },
  { name: 'lk', arch: 'aarch32', origin: 'storage', state: 'exec', entry_pc: '0x48200000', confidence: 'cross_checked' },
]
const A64_STAGE = { name: 'preloader', arch: 'aarch64', origin: 'container', state: 'exec', entry_pc: '0x100', confidence: 'derived' }
const MT_PRIOR = { new_facts_count: 3, undetermined_count: 0, carve_is_full: true, assets_ok: true,
  arch_supported: true, bl_surface: 'none', stages: MT_STAGES }

function responder(cfg) {
  const family = cfg.family ?? 'mediatek'
  return async (call) => {
    const L = call.label
    let m
    if (cfg.override) { const r = await cfg.override(call); if (r !== undefined) return r }
    if (L === 'check-version') return { ok: true, state: 'ok' }
    if (L === 'check-env') return { ok: true, os: 'darwin' }
    if (L === 'soc-profile') return ('socProfile' in cfg) ? cfg.socProfile : realSocProfile(repo, family)
    // P2: boot_stages.py --detect-arch; P3: extract_boot_assets.sh staging; P4: where a resumed workspace left off
    if (L === 'detect-arch') return ('detect' in cfg) ? cfg.detect : { arch: 'arm32', entry_signature: 'gfh', basis: ['synthetic basis line'], confidence: 'derived', exit_code: 0 }
    // the two-reading stage map of an unknown container: by default the signature is under arm64 only (the old "arm64 provisional" shape)
    if (L === 'arch-probe') return ('probe' in cfg) ? cfg.probe : { arm32_exit: 3, arm32_entry_stubs: 0, arm64_exit: 0, arm64_entry_stubs: 1 }
    if (L === 'stage-assets') return ('assets' in cfg) ? cfg.assets : { staging: 'staged', exit_code: 0, image: true, dtb: true, initrd: true, super: false, super_source: 'none' }
    if (L === 'iteration-base') return ('iterationBase' in cfg) ? (typeof cfg.iterationBase === 'function' ? cfg.iterationBase() : cfg.iterationBase) : { last_iteration: 0, iterations_jsonl: 0, logs: 0 }
    if (L === 'analyze') return cfg.prior ?? MT_PRIOR
    if (L === 'milestone-token-check' || L === 'milestone-token-recheck') return (typeof cfg.tokens === 'function' ? cfg.tokens(L) : cfg.tokens) ?? { tokens_file: 'present', unknown_milestones: [], first_milestone_token: true }
    if (L === 'stop-bypass-count') return cfg.stopBypass ?? { f_rows: 0, ledger: 'present' }
    if (L === 'qemu-tree-reset') return cfg.tree ?? { exit_code: 0, noop: true, restored: [], removed: [] }
    if (L === 'core-patch') return cfg.core ?? { exit_code: 0, output: 'ok' }
    if (L === 'detect-storage') return cfg.storage0 ?? { hci_kind: 'unknown', basis: 'none', confidence: 'none', reason: 'x', evidence: [], notes: [] }
    if ((m = /^detect-storage-(\d+)$/.exec(L))) return cfg.storageLog ? cfg.storageLog(Number(m[1])) : { hci_kind: 'unknown', basis: 'none', confidence: 'none' }
    if (L === 'build') return cfg.build ?? { build_ok: true, build_warnings: [] }
    if (/^rebuild-/.test(L)) return cfg.rebuild ?? { build_ok: true, build_warnings: [] }
    if ((m = /^run-(\d+)(-retry)?$/.exec(L))) return cfg.obs(Number(m[1]), Boolean(m[2]))
    if (/^derived-peek-/.test(L)) return { total: 0, new: 0, hangs: [] }
    if (/^derived-\d+/.test(L)) return { total: 1, new: cfg.newRows ?? 1, hangs: [] }
    if (L.startsWith('supervisor-')) return (cfg.supervisor && cfg.supervisor(Number(L.split('-')[1]))) ?? { route: 'fault-classifier' }
    if (L.startsWith('classify-')) return (cfg.classify && cfg.classify(Number(L.split('-')[1]))) ?? { category: 'unknown', fixer_ranking: [{ fixer: 'boot-flow-fixer', rank: 1 }] }
    if (/^escalate-/.test(L)) return { new_facts_count: 0 }
    if ((m = /^memory-log-plan-(\d+)$/.exec(L))) return typeof cfg.plan === 'function' ? cfg.plan(Number(m[1])) : (cfg.plan ?? { present: false, derived: false, plan: null, reason: 'no ring named' })
    if (/^(machine-file|boot-flow|early-kernel)-fixer-\d+$/.test(L)) return cfg.fixer ?? { fixer: call.agentType, change: { description: 'd' }, change_key: 'k' + call.n, rationale: 'r', one_line_progress: 'p' }
    if (/^apply-/.test(L)) return { check_pass: true, sync_ok: true, build_ok: true }
    if (L === 'verify-prep') return { ok: true }
    if (L === 'verify-stage1') return cfg.stage1 ?? { verdict: 'VERIFIED', verdict_label: 'VERIFIED (provenance checks passed)', checks_passed: 3, checks_total: 3, verify_bypass: { count: 0, status: 'none', unproven: true } }
    if (L === 'verify-negative-iteration') return cfg.neg ?? { performed: true, run_exit: 124, console_bytes: 321 }
    if (L === 'verify-stage1-final') return cfg.stage1final ?? cfg.stage1 ?? { verdict: 'VERIFIED', checks_passed: 3, checks_total: 3, verify_bypass: { count: 0, unproven: false } }
    if (L === 'verify') return cfg.verifier ?? { script_passes: 3, final_passes: 3, final_verdict: 'VERIFIED', verify_bypass: null }
    if (L === 'analyze-run') return { iterations: 4, stall_stretches: 0, findings: 0 }
    return OK
  }
}

const BASE_ARGS = { workdir: '/wd', model: 'SM-X', bootloader_path: '/storage/pre.img', target: 'early-kernel',
  soc_family: 'mediatek', arch: 'arm32', plugin_dir: '/plug', runtime_iteration_cap: 12 }
const prompts = (r, pred) => r.calls.filter(pred)
const delegated = r => r.calls.filter(c => !c.isShell)
const byLabel = (r, re) => r.calls.filter(c => re.test(c.label))

async function block(name, f) {
  try { await f() } catch (e) { check(name + ': the scenario ran to its end', false, e && e.stack) }
}


// Writes what the scenarios found (one PASS|FAIL line each) after removing the temporary folders they made.
function finish() {
  tmpdirs.forEach(d => fs.rmSync(d, { recursive: true, force: true }))
  console.log(out.join('\n'))
}

if (require.main === module && process.argv[3] === '--list-mutations') {
  const neutral = process.argv[4] === 'neutral'
  console.log(Object.keys(MUTATIONS).filter(k => NEUTRAL_MUTATIONS.includes(k) === neutral).join(' '))
  process.exit(0)
}

module.exports = {
  path, load, run, realSocProfile, repo, PJ, MUT, MUTATIONS, NEUTRAL_MUTATIONS,
  fn, out, check, has, fs, os, spawnSync, TMPROOT,
  tmpdirs, mktmp, W, cmdOf, sh, bashSyntax, fakePlugin, scriptPath, SOC_PROFILE,
  plugAbs, FAM_LINE, RB_LINE, COMMON, OK, mkObs, MT_STAGES, A64_STAGE,
  MT_PRIOR, responder, BASE_ARGS, prompts, delegated, byLabel, block,
  finish,
}
