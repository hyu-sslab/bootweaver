#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Apply the per-family QEMU 10.2.2 target/arm core patches (idempotent; QEMU_SRC selects the tree)."""
import argparse
import os
import sys

QEMU_SOURCE = os.environ.get("QEMU_SRC", os.path.expanduser("~/qemu-build/qemu-10.2.2"))
CPUH = QEMU_SOURCE + "/target/arm/cpu.h"
OPH = QEMU_SOURCE + "/target/arm/tcg/op_helper.c"
HLP = QEMU_SOURCE + "/target/arm/helper.c"
CPUC = QEMU_SOURCE + "/target/arm/cpu.c"
MANIFEST = QEMU_SOURCE + "/.bootweaver_touched"
FAMILY = "exynos"


def record_touched(path: str) -> None:
    line = "M " + os.path.relpath(path, QEMU_SOURCE).replace(os.sep, "/")
    try:
        with open(MANIFEST) as handle:
            have = handle.read()
    except FileNotFoundError:
        have = ""
    if line in have.splitlines():
        return
    with open(MANIFEST, "a") as handle:
        if have and not have.endswith("\n"):
            handle.write("\n")
        handle.write(line + "\n")


def patch(path: str, old: str, new: str, marker: str, tag: str, family: str = "exynos") -> None:
    if FAMILY not in (family, "all"):
        return
    if not os.path.isfile(path):
        print("  [FAIL] %s: file not found %s -- ABORT" % (tag, path))
        sys.exit(1)
    with open(path) as handle:
        source = handle.read()
    if marker in source:
        print("  [skip]", tag)
        record_touched(path)
        return
    if source.count(old) != 1:
        print("  [FAIL] %s: anchor count=%d (expected 1) -- ABORT" % (tag, source.count(old)))
        sys.exit(1)
    with open(path, "w") as handle:
        handle.write(source.replace(old, new, 1))
    record_touched(path)
    print("  [ok]  ", tag)


def apply_patches() -> None:
    patch(CPUH,
        "    uint32_t psci_conduit;\n",
        "    uint32_t psci_conduit;\n\n    /* Board SMC interception (faithful EL3 firmware shim). */\n"
        "    void (*interrupt_handler)(CPUState *cs);\n",
        "interrupt_handler", "cpu.h: ARMCPU.interrupt_handler")

    patch(OPH,
        "    if (!arm_feature(env, ARM_FEATURE_EL3) &&\n"
        "        !(arm_hcr_el2_eff(env) & HCR_NV) &&\n"
        "        cpu->psci_conduit != QEMU_PSCI_CONDUIT_SMC) {",
        "    if (!cpu->interrupt_handler &&\n"
        "        !arm_feature(env, ARM_FEATURE_EL3) &&\n"
        "        !(arm_hcr_el2_eff(env) & HCR_NV) &&\n"
        "        cpu->psci_conduit != QEMU_PSCI_CONDUIT_SMC) {",
        "if (!cpu->interrupt_handler &&\n        !arm_feature(env, ARM_FEATURE_EL3) &&\n        !(arm_hcr_el2_eff",
        "pre_smc: skip 1st UDEF")

    patch(OPH,
        "    if (!arm_is_psci_call(cpu, EXCP_SMC) &&\n"
        "        (smd || !arm_feature(env, ARM_FEATURE_EL3))) {",
        "    if (!cpu->interrupt_handler &&\n"
        "        !arm_is_psci_call(cpu, EXCP_SMC) &&\n"
        "        (smd || !arm_feature(env, ARM_FEATURE_EL3))) {",
        "if (!cpu->interrupt_handler &&\n        !arm_is_psci_call(cpu, EXCP_SMC) &&",
        "pre_smc: skip 2nd UDEF")

    patch(HLP,
        "    if (tcg_enabled() && arm_is_psci_call(cpu, cs->exception_index)) {\n"
        "        arm_handle_psci_call(cpu);",
        "    if (cpu->interrupt_handler &&\n        cs->exception_index == EXCP_SMC) {\n"
        "        cpu->interrupt_handler(cs);\n        return;\n    }\n\n"
        "    if (tcg_enabled() && arm_is_psci_call(cpu, cs->exception_index)) {\n"
        "        arm_handle_psci_call(cpu);",
        "cpu->interrupt_handler &&\n        cs->exception_index == EXCP_SMC) {",
        "helper.c: route EXCP_SMC (SMC-only)")

    if FAMILY in ("exynos", "all"):
        print("QEMU 10.2.2 core: faithful SMC interception in place (idempotent).")

    patch(CPUC,
        "        if (!kvm_enabled() || !kvm_arm_aarch32_supported()) {\n"
        "            error_setg(errp, \"'aarch64' feature cannot be disabled \"\n"
        "                             \"unless KVM is enabled and 32-bit EL1 \"\n"
        "                             \"is supported\");\n"
        "            return;\n"
        "        }\n",
        "        /* bootweaver: TCG can run an AArch32 reset on any ARMv8 CPU model, so the\n"
        "         * restriction applies to KVM only (it needs real 32-bit EL1 hardware). */\n"
        "        if (kvm_enabled() && !kvm_arm_aarch32_supported()) {\n"
        "            error_setg(errp, \"'aarch64' feature cannot be disabled \"\n"
        "                             \"on this KVM host (32-bit EL1 not supported)\");\n"
        "            return;\n"
        "        }\n",
        "bootweaver: TCG can run an AArch32 reset", "cpu.c: aarch64=false allowed under TCG",
        family="mediatek")
    if FAMILY in ("mediatek", "all"):
        print("QEMU 10.2.2 core: AArch32 CPU (aarch64=false) allowed under TCG (idempotent).")


def main() -> int:
    global FAMILY
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--family", choices=("exynos", "mediatek", "all"), default="exynos",
                        help="patch set; exynos (default) = the three SMC-hook patches, "
                             "mediatek = AArch32 CPU under TCG, all = both")
    FAMILY = parser.parse_args().family
    apply_patches()
    return 0


if __name__ == "__main__":
    sys.exit(main())
