#!/usr/bin/env bash
# Emulator area: the QEMU core patch sets per family (patch_qemu.py) on a synthetic QEMU tree, and the shipped
# emulator templates, which once filled with synthetic values must pass the source-to-console and
# receive-buffer checks.
. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"

MT_DIR="$ROOT/emulator"; rm -rf "$MT_DIR"; mkdir -p "$MT_DIR"
MT_PQ="$S/build/patch_qemu.py"

# Synthetic QEMU tree holding only the lines the patches anchor on (the same lines as QEMU 10.2.2).
mt_qtree() {   # $1 = dir
    local d="$1"; mkdir -p "$d/target/arm/tcg"
    cat > "$d/target/arm/cpu.h" <<'EOF'
struct ArchCPU {
    /* PSCI conduit used to handle HVC and SMC instructions */
    uint32_t psci_conduit;

    /* For v8M, initial value of the Secure VTOR */
    uint32_t init_svtor;
};
EOF
    cat > "$d/target/arm/tcg/op_helper.c" <<'EOF'
void HELPER(pre_smc)(CPUARMState *env, uint32_t syndrome)
{
    ARMCPU *cpu = env_archcpu(env);
    if (!arm_feature(env, ARM_FEATURE_EL3) &&
        !(arm_hcr_el2_eff(env) & HCR_NV) &&
        cpu->psci_conduit != QEMU_PSCI_CONDUIT_SMC) {
        raise_exception(env, EXCP_UDEF, syn_uncategorized(), exception_target_el(env));
    }
    if (!arm_is_psci_call(cpu, EXCP_SMC) &&
        (smd || !arm_feature(env, ARM_FEATURE_EL3))) {
        raise_exception(env, EXCP_UDEF, syn_uncategorized(), exception_target_el(env));
    }
}
EOF
    cat > "$d/target/arm/helper.c" <<'EOF'
void arm_cpu_do_interrupt(CPUState *cs)
{
    if (tcg_enabled() && arm_is_psci_call(cpu, cs->exception_index)) {
        arm_handle_psci_call(cpu);
        return;
    }
}
EOF
    cat > "$d/target/arm/cpu.c" <<'EOF'
static void arm_set_aarch64(Object *obj, bool value, Error **errp)
{
    /*
     * At this time, this property is only allowed if KVM is enabled.  This
     * restriction allows us to avoid fixing up functionality that assumes a
     * uniform execution state like do_interrupt.
     */
    if (value == false) {
        if (!kvm_enabled() || !kvm_arm_aarch32_supported()) {
            error_setg(errp, "'aarch64' feature cannot be disabled "
                             "unless KVM is enabled and 32-bit EL1 "
                             "is supported");
            return;
        }
        unset_feature(&cpu->env, ARM_FEATURE_AARCH64);
    } else {
        set_feature(&cpu->env, ARM_FEATURE_AARCH64);
    }
}
EOF
}

mt_pq() {   # <tree> [args...]; stdout goes to MT_PQ_OUT, the exit code to MT_PQ_RC
    local t="$1"; shift
    MT_PQ_OUT=$(QEMU_SRC="$t" python3 "$MT_PQ" "$@" 2>&1); MT_PQ_RC=$?
}
mt_cnt() { printf '%s\n' "$1" | grep -c -- "$2"; }   # number of matching lines
mt_manifest() { [ -f "$1/.bootweaver_touched" ] && wc -l < "$1/.bootweaver_touched" | tr -d ' ' || echo none; }

hdr "core patch: default call (SMC hooks only, cpu.c untouched)"
MT_QD="$MT_DIR/q_default"; mt_qtree "$MT_QD"; cp "$MT_QD/target/arm/cpu.c" "$MT_DIR/cpu.c.orig"
mt_pq "$MT_QD"
chk "default call: exit code 0"                      "$MT_PQ_RC" "0"
chk "default call: cpu.c is untouched"                  "$(cmp -s "$MT_QD/target/arm/cpu.c" "$MT_DIR/cpu.c.orig" && echo same || echo changed)" "same"
chk "default call: three manifest paths (op_helper once)" "$(mt_manifest "$MT_QD")" "3"
mt_pq "$MT_QD"
chk "second default call: the manifest is unchanged"      "$(mt_manifest "$MT_QD")" "3"

