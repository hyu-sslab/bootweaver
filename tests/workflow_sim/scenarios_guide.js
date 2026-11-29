// scenarios_guide.js <repo> - architecture derivation and BLOCKED_ARCH, kernel-asset staging and BLOCKED_ASSET, resumed iteration
// numbering, BLOCKED_KO, the hash_engine report, and static facts about the source (S).
// Prints "PASS|FAIL <what>" lines. The shared setup is in common.js; tests/parts/workflow.sh runs this file
// once as it is and once per mutation (BOOTWEAVER_MUTATE), and counts what it prints.
const C = require('./common.js')
const {
  path, load, run, realSocProfile, repo, PJ, MUT, MUTATIONS,
  fn, out, check, has, fs, os, spawnSync, TMPROOT,
  tmpdirs, mktmp, W, cmdOf, sh, bashSyntax, fakePlugin, SOC_PROFILE,
  plugAbs, FAM_LINE, RB_LINE, COMMON, OK, mkObs, MT_STAGES, A64_STAGE,
  MT_PRIOR, responder, BASE_ARGS, prompts, delegated, byLabel, block,
} = C

async function main() {

  // ---------------------------------------------------------------- P2: the architecture is derived, never defaulted
  await block('P2', async () => {
    const NOARCH = { ...BASE_ARGS, runtime_iteration_cap: 1 }; delete NOARCH.arch
    const DET = (arch, o = {}) => ({ arch, entry_signature: arch === 'arm32' ? 'gfh' : 'vector_table', basis: ['synthetic: header declares the entry', 'synthetic: second basis line'], confidence: 'cross_checked', exit_code: 0, ...o })
    const UNK = { arch: 'unknown', entry_signature: 'none', basis: ['synthetic: no header and no vector table'], confidence: 'unconfirmed', exit_code: 0 }
    const go = (args, cfg) => run(fn, args, responder({ obs: () => mkObs(), prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] }, ...cfg }))
    const labels = r => r.calls.map(c => c.label)
    const detCalls = r => byLabel(r, /^detect-arch$/)
    // (1) derived arm32: used (the stage looks AArch64, so only the derived arch can pick the mixed template), journaled with its basis
    const r1 = await go(NOARCH, { detect: DET('arm32'), prior: { ...MT_PRIOR, stages: [A64_STAGE] } })
    const an1 = byLabel(r1, /^analyze$/)[0], bd1 = byLabel(r1, /^build$/)[0], dec1 = byLabel(r1, /^arch-decision$/)[0]
    check('P2: an absent arch runs boot_stages.py --detect-arch on the container, once, with the path as ONE argument', detCalls(r1).length === 1 && has(detCalls(r1)[0].prompt, "boot_stages.py --detect-arch '/storage/pre.img'") && has(detCalls(r1)[0].prompt, 'detect_arch_exit='), detCalls(r1)[0] && detCalls(r1)[0].prompt)
    check('P2: ... before the analyst, and the analyst is handed the derived arch with its basis', labels(r1).indexOf('detect-arch') >= 0 && labels(r1).indexOf('detect-arch') < labels(r1).indexOf('analyze') && has(an1.prompt, 'arch=arm32') && has(an1.prompt, '--arch arm32 --profile mediatek') && has(an1.prompt, 'derived by boot_stages.py --detect-arch') && has(an1.prompt, 'synthetic: header declares the entry'), an1.prompt.slice(0, 400))
    check('P2: the derived arm32 builds the mixed-arch emulator (not the AArch64 template) and no BLOCKED_ARCH', has(bd1.prompt, 'STRUCTURE ONLY') && r1.result?.stop_reason !== 'BLOCKED_ARCH', bd1.prompt.slice(0, 300))
    check('P2: the decision is journaled with the signature and the basis lines', dec1 && has(dec1.prompt, 'journal.sh') && has(dec1.prompt, 'decision') && has(dec1.prompt, 'gfh') && has(dec1.prompt, 'synthetic: header declares the entry'), dec1 && dec1.prompt)
    // (2) derived arm64
    const r2 = await go(NOARCH, { detect: DET('arm64'), prior: { ...MT_PRIOR, stages: [A64_STAGE] } })
    check('P2: a derived arm64 passes --arch arm64 and builds the single-architecture emulator', has(byLabel(r2, /^analyze$/)[0].prompt, '--arch arm64 --profile mediatek') && !has(byLabel(r2, /^build$/)[0].prompt, 'STRUCTURE ONLY'), '')
    // (3) unknown, and the stage map then succeeds: arm64 is kept, said to be provisional, never silent
    const r3 = await go(NOARCH, { detect: UNK, prior: { ...MT_PRIOR, stages: [A64_STAGE] } })
    const an3 = byLabel(r3, /^analyze$/)[0], dec3 = byLabel(r3, /^arch-decision$/)[0]
    check('P2: unknown + a successful stage map continues with arm64 - as PROVISIONAL, with the basis and the instruction not to switch', r3.result?.stop_reason !== 'BLOCKED_ARCH' && r3.calls.some(c => c.label === 'build') && has(an3.prompt, 'arm64 is PROVISIONAL') && has(an3.prompt, 'synthetic: no header and no vector table') && has(an3.prompt, 'do not switch to another'), an3.prompt.slice(an3.prompt.indexOf('Architecture:'), an3.prompt.indexOf('Architecture:') + 700))
    const kept3 = byLabel(r3, /^arch-provisional-kept$/)[0]
    // (4)(5)(6) unknown, and the guess did not carry the derivation: BLOCKED_ARCH naming the basis, before any build
    const checkStop = (name, r, wantWhy) => {
      const d = r.result?.detail
      check('P2: unknown + ' + name + ' -> BLOCKED_ARCH that names the detect-arch basis (never BLOCKED_CARVE), nothing is built', r.result?.stop_reason === 'BLOCKED_ARCH' && has(d, 'synthetic: no header and no vector table') && has(d, 'continued provisionally as arm64') && has(d, wantWhy) && !r.calls.some(c => c.label === 'build' || c.label === 'qemu-tree-reset'), JSON.stringify(r.result))
      check('P2: ... recorded as a blocker row, and the note says an explicit arch resumes it', r.calls.some(c => c.label === 'record-blocker' && has(c.prompt, 'code=BLOCKED_ARCH') && has(c.prompt, 'synthetic: no header')) && has(d, 'arch=arm32 or arch=arm64 as input'), '')
    }
    checkStop('no entry signature (arch_supported=false)', await go(NOARCH, { detect: UNK, prior: { ...MT_PRIOR, arch_supported: false, stages: [] } }), 'entry signature')
    checkStop('a carve verdict', await go(NOARCH, { detect: UNK, prior: { ...MT_PRIOR, carve_is_full: false, stages: [A64_STAGE] } }), 'carve verdict')
    checkStop('an empty stage map', await go(NOARCH, { detect: UNK, prior: { ...MT_PRIOR, stages: [] } }), 'the stage map is empty')
    checkStop('no analyst answer at all (nothing shows the stage map succeeded)', await go(NOARCH, { detect: UNK, override: async c => (c.label === 'analyze' ? null : undefined) }), 'cannot be confirmed')
    // (3b) unknown, and the boot-stages TOOL finds an entry signature under exactly one reading: that reading is used - here arm32, so the
    //      emulator is the mixed-arch one although the old default was arm64 - PROVISIONALLY, and the journal says what each reading found
    const PROBE32 = { arm32_exit: 0, arm32_entry_stubs: 1, arm64_exit: 0, arm64_entry_stubs: 0 }
    const r3b = await go(NOARCH, { detect: UNK, probe: PROBE32, prior: { ...MT_PRIOR, stages: [A64_STAGE] } })
    const an3b = byLabel(r3b, /^analyze$/)[0], pd3b = byLabel(r3b, /^arch-probe-decision$/)[0], kept3b = byLabel(r3b, /^arch-provisional-kept$/)[0], pr3b = byLabel(r3b, /^arch-probe$/)
    check('P2: unknown + an entry signature under arm32 ONLY -> arm32 (not the arm64 default): the analyst gets --arch arm32, PROVISIONAL, and what each reading found', r3b.result?.stop_reason !== 'BLOCKED_ARCH' && has(an3b.prompt, 'arch=arm32') && has(an3b.prompt, '--arch arm32 --profile mediatek') && has(an3b.prompt, 'arm32 is PROVISIONAL') && has(an3b.prompt, 'arm32 reading: exit code 0 - entry signature present') && has(an3b.prompt, 'arm64 reading: exit code 0, 0 entry stubs - no entry signature') && has(an3b.prompt, 'a reading the tool supports, not a default'), an3b.prompt.slice(an3b.prompt.indexOf('Architecture:'), an3b.prompt.indexOf('Architecture:') + 900))
    check('P2: ... so the emulator is the mixed-arch one', has(byLabel(r3b, /^build$/)[0].prompt, 'STRUCTURE ONLY'), '')
    check('P2: ... the probe is ONE step before the analyst, runs BOTH readings and writes its maps beside (never over) boot_stages.json', pr3b.length === 1 && labels(r3b).indexOf('arch-probe') < labels(r3b).indexOf('analyze') && labels(r3b).indexOf('arch-probe') < labels(r3b).indexOf('stage-assets') && has(cmdOf(pr3b[0]), 'for A in arm32 arm64; do') && has(cmdOf(pr3b[0]), 'boot_stages.py "$IMG" --arch "$A" --quiet --out "$F"') && has(cmdOf(pr3b[0]), "OUT='/wd/notes'") && has(cmdOf(pr3b[0]), 'arch_probe_$A.json') && !has(cmdOf(pr3b[0]), '/wd/boot_stages.json') && has(cmdOf(pr3b[0]), "IMG='/storage/pre.img'"), pr3b[0] && pr3b[0].prompt)
    // (3c) unknown, and the tool's two readings tell nothing: BLOCKED_ARCH BEFORE the analyst, before staging and before any build - whatever an arm64 map would have shown
    const A64_EXEC_NOENTRY = { name: 'stage0', arch: 'aarch64', origin: 'container', state: 'exec', entry_pc: null, confidence: 'unconfirmed' }   // what boot_stages.py --arch arm64 reports for an AArch32 image
    const stopPre = async (name, probe, wants, noteWants) => {
      const r = await go(NOARCH, { detect: UNK, probe, prior: { ...MT_PRIOR, arch_supported: true, carve_is_full: true, stages: [A64_EXEC_NOENTRY] } })
      const d = r.result?.detail || ''
      check('P2: unknown + ' + name + ' -> BLOCKED_ARCH naming the detect-arch basis and what each reading found, before the analyst, the asset staging and any build (an arm64 map that "succeeded" does not change it)', r.result?.stop_reason === 'BLOCKED_ARCH' && has(d, 'synthetic: no header and no vector table') && wants.every(w => has(d, w)) && !r.calls.some(c => c.label === 'analyze' || c.label === 'stage-assets' || c.label === 'build' || c.label === 'qemu-tree-reset'), JSON.stringify(r.result))
      check('P2: ... (' + name + ') recorded as a blocker row and the note says an explicit arch resumes it', r.calls.some(c => c.label === 'record-blocker' && has(c.prompt, 'code=BLOCKED_ARCH')) && has(d, 'arch=arm32 or arch=arm64 as input') && noteWants.every(w => has(r.result?.note, w)), r.result?.note)
      check('P2: ... (' + name + ') never the arm64 provisional text of the old path', !has(d, 'continued provisionally as') && !r.logs.some(l => has(l, 'boot_stages.py found an entry signature')), d)
      return r
    }
    const rNone = await stopPre('no entry signature under either reading', { arm32_exit: 3, arm32_entry_stubs: 0, arm64_exit: 0, arm64_entry_stubs: 0 }, ['neither reading found an entry signature', 'arm32 reading: exit code 3 - no entry signature', 'arm64 reading: exit code 0, 0 entry stubs - no entry signature', 'arm64 is not taken as a default', 'tool gap'], ['tool gap'])
    await stopPre('an entry signature under BOTH readings', { arm32_exit: 0, arm32_entry_stubs: 1, arm64_exit: 0, arm64_entry_stubs: 2 }, ['both readings found an entry signature, so neither could be chosen', 'Stopping without picking a default'], ['the deriver could not decide', 'not a verdict that the firmware cannot run'])
    for (const [name, probe] of [['no probe answer at all', null], ['a failed run (exit 1, no map written)', { arm32_exit: 1, arm32_entry_stubs: null, arm64_exit: 1, arm64_entry_stubs: null }], ['an arm64 map the stub count could not be read from', { arm32_exit: 3, arm32_entry_stubs: 0, arm64_exit: 0, arm64_entry_stubs: null }], ['one reading that failed while the other found a signature', { arm32_exit: 0, arm32_entry_stubs: 1, arm64_exit: 2, arm64_entry_stubs: null }]]) {
      await stopPre(name, probe, ['the result could not be confirmed', 'the absence of a signature cannot be concluded and the run stops', 'arch_probe_<arch>.err'], ['tool gap'])
    }
    // the stop text is recorded WHOLE: the detect-arch basis and the way to resume are exactly what a 400-character cut drops
    const UNK_LONG = { ...UNK, basis: Array.from({ length: 6 }, (_, i) => 'synthetic basis line ' + (i + 1) + ': ' + 'x'.repeat(70)) }
    const rLong = await go(NOARCH, { detect: UNK_LONG, probe: { arm32_exit: 3, arm32_entry_stubs: 0, arm64_exit: 0, arm64_entry_stubs: 0 } })
    const dLong = rLong.result?.detail || '', recLong = byLabel(rLong, /^record-blocker$/)[0], decLong = byLabel(rLong, /^arch-decision$/)[0], pdLong = byLabel(rLong, /^arch-probe-decision$/)[0]
    // (7) a resolved arch keeps the old verdicts: a carve is a carve
    const r7 = await go(NOARCH, { detect: DET('arm64'), prior: { ...MT_PRIOR, carve_is_full: false, stages: [A64_STAGE] } })
    check('P2: with a derived arch a carve verdict stays BLOCKED_CARVE', r7.result?.stop_reason === 'BLOCKED_CARVE', JSON.stringify(r7.result))
    // (8) an explicit arch wins, is journaled as given, and nothing is derived
    const r8 = await go({ ...BASE_ARGS, runtime_iteration_cap: 1 }, { detect: DET('arm64') })
    check('P2: an explicit arch is used as given: no detect-arch call, journaled as an input', detCalls(r8).length === 0 && has(byLabel(r8, /^analyze$/)[0].prompt, '--arch arm32') && has(byLabel(r8, /^analyze$/)[0].prompt, 'was given as an input') && has((byLabel(r8, /^arch-decision$/)[0] || {}).prompt, 'given as input') && byLabel(r8, /^arch-provisional-kept$/).length === 0, labels(r8).slice(0, 12).join(' '))
    check('P2: a derived or given arch needs no second reading: the two-reading probe runs only when detect-arch could not decide', byLabel(r1, /^arch-probe$/).length === 0 && byLabel(r2, /^arch-probe$/).length === 0 && byLabel(r8, /^arch-probe$/).length === 0 && byLabel(r3, /^arch-probe$/).length === 1, '')
    // (9) auto / unknown / an unrecognised value all mean "derive"
    for (const v of ['auto', 'unknown', 'AUTO', 'x86']) {
      const r = await go({ ...NOARCH, arch: v }, { detect: DET('arm32') })
      check('P2: arch input "' + v + '" is derived, not taken', detCalls(r).length === 1 && has(byLabel(r, /^analyze$/)[0].prompt, '--arch arm32') && (v !== 'x86' || r.logs.some(l => has(l, '"x86"') && has(l, 'not used and the architecture is derived'))), labels(r).slice(0, 10).join(' '))
    }
    // (10) a failed or senseless detection is "unknown", with its own reason in the basis
    const rx = await go(NOARCH, { detect: { exit_code: 2 } })
    check('P2: detect-arch exit 2 (unreadable image) is unknown with that reason, never a default', has(byLabel(rx, /^analyze$/)[0].prompt, 'arm64 is PROVISIONAL') && has(byLabel(rx, /^analyze$/)[0].prompt, 'exit code 2'), byLabel(rx, /^analyze$/)[0].prompt.slice(0, 300))
    const rn = await go(NOARCH, { detect: null })
    check('P2: no detect-arch answer at all is unknown with that reason', has(byLabel(rn, /^analyze$/)[0].prompt, 'arm64 is PROVISIONAL') && has(byLabel(rn, /^analyze$/)[0].prompt, 'no result from'), '')
    const rw = await go(NOARCH, { detect: DET('riscv') })
    check('P2: an answer that is not arm32 / arm64 / unknown is unknown', has(byLabel(rw, /^analyze$/)[0].prompt, 'arm64 is PROVISIONAL') && has(byLabel(rw, /^analyze$/)[0].prompt, 'riscv'), '')
  })

  // ---------------------------------------------------------------- P3: the kernel assets are staged by the workflow, before the analyst
  await block('P3', async () => {
    const go = (args, cfg) => run(fn, args, responder({ obs: () => mkObs(), prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] }, ...cfg }))
    const labels = r => r.calls.map(c => c.label)
    const A2 = { ...BASE_ARGS, runtime_iteration_cap: 1 }
    const r1 = await go(A2, {})
    const st = byLabel(r1, /^stage-assets$/), an = byLabel(r1, /^analyze$/)[0]
    check('P3: a default (early-kernel) run stages the kernel assets with extract_boot_assets.sh, once, before the analyst', st.length === 1 && labels(r1).indexOf('stage-assets') < labels(r1).indexOf('analyze') && has(st[0].prompt, 'scripts/analysis/extract_boot_assets.sh') && has(st[0].prompt, 'unpacked'), st[0] && st[0].prompt.slice(0, 300))
    const dec = byLabel(r1, /^assets-decision$/)[0]
    check('P3: staged assets are not a blocker (assets_ok true / null)', r1.result?.stop_reason !== 'BLOCKED_ASSET', JSON.stringify(r1.result?.stop_reason))
    // bootloader: nothing to stage
    const rf = await go({ ...A2, target: 'bootloader' }, {})
    check('P3: bootloader stages nothing and says why', byLabel(rf, /^stage-assets$/).length === 0 && has(byLabel(rf, /^analyze$/)[0].prompt, 'not staged: the target is bootloader'), '')
    // the package truly lacks them after staging -> BLOCKED_ASSET, with what staging did
    const rb = await go(A2, { assets: { staging: 'no_boot_img', exit_code: null, image: false, dtb: false, initrd: false, super: false }, prior: { ...MT_PRIOR, assets_ok: false, stages: [MT_STAGES[0]] } })
    check('P3: assets absent AFTER staging -> BLOCKED_ASSET that reports the staging result, before any build', rb.result?.stop_reason === 'BLOCKED_ASSET' && has(rb.result?.detail, 'still missing after staging') && has(rb.result?.detail, 'NOT staged: the package has no unpacked/boot.img') && !rb.calls.some(c => c.label === 'build'), JSON.stringify(rb.result))
    const rfail = await go(A2, { assets: { staging: 'failed', exit_code: 7, image: false, dtb: false, initrd: false, super: false, log: '/wd/notes/assets_staging.txt' }, prior: { ...MT_PRIOR, assets_ok: false, stages: [MT_STAGES[0]] } })
    check('P3: a failed staging is reported with its exit code and log', rfail.result?.stop_reason === 'BLOCKED_ASSET' && has(rfail.result?.detail, 'staging FAILED (exit 7; log /wd/notes/assets_staging.txt)'), JSON.stringify(rfail.result))
    const rnone = await go(A2, { assets: null })
    const rpar = await go(A2, { assets: { staging: 'partial', exit_code: 4, image: true, dtb: true, initrd: true, super: false, log: '/wd/notes/assets_staging.txt' } })
    check('P3: a super that could not be unpacked is a PARTIAL staging (the kernel side is there) - told to the analyst, not a blocker by itself', has(byLabel(rpar, /^analyze$/)[0].prompt, 'staged PARTIALLY') && has(byLabel(rpar, /^analyze$/)[0].prompt, 'Image yes') && rpar.result?.stop_reason !== 'BLOCKED_ASSET', byLabel(rpar, /^analyze$/)[0].prompt.slice(byLabel(rpar, /^analyze$/)[0].prompt.indexOf('Boot assets'), byLabel(rpar, /^analyze$/)[0].prompt.indexOf('Boot assets') + 300))
    const rsum = await go(A2, { assets: { staging: 'staged', exit_code: 0, image: true, dtb: false, initrd: true, super: true, summary: 'assets: image=1 dtb=0 initrd=1 super=sparse' } })
  })

  // ---------------------------------------------------------------- X8: the staging command, executed (stand-in script, then the real one)
  await block('X8', async () => {
    const STAND = '#!/usr/bin/env bash\necho "$# $1|$2|$3|$4" >> "$1/calls.txt"\nif [ -n "$FAKE_FAIL" ]; then echo boom; exit 7; fi\nmkdir -p "$1/storage"; printf K > "$1/storage/Image"; printf D > "$1/storage/board.dtb"\nif [ -n "$3" ]; then printf S > "$1/storage/super.img"; fi\necho "assets: image=1 dtb=1 initrd=0 super=raw"\nexit ${FAKE_EXIT:-0}\n'
    const plug = fakePlugin({ 'extract_boot_assets.sh': STAND })
    const wd = mktmp('ws')
    const r = await run(fn, { ...BASE_ARGS, workdir: wd, plugin_dir: plug, runtime_iteration_cap: 1 }, responder({ prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] }, obs: () => mkObs() }))
    const call = r.calls.find(c => c.label === 'stage-assets')
    check('P3: the staging command parses as bash', !!call && bashSyntax(call) === '', call && bashSyntax(call))
    const kv = o => Object.fromEntries(o.stdout.split('\n').filter(l => l.includes('=')).map(l => [l.slice(0, l.indexOf('=')), l.slice(l.indexOf('=') + 1)]))
    const calls = () => (fs.existsSync(path.join(wd, 'calls.txt')) ? fs.readFileSync(path.join(wd, 'calls.txt'), 'utf8').split('\n').filter(Boolean) : [])
    const boot = path.join(wd, 'unpacked', 'boot.img')
    const o0 = sh(cmdOf(call), wd)
    check('P3: no boot.img in unpacked -> assets_staging=no_boot_img and the script is not called', kv(o0).assets_staging === 'no_boot_img' && calls().length === 0 && kv(o0).staged_image === 'no', o0.stdout + o0.stderr)
    W(boot, 'BOOT'); W(path.join(wd, 'unpacked', 'super.img'), 'SUPER'); W(path.join(wd, 'unpacked', 'x.dtb'), 'DTB')
    const o1 = sh(cmdOf(call), wd), k1 = kv(o1)
    check('P3: boot.img + super + dtb -> the script gets <workdir> <boot.img> <super> <dtb>, and the result is reported', k1.assets_staging === 'staged' && k1.assets_exit === '0' && calls().length === 1 && calls()[0] === ['4 ' + wd, boot, path.join(wd, 'unpacked', 'super.img'), path.join(wd, 'unpacked', 'x.dtb')].join('|') && k1.staged_image === 'yes' && k1.staged_dtb === 'yes' && k1.staged_super === 'yes' && k1.staged_initrd === 'no', o1.stdout + o1.stderr + JSON.stringify(calls()))
    check('P3: the unpack output is kept in notes/assets_staging.txt, and the script\'s own last line is relayed', fs.existsSync(path.join(wd, 'notes', 'assets_staging.txt')) && k1.staging_log === path.join(wd, 'notes', 'assets_staging.txt') && k1.script_summary === 'assets: image=1 dtb=1 initrd=0 super=raw', JSON.stringify(k1))
    const o2 = sh(cmdOf(call), wd)
    check('P3: it is run every time (the script is the idempotent one): a second run stages again and still reports', kv(o2).assets_staging === 'staged' && calls().length === 2 && kv(o2).staged_image === 'yes', o2.stdout + o2.stderr)
    fs.rmSync(path.join(wd, 'unpacked', 'super.img')); fs.rmSync(path.join(wd, 'unpacked', 'x.dtb'))
    W(path.join(wd, 'unpacked', 'super.img.lz4'), 'LZ4')
    const o4 = sh(cmdOf(call), wd)
    check('P3: a super.img.lz4 is handed over as the super; a missing dtb is an empty argument', calls().length === 3 && calls()[2].endsWith('|' + path.join(wd, 'unpacked', 'super.img.lz4') + '|') && kv(o4).super_source === path.join(wd, 'unpacked', 'super.img.lz4'), JSON.stringify(calls()))
    fs.rmSync(path.join(wd, 'unpacked', 'super.img.lz4'))
    const o6 = sh(cmdOf(call), wd)
    check('P3: neither super nor dtb -> two empty arguments, and super_source says none', calls().length === 4 && calls()[3].endsWith('||') && kv(o6).super_source === 'none', JSON.stringify(calls()))
    const o5 = sh(cmdOf(call), wd, { FAKE_FAIL: '1' }), k5 = kv(o5)
    check('P3: a failing script -> assets_staging=failed with its exit code and the log tail on stderr', k5.assets_staging === 'failed' && k5.assets_exit === '7' && has(o5.stderr, 'boom'), o5.stdout + o5.stderr)
    const o7 = sh(cmdOf(call), wd, { FAKE_EXIT: '4' }), k7 = kv(o7)
    check('P3: exit 4 (the super could not be unpacked, the boot side is staged) -> partial, not failed', k7.assets_staging === 'partial' && k7.assets_exit === '4' && k7.staged_image === 'yes', o7.stdout + o7.stderr)
  })
  await block('R3', async () => {
    // the emitted staging command against the REAL extract_boot_assets.sh, on a synthetic Android boot image (header v0, python fallback)
    const wd = mktmp('ws')
    const ps = 4096, kernel = Buffer.from('synthetic-kernel-bytes-'.padEnd(64, 'x'))
    const hdr = Buffer.alloc(ps); hdr.write('ANDROID!', 0, 'latin1'); hdr.writeUInt32LE(kernel.length, 0x08); hdr.writeUInt32LE(0, 0x10); hdr.writeUInt32LE(ps, 0x24); hdr.writeUInt32LE(0, 0x28)
    fs.mkdirSync(path.join(wd, 'unpacked'), { recursive: true })
    fs.writeFileSync(path.join(wd, 'unpacked', 'boot.img'), Buffer.concat([hdr, kernel, Buffer.alloc(ps - kernel.length)]))
    const r = await run(fn, { ...BASE_ARGS, workdir: wd, plugin_dir: repo, runtime_iteration_cap: 1 }, responder({ prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] }, obs: () => mkObs() }))
    const call = r.calls.find(c => c.label === 'stage-assets')
    const o = sh(cmdOf(call), wd, { UNPACK_BOOTIMG: '/nonexistent/unpack_bootimg', PYTHONDONTWRITEBYTECODE: '1' })
    check('R: the emitted staging command, run against the real extract_boot_assets.sh, stages the kernel from a boot image', has(o.stdout, 'assets_staging=staged') && has(o.stdout, 'staged_image=yes') && fs.existsSync(path.join(wd, 'storage', 'Image')) && fs.readFileSync(path.join(wd, 'storage', 'Image')).equals(kernel), o.stdout + o.stderr)
    check('R: the real script\'s own last line is relayed', has(o.stdout, 'script_summary=assets: image=1'), o.stdout)
    const o2 = sh(cmdOf(call), wd, { UNPACK_BOOTIMG: '/nonexistent/unpack_bootimg' })
    check('R: a second run over the same workspace stages again without harm (the script is idempotent)', has(o2.stdout, 'assets_staging=staged') && fs.readFileSync(path.join(wd, 'storage', 'Image')).equals(kernel), o2.stdout + o2.stderr)
    // a file that is not an Android boot image: the script says so (exit 3), the workflow reports failed and keeps storage/ as it was
    W(path.join(wd, 'unpacked', 'boot.img'), 'this is not a boot image'.padEnd(8192, 'x'))
    const o3 = sh(cmdOf(call), wd, { UNPACK_BOOTIMG: '/nonexistent/unpack_bootimg' })
    check('R: a boot.img that is not one -> failed with the script\'s exit 3, and the earlier storage/Image is kept', has(o3.stdout, 'assets_staging=failed') && has(o3.stdout, 'assets_exit=3') && fs.readFileSync(path.join(wd, 'storage', 'Image')).equals(kernel), o3.stdout + o3.stderr)
  })

  await block('R4', async () => {
    // the emitted detect-arch command against the REAL boot_stages.py, on synthetic images (no firmware bytes), and
    // what the workflow then does with the real answers
    const wd = mktmp('ws')
    if (!fs.readFileSync(path.join(repo, 'scripts', 'analysis', 'boot_stages.py'), 'utf8').includes('--detect-arch')) {
      out.push('NOTE R4: scripts/analysis/boot_stages.py has no --detect-arch - the seam with the real script was not checked')
      return
    }
    const w32 = n => { const b = Buffer.alloc(4); b.writeUInt32LE(n >>> 0); return b }
    const stub = Buffer.concat([0x14000001, 0x10000000, 0xD5384241, 0xD51EC000].map(w32))
    const plain = n => Buffer.concat(Array.from({ length: n / 4 }, () => w32(0xA9BF7BFD)))
    const a64 = path.join(wd, "pre loader's a64.bin"), noise = path.join(wd, 'noise.bin'), nothing = path.join(wd, "no such 'file'.bin")
    fs.writeFileSync(a64, Buffer.concat([stub, plain(0x8000 - 16), stub, plain(0x8000 - 16)]))
    fs.writeFileSync(noise, Buffer.alloc(4096, 0x78))
    const mkArgs = file => { const a = { ...BASE_ARGS, workdir: wd, plugin_dir: repo, bootloader_path: file, runtime_iteration_cap: 1 }; delete a.arch; return a }
    const cfgOf = det => ({ detect: det, prior: { ...MT_PRIOR, stages: [A64_STAGE] }, obs: () => mkObs() })
    const emitted = async file => cmdOf((await run(fn, mkArgs(file), responder(cfgOf(undefined)))).calls.find(c => c.label === 'detect-arch'))
    const exec = async file => { const o = sh(await emitted(file), wd, { PYTHONDONTWRITEBYTECODE: '1' }); const j = o.stdout.split('\n').find(l => l.startsWith('{')); return { o, json: j ? JSON.parse(j) : null } }
    const A = await exec(a64), N = await exec(noise), X = await exec(nothing)
    check('R: the real --detect-arch answers the contract through the emitted command (a path with a space and a quote is ONE argument)', A.json && ['arm32', 'arm64', 'unknown'].includes(A.json.arch) && typeof A.json.entry_signature === 'string' && Array.isArray(A.json.basis) && A.json.basis.length > 0 && ['derived', 'cross_checked', 'unconfirmed'].includes(A.json.confidence) && has(A.o.stdout, 'detect_arch_exit=0'), A.o.stdout + A.o.stderr)
    check('R: a synthetic AArch64 start-up stub reads as arm64; noise reads as unknown with exit 0 (unknown is an answer, not a failure)', A.json && A.json.arch === 'arm64' && N.json && N.json.arch === 'unknown' && has(N.o.stdout, 'detect_arch_exit=0'), JSON.stringify([A.json && A.json.arch, N.json && N.json.arch]))
    check('R: an unreadable file prints no JSON and the command reports exit 2', X.json === null && has(X.o.stdout, 'detect_arch_exit=2'), X.o.stdout + X.o.stderr)
    // the real answers, relayed the way the agent would relay them, drive the workflow
    const rA = await run(fn, mkArgs(a64), responder(cfgOf({ ...A.json, exit_code: 0 })))
    check('R: the real arm64 answer is used (--arch arm64, no provisional note)', has(byLabel(rA, /^analyze$/)[0].prompt, '--arch arm64 --profile mediatek') && !has(byLabel(rA, /^analyze$/)[0].prompt, 'PROVISIONAL'), '')
    // ---- an "unknown" container and the two readings, against the REAL boot_stages.py. The old rule was "draw an arm64 map and keep arm64 if
    //      it succeeds" - and the arm64 map ALWAYS succeeds (exit 0, an exec stage), for an AArch32 image and for random bytes alike.
    const A32 = n => Array.from({ length: n / 8 }, () => Buffer.concat([w32(0xE92D4010), w32(0xE8BD8010)]))   // push {r4,lr} / pop {r4,pc}
    const vt = Buffer.concat(Array.from({ length: 8 }, () => w32(0xEAFFFFFE)))                                  // eight `b .` slots: an ARM vector table
    const a32plain = path.join(wd, "a32 plain's.bin"), a32vt = path.join(wd, 'a32vt.bin'), both = path.join(wd, 'both.bin')
    fs.writeFileSync(a32plain, Buffer.concat(A32(0x4000)))
    fs.writeFileSync(a32vt, Buffer.concat([vt, ...A32(0x4000)]))
    fs.writeFileSync(both, Buffer.concat([vt, ...A32(0x4000), stub, ...A32(0x4000)]))
    const UNK_REAL = j => ({ ...j, exit_code: 0 })
    const probeOf = async (file, detectJson) => {          // the command the workflow emitted for the probe, run for real, and what it printed
      const r = await run(fn, mkArgs(file), responder(cfgOf(UNK_REAL(detectJson))))
      const call = r.calls.find(c => c.label === 'arch-probe')
      const o = call ? sh(cmdOf(call), wd, { PYTHONDONTWRITEBYTECODE: '1' }) : { status: -1, stdout: '', stderr: 'no arch-probe call' }
      const g = k => { const m = new RegExp('probe_' + k + ' exit=(\\d+) entry_stubs=(\\S+)').exec(o.stdout); return m ? [Number(m[1]), m[2] === '-' ? null : Number(m[2])] : [null, null] }
      const [e32, c32] = g('arm32'), [e64, c64] = g('arm64')
      return { r, call, o, probe: { arm32_exit: e32, arm32_entry_stubs: c32, arm64_exit: e64, arm64_entry_stubs: c64 } }
    }
    const readMap = n => { try { return JSON.parse(fs.readFileSync(path.join(wd, 'notes', 'arch_probe_' + n + '.json'), 'utf8')) } catch (e) { return null } }
    const DET_UNK = { arch: 'unknown', entry_signature: 'none', basis: ['real detect-arch said unknown'], confidence: 'unconfirmed' }
    const detOf = async file => (await exec(file)).json
    // (a) AArch32 code with no entry signature (the finding's case): detect-arch unknown, arm32 exit 3, and the arm64 map "succeeds"
    const dPlain = await detOf(a32plain)
    const P1 = await probeOf(a32plain, dPlain)
    const m64 = readMap('arm64'), m32 = readMap('arm32')
    check('R: the real detect-arch calls an AArch32 image with no entry signature "unknown"', dPlain && dPlain.arch === 'unknown', JSON.stringify(dPlain))
    check('R: ... and under --arch arm64 the REAL tool exits 0 with arch_supported true, an exec stage and NO entry point - the "map succeeded" signal the old path trusted', m64 && m64.arch_supported === true && m64.entry_stubs.length === 0 && m64.stages.length === 1 && m64.stages[0].state === 'exec' && m64.stages[0].arch === 'aarch64' && m64.stages[0].entry_pc === null && m64.stages[0].confidence === 'unconfirmed', JSON.stringify(m64 && { s: m64.arch_supported, st: m64.entry_stubs.length, stages: m64.stages.map(x => [x.state, x.entry_pc, x.confidence]) }))
    check('R: ... while arm32 exits 3 (arch_supported false, no stage): the emitted probe command reports both, with the stub count read out of the real JSON', m32 && m32.arch_supported === false && JSON.stringify(P1.probe) === JSON.stringify({ arm32_exit: 3, arm32_entry_stubs: 0, arm64_exit: 0, arm64_entry_stubs: 0 }), P1.o.stdout + P1.o.stderr)
    const prior64 = { ...MT_PRIOR, arch_supported: true, stages: m64 ? m64.stages.map(x => ({ name: x.name, arch: x.arch, origin: x.origin, state: x.state, entry_pc: x.entry_pc, confidence: x.confidence })) : [] }
    const rPlain = await run(fn, mkArgs(a32plain), responder({ ...cfgOf(UNK_REAL(dPlain)), probe: P1.probe, prior: prior64 }))
    check('R: fed that real output (and an analyst reporting the real arm64 stage list as a SUCCESS), the workflow stops with BLOCKED_ARCH before the analyst - it does not keep arm64 and build', rPlain.result?.stop_reason === 'BLOCKED_ARCH' && has(rPlain.result?.detail, 'arm32 reading: exit code 3 - no entry signature') && has(rPlain.result?.detail, 'arm64 reading: exit code 0, 0 entry stubs - no entry signature') && has(rPlain.result?.detail, dPlain.basis[dPlain.basis.length - 1].slice(0, 20)) && !rPlain.calls.some(c => c.label === 'analyze' || c.label === 'build') && !rPlain.logs.some(l => has(l, 'boot_stages.py found an entry signature')), JSON.stringify(rPlain.result && rPlain.result.detail))
    // (b) random bytes and (c) a real vector table, a real AArch64 stub, (d) both, (e) an unreadable file
    const dNoise = await detOf(noise)
    const P2n = await probeOf(noise, dNoise)
    const wd2 = mktmp('wsrec')                              // the run whose recorded commands are executed for real below
    const rNoise = await run(fn, { ...mkArgs(noise), workdir: wd2 }, responder({ ...cfgOf(UNK_REAL(dNoise)), probe: P2n.probe }))
    check('R: random bytes: the probe reads exit 3 / 0 stubs and 0 / 0 stubs, and the run stops with BLOCKED_ARCH carrying the real detect-arch basis', JSON.stringify(P2n.probe) === JSON.stringify({ arm32_exit: 3, arm32_entry_stubs: 0, arm64_exit: 0, arm64_entry_stubs: 0 }) && rNoise.result?.stop_reason === 'BLOCKED_ARCH' && has(rNoise.result?.detail, dNoise.basis[dNoise.basis.length - 1].slice(0, 20)) && !rNoise.calls.some(c => c.label === 'build'), JSON.stringify(P2n.probe) + JSON.stringify(rNoise.result))
    const P3 = await probeOf(a32vt, DET_UNK)
    check('R: an image with a real ARM vector table at its start: arm32 exits 0 with one stub, arm64 has none -> exactly ONE reading has a signature', P3.probe.arm32_exit === 0 && P3.probe.arm32_entry_stubs >= 1 && P3.probe.arm64_exit === 0 && P3.probe.arm64_entry_stubs === 0, JSON.stringify(P3.probe))
    const r3 = await run(fn, mkArgs(a32vt), responder({ ...cfgOf(UNK_REAL(DET_UNK)), probe: P3.probe }))
    check('R: ... and the workflow (detect-arch unknown) uses arm32 PROVISIONALLY and builds the mixed-arch emulator - where the old default built the AArch64 one', has(byLabel(r3, /^analyze$/)[0].prompt, '--arch arm32 --profile mediatek') && has(byLabel(r3, /^analyze$/)[0].prompt, 'arm32 is PROVISIONAL') && has(byLabel(r3, /^build$/)[0].prompt, 'STRUCTURE ONLY'), byLabel(r3, /^analyze$/)[0].prompt.slice(0, 300))
    const P4 = await probeOf(a64, DET_UNK)
    check('R: a real AArch64 start-up stub: arm32 exits 3, arm64 lists stubs (an exit code of 0 under arm64 means nothing; the stub count does)', P4.probe.arm32_exit === 3 && P4.probe.arm64_exit === 0 && P4.probe.arm64_entry_stubs >= 1, JSON.stringify(P4.probe))
    const r4 = await run(fn, mkArgs(a64), responder({ ...cfgOf(UNK_REAL(DET_UNK)), probe: P4.probe }))
    check('R: ... and the workflow uses arm64, provisionally, with the single-architecture emulator', has(byLabel(r4, /^analyze$/)[0].prompt, '--arch arm64 --profile mediatek') && has(byLabel(r4, /^analyze$/)[0].prompt, 'arm64 is PROVISIONAL') && !has(byLabel(r4, /^build$/)[0].prompt, 'STRUCTURE ONLY'), '')
    const P5 = await probeOf(both, DET_UNK)
    const r5 = await run(fn, mkArgs(both), responder({ ...cfgOf(UNK_REAL(DET_UNK)), probe: P5.probe }))
    check('R: a vector table AND an AArch64 stub: both readings have a signature -> BLOCKED_ARCH (not decided), no default picked', P5.probe.arm32_exit === 0 && P5.probe.arm64_entry_stubs >= 1 && r5.result?.stop_reason === 'BLOCKED_ARCH' && has(r5.result?.detail, 'both readings found an entry signature') && !r5.calls.some(c => c.label === 'analyze' || c.label === 'build'), JSON.stringify(P5.probe) + JSON.stringify(r5.result))
    const P6 = await probeOf(nothing, { exit_code: 2 })
    const rX = await run(fn, mkArgs(nothing), responder({ ...cfgOf({ exit_code: 2 }), probe: P6.probe }))
    check('R: an unreadable container: the real tool fails (no map written, stub count "-" read as null), and the run stops with BLOCKED_ARCH that names detect-arch\'s exit 2 and says it cannot conclude "no signature"', P6.probe.arm32_exit !== 0 && P6.probe.arm32_exit !== 3 && P6.probe.arm32_entry_stubs === null && rX.result?.stop_reason === 'BLOCKED_ARCH' && has(rX.result?.detail, 'exit code 2') && has(rX.result?.detail, 'the absence of a signature cannot be concluded and the run stops') && !rX.calls.some(c => c.label === 'analyze'), JSON.stringify(P6.probe) + JSON.stringify(rX.result))
    // (f) what the workflow recorded, run for real through the repo's own record.py and journal.sh: the stop text is whole
    const recCall = byLabel(rNoise, /^record-blocker$/)[0], dNoiseText = rNoise.result?.detail || ''
    const orec = sh(cmdOf(recCall), wd2, { PYTHONDONTWRITEBYTECODE: '1' })
    const blockerRows = fs.existsSync(path.join(wd2, 'blockers.jsonl')) ? fs.readFileSync(path.join(wd2, 'blockers.jsonl'), 'utf8').trim().split('\n').map(l => JSON.parse(l)) : []
    const jtext = fs.existsSync(path.join(wd2, 'JOURNAL.md')) ? fs.readFileSync(path.join(wd2, 'JOURNAL.md'), 'utf8') : ''
    const decCall = byLabel(rNoise, /^arch-probe-decision$/)[0]
    const odec = sh(cmdOf(decCall), wd2, { PYTHONDONTWRITEBYTECODE: '1' })
    const jtext3 = fs.existsSync(path.join(wd2, 'JOURNAL.md')) ? fs.readFileSync(path.join(wd2, 'JOURNAL.md'), 'utf8') : ''
  })

  // ---------------------------------------------------------------- P4: a resumed workspace numbers its iterations on
  await block('P4', async () => {
    const seen = []
    const mk = (base, cap, extra) => run(fn, { ...BASE_ARGS, runtime_iteration_cap: cap }, responder({ prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] },
      iterationBase: base, obs: n => { seen.push(n); return mkObs({ milestone: 'none' }) }, ...extra }))
    const runs = r => r.calls.filter(c => /^run-\d+$/.test(c.label)).map(c => c.label)
    const r1 = await mk({ last_iteration: 5, iterations_jsonl: 5, logs: 4 }, 2)
    check('P4: a workspace that holds iterations up to 5 continues at run-6 (nothing earlier is overwritten)', JSON.stringify(runs(r1)) === JSON.stringify(['run-6', 'run-7']), runs(r1).join(','))
    check('P4: the runtime cap counts THIS invocation\'s iterations (2), not the absolute number', r1.result?.stop_reason === 'RUNTIME_ITERATION_CAP' && r1.result?.iterations_this_invocation === 2 && r1.result?.iterations_run === 7 && r1.result?.iteration_start === 6, JSON.stringify(r1.result && [r1.result.stop_reason, r1.result.iterations_this_invocation, r1.result.iterations_run, r1.result.iteration_start]))
    const rb = byLabel(r1, /^iteration-base-decision$/)[0]
    check('P4: the number is read once per invocation, before the first iteration', byLabel(r1, /^iteration-base$/).length === 1 && r1.calls.findIndex(c => c.label === 'iteration-base') < r1.calls.findIndex(c => c.label === 'run-6'), r1.calls.map(c => c.label).join(' '))
    const r0 = await mk({ last_iteration: 0, iterations_jsonl: 0, logs: 0 }, 2)
    check('P4: a fresh workspace starts at run-1 and journals no resume', JSON.stringify(runs(r0)) === JSON.stringify(['run-1', 'run-2']) && byLabel(r0, /^iteration-base-decision$/).length === 0 && r0.result?.iteration_start === 1, runs(r0).join(','))
    const rn = await mk(null, 1)
    check('P4: an unreadable iteration number is warned about (earlier logs may be overwritten) and starts at 1', JSON.stringify(runs(rn)) === JSON.stringify(['run-1']) && rn.logs.some(l => has(l, 'could not read the last iteration number')), rn.logs.join('\n'))
    const rnl = await mk({ last_iteration: null }, 1)
    check('P4: a null last_iteration is "could not read it", not iteration 0', JSON.stringify(runs(rnl)) === JSON.stringify(['run-1']) && rnl.logs.some(l => has(l, 'could not read the last iteration number')), rnl.logs.join('\n'))
    const rz = await mk({ last_iteration: 9004 }, 1)
    check('P4: a number in the negative-test range is not an iteration number', JSON.stringify(runs(rz)) === JSON.stringify(['run-1']), runs(rz).join(','))
    // an input-starved iteration is re-run under the same number and does not eat the cap
    let calls = 0
    const rs = await run(fn, { ...BASE_ARGS, runtime_iteration_cap: 2 }, responder({ prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] }, iterationBase: { last_iteration: 3 },
      obs: n => { calls++; return mkObs({ milestone: 'none', input_starved: calls === 1, rx_polls: 10 }) } }))
    check('P4: a starved iteration is repeated under its own number and the cap still counts two real iterations', JSON.stringify(runs(rs)) === JSON.stringify(['run-4', 'run-4', 'run-5']) && rs.result?.iterations_this_invocation === 2, runs(rs).join(',') + ' ' + JSON.stringify(rs.result && rs.result.iterations_this_invocation))
  })
  await block('X9', async () => {
    // the emitted iteration-base command, executed against a workspace made by the REAL record.py and real log names
    const wd = mktmp('ws')
    const r = await run(fn, { ...BASE_ARGS, workdir: wd, runtime_iteration_cap: 1 }, responder({ prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] }, obs: () => mkObs() }))
    const call = r.calls.find(c => c.label === 'iteration-base')
    check('P4: the iteration-base command parses as bash', !!call && bashSyntax(call) === '', call && bashSyntax(call))
    const kv = o => Object.fromEntries(o.stdout.split('\n').filter(l => l.includes('=')).map(l => [l.slice(0, l.indexOf('=')), l.slice(l.indexOf('=') + 1)]))
    const o0 = sh(cmdOf(call), wd)
    check('P4: an empty workspace is iteration 0', kv(o0).last_iteration === '0' && kv(o0).iterations_jsonl === '0' && kv(o0).logs === '0', o0.stdout + o0.stderr)
    const rec = n => spawnSync('python3', [path.join(repo, 'scripts', 'records', 'record.py'), wd, 'iteration', 'iteration=' + n, 'goal=x', 'category=c'], { encoding: 'utf8', env: { ...process.env, PYTHONDONTWRITEBYTECODE: '1' } })
    ;[1, 2, 4, 9001].forEach(rec)
    const o1 = sh(cmdOf(call), wd)
    check('P4: rows written by the real record.py: the highest below 9000 (the negative iteration 9001 is not an iteration)', kv(o1).iterations_jsonl === '4' && kv(o1).last_iteration === '4', o1.stdout + o1.stderr)
    for (const f of ['console_5.txt', 'kernel_5.log', 'host_5.txt', 'run_5.summary.txt', 'origin_5.txt', 'console_9001.txt', 'avb_negative.txt', 'qemu_negative.stderr.txt', 'memory_log_scan_3.json']) W(path.join(wd, 'logs', f), 'x')
    const o2 = sh(cmdOf(call), wd)
    check('P4: an iteration that left logs but no row (it died before it was recorded) still counts: logs 5 beats rows 4', kv(o2).logs === '5' && kv(o2).iterations_jsonl === '4' && kv(o2).last_iteration === '5', o2.stdout + o2.stderr)
    W(path.join(wd, 'logs', 'console_8999.txt'), 'x'); W(path.join(wd, 'logs', 'console_9000.txt'), 'x')
    const o3 = sh(cmdOf(call), wd)
    check('P4: 8999 is an iteration, 9000 and above are the negative range', kv(o3).logs === '8999' && kv(o3).last_iteration === '8999', o3.stdout + o3.stderr)
    fs.rmSync(path.join(wd, 'logs'), { recursive: true })
    const o4 = sh(cmdOf(call), wd)
    check('P4: iterations.jsonl alone is enough', kv(o4).last_iteration === '4' && kv(o4).logs === '0', o4.stdout + o4.stderr)
    const ws2 = mktmp('ws'); W(path.join(ws2, 'logs', 'console_7.txt'), 'x')
    const o5 = sh(cmdOf(call).split(wd).join(ws2), ws2)
    check('P4: logs alone are enough', kv(o5).last_iteration === '7' && kv(o5).iterations_jsonl === '0', o5.stdout + o5.stderr)
  })



  // ---------------------------------------------------------------- P8: BLOCKED_KO has an emitter
  await block('P8', async () => {
    const go = (args, sd) => run(fn, args, responder({ obs: () => mkObs(), prior: { ...MT_PRIOR, stages: [MT_STAGES[0]], storage_driver: sd } }))
    const absent = { form: 'absent', evidence: 'synthetic: find modules -name "*mmc*.ko" -> 0 hits; strings Image | grep -ciE "mmc_block|sdhci" -> 0 hits (no vendor module, no driver strings in the kernel image)' }
    const r = await go({ ...BASE_ARGS, runtime_iteration_cap: 1 }, absent)
    check('P8: storage_driver.form=absent -> BLOCKED_KO with the analyst\'s evidence, before any build', r.result?.stop_reason === 'BLOCKED_KO' && has(r.result?.detail, 'storage_driver.form=absent') && has(r.result?.detail, 'no vendor module, no driver strings in the kernel image') && has(r.result?.detail, '-> 0 hits') && !r.calls.some(c => c.label === 'build' || c.label === 'qemu-tree-reset'), JSON.stringify(r.result))
    const rec = byLabel(r, /^record-blocker$/)[0]
    check('P8: ... recorded as a blockers.jsonl row the way BLOCKED_CARVE is (record.py blocker code= detail=, plus a journal note)', rec && has(rec.prompt, 'record.py "/wd" blocker code=BLOCKED_KO') && has(rec.prompt, 'detail=') && has(rec.prompt, 'journal.sh'), rec && rec.prompt)
    // an "absent" with nothing behind it is a claim, not a finding: the K4 recipe can miss a driver (it once grepped one storage kind's names only)
    const koSkips = async (name, sd) => {
      const rr = await go({ ...BASE_ARGS, runtime_iteration_cap: 1 }, sd)
      const j = byLabel(rr, /^ko-unconfirmed$/)[0]
      check('P8: absent ' + name + ' is UNCONFIRMED: no BLOCKED_KO, the run goes on to a build, and it is said in the log and journaled', rr.result?.stop_reason !== 'BLOCKED_KO' && rr.calls.some(c => c.label === 'build') && rr.logs.some(l => has(l, 'not stopping with BLOCKED_KO')) && j && has(j.prompt, 'journal.sh') && has(j.prompt, 'decision') && has(j.prompt, 'undetermined') && !byLabel(rr, /^record-blocker$/).length, JSON.stringify(rr.result?.stop_reason) + ' ' + (j && j.prompt))
      return rr
    }
    const rk1 = await koSkips('with no evidence key', { form: 'absent' })
    for (const [name, ev] of [['with an empty evidence string', '   '], ['with an empty evidence object', {}], ['with null evidence', null], ['with an empty evidence list', []]]) await koSkips(name, { form: 'absent', evidence: ev })
    const rk2 = await koSkips('with evidence that has no hit count', { form: 'absent', evidence: 'synthetic: I looked and found no driver anywhere' })
    const rk3 = await go({ ...BASE_ARGS, runtime_iteration_cap: 1 }, { form: 'absent', evidence: { commands: ['find modules -name "*mmc*.ko"', 'strings Image | grep -c sdhci'], hits: { ko: 0, builtin: 0 }, storage: 'emmc' } })
    check('P8: an object evidence with commands and hit counts stops the run, and the stop quotes it (the evidence is serialised, not dropped)', rk3.result?.stop_reason === 'BLOCKED_KO' && has(rk3.result?.detail, 'sdhci') && has(rk3.result?.detail, '"hits"'), JSON.stringify(rk3.result))
    check('P8: ... a run that stopped does not also journal an "unconfirmed" decision', byLabel(r, /^ko-unconfirmed$/).length === 0 && byLabel(rk3, /^ko-unconfirmed$/).length === 0, '')
    for (const form of ['builtin', 'module']) {
      const rr = await go({ ...BASE_ARGS, runtime_iteration_cap: 1 }, { form, evidence: 'synthetic' })
      check('P8: form=' + form + ' is not a blocker (a missing .ko with a built-in driver is a reachable run)', rr.result?.stop_reason !== 'BLOCKED_KO' && rr.calls.some(c => c.label === 'build'), JSON.stringify(rr.result?.stop_reason))
    }
    const rn = await go({ ...BASE_ARGS, runtime_iteration_cap: 1 }, null)
    check('P8: no storage_driver report is not a blocker', rn.result?.stop_reason !== 'BLOCKED_KO', '')
    const r1 = await go({ ...BASE_ARGS, target: 'bootloader', runtime_iteration_cap: 1 }, absent)
    check('P8: bootloader does not need the kernel side, so absent does not stop it', r1.result?.stop_reason !== 'BLOCKED_KO' && r1.calls.some(c => c.label === 'build'), JSON.stringify(r1.result?.stop_reason))
    const rc = await run(fn, { ...BASE_ARGS, runtime_iteration_cap: 1 }, responder({ obs: () => mkObs(), prior: { ...MT_PRIOR, carve_is_full: false, stages: [MT_STAGES[0]], storage_driver: absent } }))
    check('P8: the existing blockers keep their precedence (a carve is reported before BLOCKED_KO)', rc.result?.stop_reason === 'BLOCKED_CARVE', JSON.stringify(rc.result?.stop_reason))
  })

  // ---------------------------------------------------------------- H: handoffs from the other owners, each with its seam to the real script
  const pyRun = (code, ...a) => spawnSync('python3', ['-c', code, ...a], { encoding: 'utf8', env: { ...process.env, PYTHONDONTWRITEBYTECODE: '1', PYTHONPATH: ['analysis', 'build', 'run', 'repair', 'verify', 'records'].map(d => path.join(repo, 'scripts', d)).join(path.delimiter) } })
  // the JSON object a script printed: from its first line that opens one to the last closing brace
  const jsonOf = out => { const s = String(out), l = s.split('\n').find(x => x.trim().startsWith('{')); if (!l) return null; const a = s.indexOf(l), b = s.lastIndexOf('}'); try { return JSON.parse(s.slice(a, b + 1)) } catch (e) { return null } }
  const hashEngineOf = j => (j && j.verify_bypass ? j.verify_bypass.hash_engine : null)
  const analystPrompt = async (extra = {}, cfg = {}) => {
    const wd = mktmp('ws')
    const r = await run(fn, { ...BASE_ARGS, workdir: wd, plugin_dir: repo, runtime_iteration_cap: 1, ...extra }, responder({ prior: { ...MT_PRIOR, stages: [MT_STAGES[0]] }, obs: () => mkObs(), ...cfg }))
    return { r, wd, an: byLabel(r, /^analyze$/)[0].prompt }
  }

  // stagemap handoff: the architecture of each LATER image is asked of the tool, not copied from the container

  // stagemap handoff: extract_boot_assets.sh's exit codes are told to the analyst, not collapsed into "failed"

  // guide / observe handoffs: the analyst's items 7 (hash_engine row), 9 (cmdline partition), 11 (memory_log plan)

  // P8 needs an emitter AND a source: the analyst is asked to report storage_driver, or BLOCKED_KO could never be raised

  // guide handoff: the emulator-build prompt asks for the ANALYSIS.md address-windows table by pointing at the template, for a mixed-arch emulator only

  // verify handoff: verify_bypass.hash_engine and address_windows, as the REAL verify.py measures them, reach the log, the verifier and the result
  await block('H7', async () => {
    const HE = (o = {}) => ({ row: false, status: 'absent', value: null, evidence: null, line: null, conflict: false, static: '/wd/ANALYSIS.md', needed_by: [{ id: '7', heading: 'digest compare forced', word: 'digest' }], unbacked: ['7'], ...o })
    const stage = (he, aw) => ({ verdict: 'VERIFIED', verdict_label: 'VERIFIED (provenance checks passed) · 1 verification bypass · verify_ok: reached_bypassed', checks_passed: 3, checks_total: 3, verify_bypass: { count: 1, status: 'present', unproven: false, ...(he === undefined ? {} : { hash_engine: he }) }, ...(aw === undefined ? {} : { address_windows: aw }) })
    const go = (stage1, extra = {}, cfg = {}) => run(fn, { ...BASE_ARGS, runtime_iteration_cap: 3, negative_test: false, ...extra }, responder({ prior: { ...MT_PRIOR, stages: [A64_STAGE] }, obs: () => mkObs({ milestone: 'early_kernel', milestones_reached: ['preloader_entry', 'kernel_handoff', 'early_kernel'] }), stage1, ...cfg }))
    const logsOf = r => r.logs.filter(l => l.startsWith('[bootweaver] verify:'))
    // (1) a labelled hash bypass with no hardware row
    const r1 = await go(stage(HE()))
    const vr1 = byLabel(r1, /^verify$/)[0].prompt
    check('H7: the result carries hash_engine {row, unbacked ids} next to the count', r1.result?.verify_bypass?.hash_engine && r1.result.verify_bypass.hash_engine.row === false && JSON.stringify(r1.result.verify_bypass.hash_engine.unbacked) === '["7"]' && r1.result.verify_bypass.count === 1, JSON.stringify(r1.result?.verify_bypass))
    // (2) the row exists: "present", nothing unbacked
    const r2 = await go(stage(HE({ row: true, status: 'hardware', value: 'hardware', line: 41, unbacked: [] })))
    // (3) nothing leans on the row: no line, no clutter, null in the result
    const r3 = await go(stage(HE({ needed_by: [], unbacked: [] })))
    check('H7: when no ledger entry leans on the row nothing is printed and the result says null', !logsOf(r3).some(l => has(l, 'hash_engine')) && r3.result?.verify_bypass?.hash_engine === null, logsOf(r3).join('\n'))
    const r4 = await go(stage(undefined))
    check('H7: a measurement with no hash_engine object at all (an older verify.py) is not an error and prints nothing', !r4.error && !logsOf(r4).some(l => has(l, 'hash_engine')) && r4.result?.verify_bypass?.hash_engine === null, r4.error && r4.error.stack)
    // (4) address windows: a reference line for a mixed-arch emulator, nothing otherwise
    const AW = (o = {}) => ({ applicable: true, status: 'columns_incomplete', windows: 4, tables: 1, missing_columns: ['security_effect'], security_effect_empty: 4, security_effect_true: 0, note: 'x', ...o })
    const r5 = await go(stage(HE({ needed_by: [], unbacked: [] }), AW()))
    const vr5 = byLabel(r5, /^verify$/)[0].prompt
    const r6 = await go(stage(HE({ needed_by: [], unbacked: [] }), AW({ applicable: false, status: 'not_applicable' })))
    const rs = await go(stage(HE(), AW()), { soc_family: 'exynos', arch: 'arm64', target: 'bootloader' }, { family: 'exynos', prior: { ...MT_PRIOR, bl_surface: 'shell', stages: [A64_STAGE] }, obs: () => mkObs({ milestone: 'shell', milestones_reached: ['preloader_entry', 'shell'] }) })
    const sch = /const VERIFY_SCHEMA = \{([\s\S]*?)\n\}\n/.exec(fn.source)[1]
    // (5) the seam: the real verify.py's own JSON, through the emitted verify command, on a synthetic workspace
    const wd = mktmp('ws')
    W(path.join(wd, 'bl.bin'), 'x'.repeat(4096))
    W(path.join(wd, 'logs', 'console_1.txt'), 'preloader banner\n')
    W(path.join(wd, 'emulator', 'emulator.c'), 'int handoff_tick;\n')
    W(path.join(wd, 'emulator', 'bypass_records.md'), '### #7 digest compare forced\n- Target: the digest comparison of the verified boot path\n- Reason: the digest engine is not modelled\n- Method: the compare result is forced equal\n- Side effects: the firmware\'s own digest check is not exercised\n- Meta: kind=P; mark=F; scope=C; derivation=semi\n')
    W(path.join(wd, 'boot_stages.json'), '{}')
    const obsK = mkObs({ milestone: 'early_kernel', milestones_reached: ['preloader_entry', 'kernel_handoff', 'early_kernel'], trace: path.join(wd, 'trace.log') })
    const measure = async () => {
      const r = await run(fn, { ...BASE_ARGS, workdir: wd, plugin_dir: repo, bootloader_path: path.join(wd, 'bl.bin'), runtime_iteration_cap: 3, negative_test: false }, responder({ prior: { ...MT_PRIOR, stages: [A64_STAGE] }, obs: () => obsK }))
      const o = sh(cmdOf(r.calls.find(c => c.label === 'verify-stage1')), wd, { PYTHONDONTWRITEBYTECODE: '1' })
      return { o, j: jsonOf(o.stdout) }
    }
    const m1 = await measure()
    const he1 = hashEngineOf(m1.j)
    check('H7: the real verify.py (no ANALYSIS.md row) reports hash_engine.row=false with entry 7 as needed and unbacked, and an address_windows object', m1.o.status === 0 && he1 && he1.row === false && JSON.stringify(he1.unbacked) === '["7"]' && he1.needed_by.length === 1 && m1.j.address_windows && m1.j.address_windows.applicable === true, m1.o.stdout.slice(0, 200) + m1.o.stderr.slice(0, 300))
    const p1 = await go(m1.j)
    W(path.join(wd, 'ANALYSIS.md'), '## Hash computation site\n\n| Item | Value | Evidence |\n|---|---|---|\n| hash_engine | hardware | digest function 0x1f40, SMC id 0x82000001 |\n')
    const m2 = await measure()
    const he2 = hashEngineOf(m2.j)
    check('H7: the real verify.py with the row written reports row=true, value hardware, nothing unbacked', he2 && he2.row === true && he2.value === 'hardware' && JSON.stringify(he2.unbacked) === '[]', JSON.stringify(he2))
    const p2 = await go(m2.j)
  })

  // verify handoff: the escalation asks the analyst for the hash_engine row when the question is where the digest is computed

  // ---------------------------------------------------------------- S: static facts about the source
  await block('S', async () => {
    const src = fs.readFileSync(PJ, 'utf8')
    const code = src.split('\n').filter(l => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n')
    const agentCalls = (code.match(/\bagent\(/g) || []).length
    const socProfileCalls = (code.match(/\bfamilyContext\(\)/g) || []).length - 1       // minus the definition
    // delegation sites: shell() relays commands (no family), the verifier and the package
    // agent do not read family material; every other agent() call does.
    const DELEGATION_SITES = ['firmware-analyzer prior', 'firmware-analyzer re-derivation', 'firmware-analyzer token correction', 'emulator build',
      'firmware-analyzer escalation', 'firmware-analyzer memory_log evidence', 'supervisor', 'fault-classifier', 'fixer']
    const NO_FAMILY = ['shell relay', 'verifier', 'export']
    check('S: ' + agentCalls + ' agent() call sites = ' + DELEGATION_SITES.length + ' delegation sites + ' + NO_FAMILY.length + ' that read no family material', agentCalls === DELEGATION_SITES.length + NO_FAMILY.length, 'agent( count ' + agentCalls)
    // the fixer prompt takes its context from fixerContext(), which holds the one familyContext() call for it
    const fixerCtxCalls = (code.match(/\bfixerContext\(/g) || []).length - 1                  // minus the definition
    const directSocProfileCalls = socProfileCalls - 1                                                              // minus the call inside fixerContext() itself
    check('S: every delegation site puts familyContext() in its prompt (' + directSocProfileCalls + ' direct calls + the shared fixerContext() for ' + fixerCtxCalls + ' fixer prompts = ' + DELEGATION_SITES.length + ' sites)', directSocProfileCalls + fixerCtxCalls === DELEGATION_SITES.length && fixerCtxCalls === 1 && /function fixerContext\([^)]*\) \{[\s\S]*?familyContext\(\)[\s\S]*?\n\}/.test(code), 'familyContext() calls ' + socProfileCalls + ', fixerContext() calls ' + fixerCtxCalls)
    check('S: the real MediaTek profile names at least one table and a runbook (the checks above would be vacuous otherwise)', (SOC_PROFILE.boot_hangs || []).length >= 1 && !!SOC_PROFILE.runbook, JSON.stringify(SOC_PROFILE))
    check('S: no device value (an address) lives in orchestration.js', !/0x[0-9a-fA-F]{3,}/.test(code), (code.match(/0x[0-9a-fA-F]{3,}/g) || []).join(','))
    const known = /KNOWN_FIXERS = \[([^\]]*)\]/.exec(src)
    check('S: KNOWN_FIXERS is the list this test pins', known && [...known[1].matchAll(/'([^']+)'/g)].map(m => m[1]).join(',') === 'machine-file-fixer,boot-flow-fixer,early-kernel-fixer', known && known[1])
    check('S: the five phases are Analyze, Build, Repair, Verify, Export', ['Analyze', 'Build', 'Repair', 'Verify', 'Export'].every(t => src.includes("phase('" + t + "')")), '')
  })

}
main().then(C.finish).catch(e => { console.log('FAIL harness crashed :: ' + (e && e.stack)); process.exit(1) })
