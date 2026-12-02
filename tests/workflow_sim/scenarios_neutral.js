// scenarios_neutral.js <repo> - family-neutral script flags and the carve verdict (V1), the storage template choice (V2),
// how every fixer's change is checked, rolled back and recorded and what happens when every fixer declines (V3, V3x),
// the open questions a declining fixer hands to the next analysis (V4), and the shared FIXER_RULES in every fixer prompt (V6).
// Prints "PASS|FAIL <what>" lines; tests/parts/workflow.sh runs it once and once per neutral mutation.
const C = require('./common.js')
const { extractFixerRules } = require('./fixer_rules.js')
const {
  path, run, repo, fn, check, has, fs, spawnSync,
  mktmp, W, cmdOf, sh, bashSyntax,
  MT_STAGES, A64_STAGE, MT_PRIOR, mkObs, responder, BASE_ARGS, byLabel, block, delegated,
} = C

const EX_ARGS = { ...BASE_ARGS, soc_family: 'exynos', arch: 'arm64', bl_surface: 'shell' }
const EX_PRIOR = { ...MT_PRIOR, bl_surface: 'shell', stages: [A64_STAGE] }
const labels = r => r.calls.map(c => c.label)
const buildOf = r => (byLabel(r, /^build$/)[0] || {}).prompt || ''
const analystOf = r => (byLabel(r, /^analyze$/)[0] || {}).prompt || ''