hdr "core patch: --family exynos equals the default call"
MT_QE="$MT_DIR/q_exynos"; mt_qtree "$MT_QE"
mt_pq "$MT_QE" --family exynos
chk "exynos: the tree equals the default call"                "$(diff -r "$MT_QD" "$MT_QE" >/dev/null 2>&1 && echo same || echo differ)" "same"

hdr "core patch: --family mediatek (one cpu.c patch, no SMC hook)"
MT_QM="$MT_DIR/q_mt"; mt_qtree "$MT_QM"; cp -R "$MT_QM" "$MT_DIR/q_mt_before"
mt_pq "$MT_QM" --family mediatek
chk "mediatek: exit code 0"                        "$MT_PQ_RC" "0"
chk "mediatek: the restriction applies to KVM only"               "$(grep -c 'if (kvm_enabled() && !kvm_arm_aarch32_supported()) {' "$MT_QM/target/arm/cpu.c")" "1"
chk "mediatek: the three SMC-hook files are untouched"       "$(for f in cpu.h helper.c tcg/op_helper.c; do cmp -s "$MT_QM/target/arm/$f" "$MT_DIR/q_mt_before/target/arm/$f" && echo s; done | wc -l | tr -d ' ')" "3"
chk "mediatek: the manifest is the single line for cpu.c"           "$(cat "$MT_QM/.bootweaver_touched")" "M target/arm/cpu.c"
mt_pq "$MT_QM" --family mediatek
chk "second mediatek call: the manifest is unchanged"           "$(mt_manifest "$MT_QM")" "1"

hdr "core patch: --family all (both sets, each path once in the manifest)"
MT_QA="$MT_DIR/q_all"; mt_qtree "$MT_QA"
mt_pq "$MT_QA" --family all
chk "all: exit code 0"                             "$MT_PQ_RC" "0"
chk "all: four manifest paths"                        "$(mt_manifest "$MT_QA")" "4"
chk "all: no duplicate manifest entries"                   "$(sort "$MT_QA/.bootweaver_touched" | uniq -d | wc -l | tr -d ' ')" "0"
mt_pq "$MT_QA" --family all
MT_QM2="$MT_DIR/q_mt_then_ex"; mt_qtree "$MT_QM2"
QEMU_SRC="$MT_QM2" python3 "$MT_PQ" --family mediatek >/dev/null 2>&1; QEMU_SRC="$MT_QM2" python3 "$MT_PQ" >/dev/null 2>&1
chk "all equals applying mediatek and exynos one after the other"  "$(diff -r "$MT_QA/target" "$MT_QM2/target" >/dev/null 2>&1 && echo same || echo differ)" "same"

# A patched tree without a manifest records its paths even when every patch is skipped, so a reset can undo them.
rm -f "$MT_QA/.bootweaver_touched"
mt_pq "$MT_QA" --family all
chk "a patched tree without a manifest records four paths although every patch is skipped"  "$(mt_manifest "$MT_QA")" "4"