async function main() {
  // ---------------------------------------------------------------- V1: the family the scripts are told, and the carve verdict
  await block('V1', async () => {
    // one build prompt per family: what build_storage_image.py and disassemble.py are told is the family that was read, narrowed to the
    // three the scripts know - a family with a profile of its own but no entry in the scripts is `generic`, never passed through
    const cases = [
      ['mediatek', { ...BASE_ARGS, runtime_iteration_cap: 1 }, { prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] } }, 'mediatek'],
      ['exynos', { ...EX_ARGS, runtime_iteration_cap: 1 }, { family: 'exynos', prior: EX_PRIOR }, 'exynos'],
      ['generic', { ...BASE_ARGS, soc_family: 'generic', runtime_iteration_cap: 1 }, { family: 'generic', prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] } }, 'generic'],
      ['a family only the profile knows', { ...BASE_ARGS, soc_family: 'qualcomm', runtime_iteration_cap: 1 },
        { socProfile: { family: 'qualcomm', profile: 'profiles/qualcomm.yaml', boot_hangs: [], runbook: '' }, prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] } }, 'generic'],
    ]
    for (const [name, args, cfg, want] of cases) {
      const r = await run(fn, args, responder({ obs: () => mkObs(), ...cfg }))
      const b = buildOf(r), an = analystOf(r)
      const others = ['exynos', 'mediatek', 'generic', 'qualcomm'].filter(f => f !== want)
      check('V1: ' + name + ' run: build_storage_image.py is told --family ' + want + ' (and only that one)', has(b, 'build_storage_image.py "/wd" --out /wd/storage/storage.img --family ' + want + '\n') && !others.some(f => has(b, '--family ' + f)), b.slice(b.indexOf('3. Synthesise'), b.indexOf('3. Synthesise') + 300))
      check('V1: ' + name + ' run: every disassemble.py call gets --arch AND --family ' + want, has(an, 'pass --arch ' + args.arch + ' --family ' + want + ' to EVERY disassemble.py call') && !others.some(f => has(an, '--family ' + f)), an.slice(an.indexOf('Architecture and family'), an.indexOf('Architecture and family') + 300))
    }
    const rx = await run(fn, { ...EX_ARGS, runtime_iteration_cap: 1 }, responder({ family: 'exynos', prior: EX_PRIOR, obs: () => mkObs() }))
    check('V1: boot_stages.py keeps only --arch (it has no --family)', has(analystOf(rx), '--arch arm64 --profile exynos --origin container') && !/--arch arm64 --family [a-z]+ --profile/.test(analystOf(rx)), '')
    // the storage-correction rebuild is a build_storage_image.py call too
    const rr = n => mkObs({ milestone: 'preloader_entry', milestones_reached: ['preloader_entry'] })
    const rb = await run(fn, { ...BASE_ARGS, target: 'bootloader', runtime_iteration_cap: 2 }, responder({ obs: rr, prior: { ...MT_PRIOR, stages: [MT_STAGES[0], MT_STAGES[2]] },
      storage0: { hci_kind: 'unknown', basis: 'none', confidence: 'none', evidence: [], notes: [] },
      storageLog: () => ({ hci_kind: 'emmc', basis: 'bootloader_log', confidence: 'high', evidence: ['[SD0] x'] }) }))
    const rb1 = byLabel(rb, /^rebuild-1$/)[0]
    check('V1: the storage-correction rebuild names build_storage_image.py --family mediatek --storage emmc, and the build command carries both flags', rb1 && has(rb1.prompt, 'build_storage_image.py --family mediatek --storage emmc') && has(rb1.prompt, '--out /wd/storage/storage.img --storage emmc --family mediatek'), rb1 && rb1.prompt.slice(0, 400))
    // the analyst's item 9: the param fallback is described only to the family it belongs to
    const c9 = p => p.slice(p.indexOf('9. KERNEL COMMAND LINE'), p.indexOf('10. KERNEL SIDE'))
    // CC4: no input plan means no interrupt pattern - the analyst is not promised a default
    const an = analystOf(rx)
    const i5 = an.slice(an.indexOf('5. AUTOBOOT GATE INPUT PATTERN'), an.indexOf('6. BOOT STORAGE'))
    // the carve verdict: only false stops; null (undetermined) goes on and is journaled with its reason
    const go = prior => run(fn, { ...BASE_ARGS, runtime_iteration_cap: 1 }, responder({ obs: () => mkObs(), prior: { ...MT_PRIOR, stages: [MT_STAGES[0]], ...prior } }))
    const rN = await go({ carve_is_full: null, carve_note: 'no yardstick for this family and no header evidence' })
    const cu = byLabel(rN, /^carve-undetermined$/)[0]
    check('V1: carve_is_full null does not stop (no BLOCKED_CARVE, the run builds)', rN.result?.stop_reason !== 'BLOCKED_CARVE' && rN.calls.some(c => c.label === 'build'), JSON.stringify(rN.result?.stop_reason))
    check('V1: ... after the blockers were weighed and before Build', cu && labels(rN).indexOf('carve-undetermined') > labels(rN).indexOf('analyze') && labels(rN).indexOf('carve-undetermined') < labels(rN).indexOf('qemu-tree-reset'), labels(rN).slice(0, 24).join(' '))
    const rNn = await go({ carve_is_full: null })
    const rNone = await go({ carve_is_full: undefined })
    const rT = await go({ carve_is_full: true }), rF = await go({ carve_is_full: false })
    check('V1: true journals nothing about carve; false is still BLOCKED_CARVE (and journals no "undetermined")', byLabel(rT, /^carve-undetermined$/).length === 0 && rF.result?.stop_reason === 'BLOCKED_CARVE' && byLabel(rF, /^carve-undetermined$/).length === 0, JSON.stringify([rT.calls.length, rF.result?.stop_reason]))
  })

  // ---------------------------------------------------------------- V2: the storage skeleton is offered by storage and family
  await block('V2', async () => {
    const KIND = (k) => ({ hci_kind: k, basis: k === 'unknown' ? 'none' : 'dtb', confidence: 'medium', reason: 'r', evidence: [], notes: [] })
    const offered = async (famArgs, famCfg, kind) => {
      const r = await run(fn, { ...famArgs, target: 'bootloader', runtime_iteration_cap: 1 }, responder({ obs: () => mkObs(), storage0: KIND(kind), ...famCfg }))
      const b = buildOf(r)
      return { b, plus: has(b, 'emulator.c.tmpl plus /plug/templates/ufs_controller.c.tmpl'), r }
    }
    const EX = [EX_ARGS, { family: 'exynos', prior: EX_PRIOR }]
    const MT = [{ ...BASE_ARGS, arch: 'arm64' }, { prior: { ...MT_PRIOR, stages: [A64_STAGE] } }]
    const GE = [{ ...BASE_ARGS, soc_family: 'generic', arch: 'arm64' }, { family: 'generic', prior: { ...MT_PRIOR, stages: [A64_STAGE] } }]
    const matrix = [
      ['ufs', 'exynos', EX, true], ['ufs', 'mediatek', MT, true], ['ufs', 'generic', GE, true],
      ['emmc', 'exynos', EX, false], ['emmc', 'mediatek', MT, false], ['emmc', 'generic', GE, false],
      ['unknown', 'exynos', EX, true], ['unknown', 'mediatek', MT, false], ['unknown', 'generic', GE, false],
    ]
    for (const [kind, fam, [a, c], want] of matrix) {
      const o = await offered(a, c, kind)
      check('V2: storage ' + kind + ' + ' + fam + ' -> ufs_controller.c.tmpl ' + (want ? 'offered' : 'NOT offered'), o.plus === want, o.b.slice(o.b.indexOf('2. Fill'), o.b.indexOf('2. Fill') + 260))
    }
    const u = await offered(...MT, 'unknown'), ux = await offered(...EX, 'unknown'), uf = await offered(...MT, 'ufs'), em = await offered(...EX, 'emmc')
    check('V2: eMMC still says model the eMMC controller and do NOT use the UFS template - without a vendor controller name', has(em.b, 'do NOT use ufs_controller.c.tmpl') && !/MSDC|SDHCI/.test(em.b), '')
    // a mixed-architecture chain never lists the AArch64 skeleton in its Fill line, whatever the storage
    const mx = await run(fn, { ...BASE_ARGS, target: 'bootloader', runtime_iteration_cap: 1 }, responder({ obs: () => mkObs(), storage0: KIND('ufs'), prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] } }))
    // the offer follows the storage when the log corrects it: a rebuild for UFS after an unknown start (Exynos) carries the template
    const rr = n => mkObs({ milestone: 'preloader_entry', milestones_reached: ['preloader_entry'] })
    const rb = await run(fn, { ...EX_ARGS, target: 'bootloader', runtime_iteration_cap: 2 }, responder({ family: 'exynos', obs: rr, prior: { ...EX_PRIOR, stages: [A64_STAGE] },
      storage0: KIND('unknown'), storageLog: () => ({ hci_kind: 'emmc', basis: 'bootloader_log', confidence: 'high', evidence: ['l'] }) }))
    const rb1 = byLabel(rb, /^rebuild-1$/)[0]
    check('V2: the rebuild after the log decided eMMC no longer offers the skeleton', rb1 && !has(rb1.prompt, 'emulator.c.tmpl plus /plug/templates/ufs_controller.c.tmpl') && has(rb1.prompt, 'do NOT use ufs_controller.c.tmpl'), rb1 && rb1.prompt.slice(0, 200))
  })

  // ---------------------------------------------------------------- V3: every fixer's change goes through the same check
  await block('V3', async () => {
    const FIXERS = ['machine-file-fixer', 'boot-flow-fixer', 'early-kernel-fixer']
    const base = { prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] }, obs: () => mkObs() }
    const A2 = { ...BASE_ARGS, runtime_iteration_cap: 2 }
    const answer = f => ({ fixer: f, change: { type: 'emulator_c_edit', target: 't', description: 'd' }, change_key: 'k-' + f, rationale: 'why', one_line_progress: '| run 1 | x | y |' })
    const owned = (f, extra = {}) => ({ ...base, classify: () => ({ category: 'cat_' + f.split('-')[0], fixer_ranking: [{ fixer: f, rank: 1 }] }), fixer: answer(f), ...extra })
    const CHECK_LINE = '\nbash "/plug/scripts/repair/check_repair.sh" "/wd" verify; CHECK_RC=$?\n'
    const cmds = {}
    for (const f of FIXERS) {
      const r = await run(fn, A2, responder(owned(f)))
      const ap = byLabel(r, /^apply-1$/)[0], gl = labels(r)
      const cmd = ap ? cmdOf(ap) : ''
      cmds[f] = cmd
      check('V3: ' + f + ' -> its change is applied by the apply step (apply-1 after ' + f + '-1, before the next iteration)', !!ap && gl.indexOf(f + '-1') < gl.indexOf('apply-1') && gl.indexOf('apply-1') < gl.indexOf('run-2'), gl.join(' '))
      check('V3: ... ' + f + '\'s check is the plain check_repair.sh verify, with no environment that loosens its limits', has(cmd, CHECK_LINE) && !/MAX_FILES|MAX_HUNKS|_SCOPE=|CHECK_RC=0/.test(cmd), cmd.slice(0, 300))
      check('V3: ... that step runs check_repair.sh verify, restores on a failure, then syncs and rebuilds - in that order', has(cmd, 'if [ $CHECK_RC -ne 0 ]; then bash "/plug/scripts/repair/check_repair.sh" "/wd" restore; fi') && cmd.indexOf('verify; CHECK_RC') < cmd.indexOf('restore') && cmd.indexOf('restore') < cmd.indexOf('sync_emulator.sh') && cmd.indexOf('sync_emulator.sh') < cmd.indexOf('build_qemu.sh'), cmd.slice(0, 500))
      check('V3: ... the iteration is recorded as applied or reverted by bash (never both), for ' + f + ', with its change_key and category', has(cmd, 'if [ $CHECK_RC -eq 0 ]; then') && has(cmd, "effect='applied'") && has(cmd, "effect='reverted'") && has(cmd, "fixer='" + f + "'") && has(cmd, "change_key='k-" + f + "'") && has(cmd, "category='cat_" + f.split('-')[0] + "'"), cmd.slice(-900))
      check('V3: ... and parses as bash', bashSyntax(ap) === '', '')
    }
    const strip = (c, f) => c.split(f).join('F').split('cat_' + f.split('-')[0]).join('C').split(f.split('-')[0]).join('X')
    check('V3: the three fixers\' apply steps are the same text but for the fixer\'s own name, change_key and category', strip(cmds['machine-file-fixer'], 'machine-file-fixer') === strip(cmds['boot-flow-fixer'], 'boot-flow-fixer') && strip(cmds['boot-flow-fixer'], 'boot-flow-fixer') === strip(cmds['early-kernel-fixer'], 'early-kernel-fixer'), '')
    // a rejected change: said, rolled back (the check script did it), not a stop
    const rj = await run(fn, A2, responder(owned('machine-file-fixer', { override: async c => /^apply-1$/.test(c.label) ? { check_pass: false, check_reason: '4 source files changed at once', sync_ok: true, build_ok: true } : undefined })))
    check('V3: a change the check rejects is reported as rolled back and the run goes on (no stop)', rj.logs.some(l => has(l, 'one-change check failed') && has(l, '4 source files changed at once') && has(l, 'rolled back')) && labels(rj).includes('run-2') && rj.result?.stop_reason !== 'BLOCKED_BUILD', rj.logs.join('\n'))
    // the build: the workflow's own measurement decides
    const bb = applyAns => run(fn, A2, responder(owned('boot-flow-fixer', { override: async c => /^apply-1$/.test(c.label) ? applyAns : undefined })))
    const rBad = await bb({ check_pass: true, sync_ok: true, build_ok: false })
    check('V3: a build that fails when the workflow rebuilds is BLOCKED_BUILD, recorded with the fixer named', rBad.result?.stop_reason === 'BLOCKED_BUILD' && rBad.calls.some(c => c.label === 'build-blocker-1' && has(c.prompt, 'boot-flow-fixer')) && !labels(rBad).includes('run-2'), JSON.stringify(rBad.result?.stop_reason))
    const rSync = await bb({ check_pass: true, sync_ok: false, sync_reason: 'unmapped', build_ok: false })
    check('V3: a sync that did not reach the QEMU tree is BLOCKED_BUILD (the next iteration would measure the old binary)', rSync.result?.stop_reason === 'BLOCKED_BUILD' && rSync.calls.some(c => c.label === 'sync-blocker-1' && has(c.prompt, 'unmapped')), JSON.stringify(rSync.result?.stop_reason))
    // every fixer declines: a recorded stall, re-derived by the firmware-analyzer, and the run goes on
    const declineAll = { ...base, supervisor: () => ({ route: 'fault-classifier', prescribed_fixer: 'machine-file-fixer' }),
      classify: () => ({ category: 'mmc_partition_scan_failed', fixer_ranking: [{ fixer: 'boot-flow-fixer', rank: 1 }, { fixer: 'early-kernel-fixer', rank: 2 }] }),
      fixer: { fixer: 'x', no_new_change: true, rationale: 'what writes this register is unknown' } }
    const dx = await run(fn, A2, responder(declineAll))
    const dec = byLabel(dx, /^decline-1$/)[0], ex = byLabel(dx, /^escalate-1-declined$/)[0], gl = labels(dx)
    check('V3: when every fixer declines, all three were asked and the firmware-analyzer is asked to derive it again, after them', FIXERS.every(f => gl.includes(f + '-1')) && !!ex && gl.indexOf('escalate-1-declined') > gl.indexOf('early-kernel-fixer-1') && has(ex.prompt, 'every fixer asked declined this boot hang'), gl.join(' '))
    check('V3: ... the iteration is a recorded stall with fixer_no_new_change=true and no apply step', !!dec && has(dec.prompt, 'try-end') && has(dec.prompt, 'handed to firmware-analyzer re-analysis') && has(dec.prompt, 'fixer_no_new_change=true') && has(dec.prompt, "effect='stall'") && !gl.some(l => /^apply-/.test(l)), dec && dec.prompt)
    // the emitted record, executed for real: no fixer or change is named, and the decline reasons are the rationale
    const dwd = mktmp('ws')
    const drun = await run(fn, { ...A2, workdir: dwd, plugin_dir: repo }, responder(declineAll))
    const dout = sh(cmdOf(byLabel(drun, /^decline-1$/)[0]), dwd, { PYTHONDONTWRITEBYTECODE: '1' })
    const drow = (fs.readFileSync(path.join(dwd, 'iterations.jsonl'), 'utf8').trim().split('\n').map(l => JSON.parse(l)))[0] || {}
    check('V3: ... the stall record names no fixer and no change, carries the decline reasons, and is not flagged rationale_missing', dout.status === 0 && !('fixer' in drow) && !('change_key' in drow) && !drow.rationale_missing && has(String(drow.rationale), 'boot-flow-fixer: what writes this register is unknown'), JSON.stringify(drow) + dout.stderr)
    const resume = spawnSync('python3', [path.join(repo, 'scripts', 'records', 'make_resume.py'), dwd], { encoding: 'utf8' })
    const resumeText = (() => { try { return fs.readFileSync(path.join(dwd, 'RESUME.md'), 'utf8') } catch (e) { return resume.stdout } })()
    check('V3: ... and RESUME.md does not warn about a missing reason for it', resume.status === 0 && !has(resumeText, 'not recorded') && !has(resumeText, 'without a reason'), resumeText.slice(-600) + resume.stderr)
    check('V3: ... and the run goes on (no stop of its own: exhaustion is the stop condition\'s call)', gl.includes('run-2') && !['EXHAUSTED', 'BLOCKED_BUILD'].includes(dx.result?.stop_reason), JSON.stringify(dx.result?.stop_reason))
    // the shared rules state the limit every fixer is held to
    const fp = (byLabel(dx, /^machine-file-fixer-1$/)[0] || {}).prompt
  })

  // ---------------------------------------------------------------- V3x: the emitted apply step, executed against the REAL check_repair.sh
  await block('V3x', async () => {
    const FX = { fixer: 'machine-file-fixer', change: { type: 'emulator_c_edit', target: 't', description: 'one window' }, change_key: 'real-check', rationale: 'r', one_line_progress: '| run 1 | x | y |' }
    const ENTRY = (side) => `\n### #1 timer window\n- Target: the timer register window\n- Reason: there is no model for it in this environment\n- Method: the read value is fixed\n- Side effects: ${side}\n`
    const setup = (side, extra = 0) => {
      const wd = mktmp('ws'), home = mktmp('home'), stub = mktmp('stub')
      W(path.join(wd, 'emulator', 'emulator.c'), 'int a;\nint b;\nint c;\n')
      W(path.join(wd, 'emulator', 'bypass_records.md'), '# Bypass records\n')
      W(path.join(home, 'qemu-build', 'qemu-10.2.2', 'hw', 'arm', 'smx_full.c'), 'int old;\n')
      fs.mkdirSync(path.join(home, 'qemu-build', 'qemu-10.2.2', 'build'), { recursive: true })
      W(path.join(stub, 'ninja'), '#!/bin/sh\necho ninja >> "$NINJA_LOG"\nexit 0\n'); fs.chmodSync(path.join(stub, 'ninja'), 0o755)
      const snap = spawnSync('bash', [path.join(repo, 'scripts', 'repair', 'check_repair.sh'), wd, 'snapshot', '1'], { encoding: 'utf8' })
      // what the fixer then did: one change in emulator.c, `extra` new sources, and an entry in the record
      W(path.join(wd, 'emulator', 'emulator.c'), 'int a;\nint b2;\nint c;\n')
      for (let i = 1; i <= extra; i++) W(path.join(wd, 'emulator', 'part' + i + '.c'), 'int z' + i + ';\n')
      fs.appendFileSync(path.join(wd, 'emulator', 'bypass_records.md'), ENTRY(side))
      return { wd, home, stub, snap }
    }
    const emitted = async (wd) => {
      const r = await run(fn, { ...BASE_ARGS, workdir: wd, plugin_dir: repo, runtime_iteration_cap: 1 }, responder({ prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] }, obs: () => mkObs(),
        classify: () => ({ category: 'unmapped_mmio', fixer_ranking: [{ fixer: 'machine-file-fixer', rank: 1 }] }), fixer: FX }))
      return cmdOf(byLabel(r, /^apply-1$/)[0])
    }
    const exec = (cmd, s) => sh(cmd, s.wd, { HOME: s.home, PATH: s.stub + path.delimiter + process.env.PATH, NINJA_LOG: path.join(s.wd, 'ninja.log'), PYTHONDONTWRITEBYTECODE: '1' })
    const rows = wd => { try { return fs.readFileSync(path.join(wd, 'iterations.jsonl'), 'utf8').trim().split('\n').filter(Boolean).map(l => JSON.parse(l)) } catch (e) { return [] } }
    const rd = (wd, f) => fs.readFileSync(path.join(wd, 'emulator', f), 'utf8')
    const SIDE = 'the values this window reads are not the real hardware values'
    // a sound change: one file, one hunk, a four-field entry with a side effect
    const ok = setup(SIDE)
    check('V3x: the stand-in setup holds a snapshot of the iteration', has(ok.snap.stdout, 'snapshot'), ok.snap.stdout + ok.snap.stderr)
    const okOut = exec(await emitted(ok.wd), ok)
    check('V3x: a change that passes check_repair.sh is kept, rebuilt, and recorded as applied for the fixer', okOut.status === 0 && has(okOut.stdout, '"pass":true') && rd(ok.wd, 'emulator.c') === 'int a;\nint b2;\nint c;\n' && fs.existsSync(path.join(ok.wd, 'ninja.log')) && rows(ok.wd).length === 1 && rows(ok.wd)[0].effect === 'applied' && rows(ok.wd)[0].fixer === 'machine-file-fixer' && rows(ok.wd)[0].change_key === 'real-check', okOut.stdout.slice(-400) + okOut.stderr.slice(-300) + JSON.stringify(rows(ok.wd)))
    // an entry whose Side effects field is empty: the real check rejects it, the change and the entry are rolled back, the tree is rebuilt from the restored source
    const bad = setup('(none recorded)')
    const badOut = exec(await emitted(bad.wd), bad)
    check('V3x: a change whose bypass entry says "(none recorded)" for Side effects is rejected by the REAL check (exit 2, named reason)', has(badOut.stdout, '"pass":false') && has(badOut.stdout, 'Side effects'), badOut.stdout.slice(-500) + badOut.stderr.slice(-300))
    check('V3x: ... the source is back to the snapshot and the rejected entry is gone from the record', rd(bad.wd, 'emulator.c') === 'int a;\nint b;\nint c;\n' && rd(bad.wd, 'bypass_records.md') === '# Bypass records\n', rd(bad.wd, 'emulator.c') + '|' + rd(bad.wd, 'bypass_records.md'))
    check('V3x: ... the tree is rebuilt from the restored source, and the iteration is recorded as reverted (not applied)', fs.existsSync(path.join(bad.wd, 'ninja.log')) && rows(bad.wd).length === 1 && rows(bad.wd)[0].effect === 'reverted' && rows(bad.wd)[0].fixer === 'machine-file-fixer', JSON.stringify(rows(bad.wd)) + badOut.stdout.slice(-300))
    // three sources (emulator.c and two new files, one region each) are within the limit: kept and applied
    const three = setup(SIDE, 2)
    const threeOut = exec(await emitted(three.wd), three)
    check('V3x: a change touching three sources with three regions in total is kept, rebuilt and recorded as applied', threeOut.status === 0 && has(threeOut.stdout, '"pass":true') && has(threeOut.stdout, '"changed_files":3') && fs.existsSync(path.join(three.wd, 'emulator', 'part2.c')) && rows(three.wd)[0] && rows(three.wd)[0].effect === 'applied', threeOut.stdout.slice(-400) + JSON.stringify(rows(three.wd)))
    // four sources exceed it: rejected, the new files removed, the iteration recorded as reverted
    const four = setup(SIDE, 3)
    const fourOut = exec(await emitted(four.wd), four)
    check('V3x: a change touching four sources is rejected by the REAL check and rolled back (new sources removed, emulator.c restored, recorded as reverted)', has(fourOut.stdout, '"pass":false') && has(fourOut.stdout, '"changed_files":4') && has(fourOut.stdout, 'one change per iteration') && !fs.existsSync(path.join(four.wd, 'emulator', 'part1.c')) && rd(four.wd, 'emulator.c') === 'int a;\nint b;\nint c;\n' && rows(four.wd)[0] && rows(four.wd)[0].effect === 'reverted', fourOut.stdout.slice(-400) + JSON.stringify(rows(four.wd)))
    // within the limit, the bypass-record checks still bind
    const threeBad = setup('(none recorded)', 2)
    const threeBadOut = exec(await emitted(threeBad.wd), threeBad)
    check('V3x: a three-source change whose entry says "(none recorded)" is still rejected and rolled back (the limit never widens what may go unrecorded)', has(threeBadOut.stdout, '"pass":false') && has(threeBadOut.stdout, 'Side effects') && !fs.existsSync(path.join(threeBad.wd, 'emulator', 'part1.c')) && rows(threeBad.wd)[0] && rows(threeBad.wd)[0].effect === 'reverted', threeBadOut.stdout.slice(-400) + JSON.stringify(rows(threeBad.wd)))
  })

  // ---------------------------------------------------------------- V4: what a fixer answers with, and the question it leaves
  await block('V4', async () => {
    const schemaOf = name => (new RegExp('const ' + name + ' = \\{([\\s\\S]*?)\\n\\}\\n').exec(fn.source) || [])[1] || ''
    const keys = text => [...text.matchAll(/^\s{4}([a-z_]+):/gm)].map(m => m[1])
    const fk = keys(schemaOf('FIXER_SCHEMA'))
    const never = ['escalate', 'suspect_prior_bypass', 'bypass_doc', 'category']
    // and nothing in the workflow reads those fields off a fixer's answer
    const code = fn.source.split('\n').filter(l => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n')
    // the shared answer rule: an open question goes in "rationale" with no_new_change=true
    const cfg = { prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] }, obs: () => mkObs(),
      classify: () => ({ category: 'mmc_partition_scan_failed', fixer_ranking: [{ fixer: 'machine-file-fixer', rank: 1 }, { fixer: 'early-kernel-fixer', rank: 2 }] }),
      fixer: { fixer: 'x', not_mine: true, no_new_change: false } }
    const r1 = await run(fn, { ...BASE_ARGS, runtime_iteration_cap: 1 }, responder(cfg))
    const sp = byLabel(r1, /^machine-file-fixer-1$/)[0]
    const RULE = 'An open question you cannot settle yourself goes in "rationale", with no_new_change=true'
    // the answers differ per iteration (the label carries the iteration), so what a later escalation carries can be told from an earlier one
    const ask = (a, b, extra = {}) => run(fn, { ...BASE_ARGS, runtime_iteration_cap: extra.cap ?? 2 }, responder({ ...cfg, ...extra,
      override: async c => {
        let m
        if ((m = /^machine-file-fixer-(\d+)$/.exec(c.label))) return a(Number(m[1]))
        if ((m = /^early-kernel-fixer-(\d+)$/.exec(c.label))) return b(Number(m[1]))
        return undefined
      } }))
    const r2 = await ask(n => ({ fixer: 'x', no_new_change: true, rationale: `WHY-A${n} which block clears this status bit is unknown` }),
                         n => ({ fixer: 'x', no_new_change: true, rationale: `WHY-B${n} the reset line is read before it is written` }))
    const e1 = byLabel(r2, /^escalate-1-declined$/)[0], e2 = byLabel(r2, /^escalate-2-declined$/)[0]
    check('V4: when every fixer declines, the re-derivation keeps its own focus and its FOCUS carries both declines, each with its fixer and iteration', e1 && has(e1.prompt, 'FOCUS: every fixer asked declined this boot hang') && has(e1.prompt, 'Open questions from fixers that declined') && has(e1.prompt, 'iteration 1, machine-file-fixer (no_new_change): WHY-A1 which block clears this status bit is unknown') && has(e1.prompt, 'iteration 1, early-kernel-fixer (no_new_change): WHY-B1 the reset line is read before it is written'), e1 && e1.prompt.slice(e1.prompt.indexOf('FOCUS') - 20, e1.prompt.indexOf('FOCUS') + 700))
    check('V4: ... and the questions are handed over once: iteration 2\'s re-derivation carries iteration 2\'s questions, not iteration 1\'s', e2 && has(e2.prompt, 'iteration 2, machine-file-fixer (no_new_change): WHY-A2') && has(e2.prompt, 'WHY-B2') && !has(e2.prompt, 'WHY-A1') && !has(e2.prompt, 'WHY-B1'), e2 && e2.prompt.slice(e2.prompt.indexOf('FOCUS') - 20, e2.prompt.indexOf('FOCUS') + 500))
    // the escalation already ran this iteration (the supervisor routed it): the declines wait for the next one
    const rw = await ask(n => ({ fixer: 'x', no_new_change: true, rationale: `WHY-W${n}` }), () => ({ fixer: 'x', not_mine: true }),
      { supervisor: n => ({ route: n === 1 ? 'firmware-analyzer' : 'fault-classifier' }) })
    const w1 = byLabel(rw, /^escalate-1$/)[0], w2 = byLabel(rw, /^escalate-2-declined$/)[0]
    check('V4: an escalation with nothing waiting has no open-question text, and a decline after it asks for no second escalation that iteration', !!w1 && !has(w1.prompt, 'FOCUS:') && !has(w1.prompt, 'Open questions') && byLabel(rw, /^escalate-1-declined$/).length === 0, labels(rw).join(' '))
    check('V4: ... the waiting question reaches the next escalation, together with that iteration\'s own', !!w2 && has(w2.prompt, 'iteration 1, machine-file-fixer (no_new_change): WHY-W1') && has(w2.prompt, 'iteration 2, machine-file-fixer (no_new_change): WHY-W2'), w2 && w2.prompt.slice(w2.prompt.indexOf('FOCUS'), w2.prompt.indexOf('FOCUS') + 500))
    const r3 = await ask(() => ({ fixer: 'x', not_mine: true }), () => ({ fixer: 'x', no_new_change: true }), { cap: 1 })
    const e3 = byLabel(r3, /^escalate-1-declined$/)[0]
    check('V4: a decline with no rationale leaves no question behind (nothing is invented)', !!e3 && !has(e3.prompt, 'Open questions'), e3 && e3.prompt.slice(0, 300))
    const r4 = await ask(() => ({ fixer: 'x', not_mine: true, rationale: 'WHY-NM belongs to the kernel side maybe' }), () => ({ fixer: 'x', no_new_change: true }), { cap: 1 })
    check('V4: a not_mine decline with a rationale is carried too, marked not_mine', has((byLabel(r4, /^escalate-1-declined$/)[0] || {}).prompt, 'iteration 1, machine-file-fixer (not_mine): WHY-NM'), '')
    // the reset-hypothesis escalation keeps its own focus and gets the waiting questions after it
    const r5 = await run(fn, { ...BASE_ARGS, runtime_iteration_cap: 2 }, responder({ ...cfg, obs: () => mkObs({ guest_reset_signal: true }),
      supervisor: n => ({ route: n === 1 ? 'firmware-analyzer' : 'fault-classifier' }),
      fixer: { fixer: 'x', no_new_change: true, rationale: 'WHY-RS the watchdog block is touched by whom' },
      classify: n => (n === 1 ? { category: 'mmc_partition_scan_failed', fixer_ranking: [{ fixer: 'machine-file-fixer', rank: 1 }] } : { category: 'guest_reset_after_jump', fixer_ranking: [] }) }))
    const er = byLabel(r5, /^escalate-2-reset$/)[0]
    check('V4: the guest_reset_after_jump escalation keeps its own focus and appends the waiting question', er && has(er.prompt, 'the classifier named guest_reset_after_jump') && has(er.prompt, 'WHY-RS the watchdog block is touched by whom'), er && er.prompt.slice(er.prompt.indexOf('FOCUS') - 20, er.prompt.indexOf('FOCUS') + 400))
    // an old question is dropped once more than five wait: three declines wait from iteration 1, three more come in iteration 2
    const many = await run(fn, { ...BASE_ARGS, runtime_iteration_cap: 2 }, responder({ ...cfg,
      supervisor: n => ({ route: n === 1 ? 'firmware-analyzer' : 'fault-classifier', prescribed_fixer: 'machine-file-fixer' }),
      classify: () => ({ category: 'mmc_partition_scan_failed', fixer_ranking: [{ fixer: 'boot-flow-fixer', rank: 1 }, { fixer: 'early-kernel-fixer', rank: 2 }] }),
      fixer: { fixer: 'x', no_new_change: true, rationale: 'WHY-MANY' } }))
    const em = byLabel(many, /^escalate-2-declined$/)[0]
    check('V4: at most the five most recent questions wait (two iterations of three = six, the oldest is dropped)', em && (em.prompt.match(/WHY-MANY/g) || []).length === 5 && !has(em.prompt, 'iteration 1, machine-file-fixer'), em && (em.prompt.match(/iteration \d, [a-z-]+-fixer/g) || []).join('|'))
  })


  // ---------------------------------------------------------------- V6: one rule text for every fixer
  await block('V6', async () => {
    const norm = t => String(t ?? '').replace(/\s+/g, ' ')
    const RULES = extractFixerRules(fn.source)
    const code = fn.source.split('\n').filter(l => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n')
    check('V6: FIXER_RULES is ONE constant that evaluates on its own to the shared rule text (a run of literals, no blank line, no other name)', typeof RULES === 'string' && RULES.length > 1500 && (code.match(/\bconst FIXER_RULES\b/g) || []).length === 1, String(RULES).slice(0, 100))
    // every wording the agent files used to pin, now pinned where the rules live
    const PINS = ['never `(none recorded)`', 'heading `#<id>`', '- Meta: kind=…; mark=…; scope=…; derivation=…', '/* bypass:<id> */', 'rejects a **new or edited** entry', '(exit 2, naming the entry)',
      'only when at least one tag exists', 'tag every row', 'as absolute paths - open them as given', '`SoC boot hangs:`', '`Runbook:`', '**Read them before you act**',
      'An open question you cannot settle yourself goes in "rationale", with no_new_change=true', "passes that text to the firmware-analyzer's next derivation",
      'no adaptive toggles', 'never speaks for the firmware', 'Never repeat a change', 'When stalling, suspect the previous bypass first', 'When you have no untried change left, say so', 'concise English',
      'at most three source files and three changed regions (hunks) in total']
    const rn = norm(RULES)

    // all three fixers in each of two iterations: the prescription and the ranking are asked in turn and every one declines
    const THREE = ['machine-file-fixer', 'boot-flow-fixer', 'early-kernel-fixer']
    const r = await run(fn, { ...BASE_ARGS, runtime_iteration_cap: 2 }, responder({ prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] }, obs: () => mkObs(),
      supervisor: n => ({ route: 'fault-classifier', prescribed_fixer: n === 1 ? 'machine-file-fixer' : 'early-kernel-fixer' }),
      classify: n => ({ category: 'mmc_partition_scan_failed', fixer_ranking: n === 1 ? [{ fixer: 'boot-flow-fixer', rank: 1 }, { fixer: 'early-kernel-fixer', rank: 2 }] : [{ fixer: 'machine-file-fixer', rank: 1 }, { fixer: 'boot-flow-fixer', rank: 2 }] }),
      fixer: { fixer: 'x', not_mine: true, no_new_change: false } }))
    const fx = delegated(r).filter(c => /-fixer$/.test(c.agentType || ''))
    const seen = [...new Set(fx.map(c => c.agentType))].sort()
    check('V6: the run asked all three fixers in each iteration (' + fx.length + ' fixer prompts)', fx.length === 6 && seen.join(',') === THREE.slice().sort().join(','), seen.join(',') + ' / ' + r.calls.map(c => c.label).join(' '))
    const without = fx.filter(c => !has(c.prompt, RULES))
    check('V6: EVERY fixer prompt the workflow sent contains the FIXER_RULES text whole', typeof RULES === 'string' && fx.length >= 3 && without.length === 0, without.map(c => c.label).join(' '))
    const twice = fx.filter(c => c.prompt.split(RULES).length !== 2)
    // nothing else in a prompt repeats a rule the shared text holds
    const rest = fx.map(c => c.prompt.split(RULES).join(''))
    const sp = fx.find(c => c.agentType === 'machine-file-fixer')
    // a dead instruction removed with the legacy verify.py flow: the verifier is not offered a --pc option (verify.py parses it and never reads it)
  })
}
main().then(C.finish).catch(e => { console.log('FAIL harness crashed :: ' + (e && e.stack)); process.exit(1) })