hdr "core patch: fail loudly when an anchor is not found exactly once"
MT_QF="$MT_DIR/q_fail0"; mt_qtree "$MT_QF"
sed 's/kvm_arm_aarch32_supported/kvm_arm_aarch32_supported_x/' "$MT_QF/target/arm/cpu.c" > "$MT_QF/cpu.c.new" && mv "$MT_QF/cpu.c.new" "$MT_QF/target/arm/cpu.c"
cp "$MT_QF/target/arm/cpu.c" "$MT_DIR/cpu.c.fail0"
mt_pq "$MT_QF" --family mediatek
chk "no anchor: exit code 1"                      "$MT_PQ_RC" "1"
chk "no anchor: the file is not written"                "$(cmp -s "$MT_QF/target/arm/cpu.c" "$MT_DIR/cpu.c.fail0" && echo same || echo changed)" "same"
chk "no anchor: no manifest is created"         "$(mt_manifest "$MT_QF")" "none"
MT_QG="$MT_DIR/q_fail2"; mt_qtree "$MT_QG"
# A block present twice is refused because it is unclear which one to patch.
{ cat "$MT_QG/target/arm/cpu.c"; cat "$MT_QG/target/arm/cpu.c"; } > "$MT_QG/cpu.c.new" && mv "$MT_QG/cpu.c.new" "$MT_QG/target/arm/cpu.c"
mt_pq "$MT_QG" --family mediatek
chk "two anchors: exit code 1"            "$MT_PQ_RC" "1"
MT_QH="$MT_DIR/q_fail_exynos"; mt_qtree "$MT_QH"
sed 's/uint32_t psci_conduit;/uint32_t psci_conduit_x;/' "$MT_QH/target/arm/cpu.h" > "$MT_QH/h.new" && mv "$MT_QH/h.new" "$MT_QH/target/arm/cpu.h"
mt_pq "$MT_QH"
chk "the default call also exits 1 when an anchor is missing"        "$MT_PQ_RC" "1"
MT_QI="$MT_DIR/q_nofile"; mkdir -p "$MT_QI"
mt_pq "$MT_QI" --family mediatek
chk "a missing file exits 1 without a traceback"     "$MT_PQ_RC/$(mt_cnt "$MT_PQ_OUT" 'Traceback')" "1/0"
mt_pq "$MT_QM" --family arm32
chk "an unknown family is refused (exit code 2)"            "$MT_PQ_RC" "2"

hdr "emulator templates pass the provenance checks once filled"

TW="$MT_DIR/template_ws"; mkdir -p "$TW/emulator" "$TW/logs" "$TW/bootloader"
head -c 4096 /dev/urandom > "$TW/bootloader/fw.bin"
printf '### #1 x\n- Target: t\n- Reason: r\n- Method: m\n- Side effects: s\n' > "$TW/emulator/bypass_records.md"
printf 'boot ok\n' > "$TW/logs/console_1.txt"
template_fill() {   # <template> <output>: fill the placeholders that sit in code with synthetic values
    python3 - "$1" "$2" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
code = re.sub(r'/\*.*?\*/', '', s, flags=re.S)
vals, i = {}, 0
for n in sorted(set(re.findall(r'\{\{([A-Z0-9_]+)\}\}', code))):
    if n in ('MODEL', 'MODEL_LOWER'): vals[n] = 'dummy'
    elif n.startswith('CPU') and n.endswith('TYPE'): vals[n] = 'cortex-a55'
    elif '_HAS_' in n or n.startswith('HAS_'): vals[n] = 'true'
    elif n == 'SMP': vals[n] = '1'
    elif n == 'GIC_REVISION': vals[n] = '3'
    elif n == 'GIC_NUM_IRQ': vals[n] = '288'
    elif n == 'HANDOFF_COPY_REGS': vals[n] = '4'
    elif n.endswith('_HZ'): vals[n] = '13000000'
    elif n.endswith('_STR') or n.endswith('_NAME'): vals[n] = 'dummy'
    else:
        i += 1; vals[n] = str(0x1000 * i)
for n, v in vals.items(): s = s.replace('{{%s}}' % n, v)
open(sys.argv[2], 'w').write(s)
PY
}
for tpl in emulator_mixed_arch emulator; do
    rm -f "$TW/emulator"/*.c
    template_fill "$REPO/templates/$tpl.c.tmpl" "$TW/emulator/emulator.c"
    [ "$tpl" = emulator ] && template_fill "$REPO/templates/ufs_controller.c.tmpl" "$TW/emulator/ufs_controller.c"
    J=$(python3 "$S/verify/verify.py" "$TW" --target early-kernel --container "$TW/bootloader/fw.bin" --iteration 1 2>/dev/null)
    chk "$tpl: the filled template passes the source-to-console check (one UART output path) and the receive-buffer check" \
        "$(echo "$J" | jget - items.0.pass items.2.pass)" "True True"
done

parts_finish
