> **Reference only - do not borrow values.** This ledger is the manual run record of one SM-A136U (MT6833). Addresses,
> offsets, register values and patch bytes belong to that firmware build and are not carried to other firmware. The
> firmware is not in this repository.
>
> **Known defects of this copy.** The original (after the `---` below) is left as it was. These are the defects to know
> when reading it.
>
> 1. **#65 is damaged.** A field was cut while converting a tabular document: "Reason" stops at `RMR(AA64`, and the
>    following `RR) + WFI` and "QEMU cannot switch one CPU between AArch32 and AArch64" landed in "Side effects". The
>    real reason and side effects of this entry cannot be recovered from the original above. For the handoff, read
>    `handoff_tick` in `emulator.c` and the comment above it.
> 2. **22 entries have Side effects "(none recorded)":** #40, #50~#53, #54, #58, #62, #63, #66, #68, #74, #77, #78,
>    #79, #80, #84, #86, #98, #100, #111, #113, #114, #119, #128. Side effects missing from the original record were
>    left empty rather than made up; under the bypass-record rule ("Side effects is the first thing consulted
>    when a run stalls") these entries are invalid.
> 3. **One heading bundles several numbers:** `#42~#44, #48~#49`, `#50~#53`, `#94 → #101`, `#95 → #103`. There are 92
>    headings and 100 numbers (no #115). `#43` appears twice, in the `#42~#44` range and as its own `#43` heading. One
>    table row is not one bypass.
> 4. **There are no Meta lines.** kind (M/V/S/P/I/H), mark (F/K/L/R/X), scope (A/B/C/D) and derivation
>    (auto/semi/manual/none/n/a) are not in this ledger; they are judgements added afterwards in review.
> 5. **The ledger and the runtime patch table of `emulator.c` do not map one to one by bypass number.** The patch
>    table has 53 rows, the ledger 92 entries.
> 6. **It contains verification bypasses** (e.g. #36 DXCC queue handshake only, #55, #89 OEM digest compare, #90
>    `avb_safe_memcmp` always "equal", #121·#122·#125·#126 lock state, verification state, verity handling). The
>    `verify_ok` of this emulator is `reached_bypassed`.
> 7. **Some entries have an unverified cause** (mark X): re-verify first #114·#117·#118 (CFQ patch; the earlier run admitted
>    the cause may have been an eMMC DMA model error, but it was never reverted and re-verified), #61·#62 (header copy
>    length, secure heap), #59·#92 (the SSPM and spmfw images were in the package but judged "absent"), #88 (turned out
>    not to be the cause).
> 8. **The fuse value 0 has no entry in the ledger.** Because the value is 0, `[LIB] NS-CHIP` and `[SBC] sbc_en = 0`
>    are observed and part of the signature verification path passes while switched off. There is no evidence it is a
>    real device value.

---

# Bypass records — v2 emulator (#30~#130)

Format: Target / Reason / Method / Side effects. The numbers match the §3 table of `notes/PRELOADER_V2_BRINGUP.md`.
v1 (load base 0x200f10, #1~#29) is void as a by-product of the +0x600 offset and is kept in `bypasses_v1_archive.md`.
Methods and side effects missing from the original record were not made up and are left as "(none recorded)" (22
places).

---

## #30

- **Target**: load base
- **Reason**: `*0x251078==0xc00`, crt0 jump literal → the real prologue
- **Method**: 0x200f10 → 0x200910, every old pointer bypass removed
- **Side effects**: the old #11~#29 are void

## #31

- **Target**: APXGPT 0x10008000
- **Reason**: udelay helper 0x2375e8
- **Method**: +0x48 = 13 MHz counter (QEMU virtual clock)
- **Side effects**: speed-up option

## #32

- **Target**: SPM PWR_STATUS
- **Reason**: mtcmos polling 0x23664e (bit21)
- **Method**: 0x1000616c/0x10006170 = 0xffffffff
- **Side effects**: power state always ON

## #33

- **Target**: PMIF 0x10027000
- **Reason**: 0x23375a and others
- **Method**: SW interface FSM (STA bits[3:1])
- **Side effects**: slave registers are plain storage

## #34

- **Target**: PWRAP 0x10026000
- **Reason**: 0x23375a/0x2337a0
- **Method**: WACS2 (CMD 0x880 / WDATA 0x884 / RDATA 0x894 / VLDCLR 0x8a4 / STA 0x8a8), PMIC 16-bit register file
- **Side effects**: 0x40e=0x5aa5 (DEW_READ_TEST), 0x2a=0x000a (key released)

## #35

- **Target**: MSDC0 + eMMC
- **Reason**: only the registers the driver actually used
- **Method**: CMD0/1/2/3/6/7/8/9/12/13/16/17/18/23/24/25, DMA, PIO FIFO, EXT_CSD, image reads
- **Side effects**: R1b busy → MSDC_PS=0x01ff0001

## #36

- **Target**: DXCC 0x10210000
- **Reason**: 0x242304
- **Method**: queue/IRR/completion counter handshake only. No cryptographic operation
- **Side effects**: security engine stub (instruction to skip the crypto region)

## #37

- **Target**: PMIC OTP port
- **Reason**: assert pmic_initial_setting.c:641 (0x233310)
- **Method**: bits[15:13]=5 of word 3
- **Side effects**: other words are 0

## #38

- **Target**: PMIC reg 0xa1a bit2
- **Reason**: 0x232a74 → 0x272d30 → 0x231b56 "Power key boot!"
- **Method**: = 1
- **Side effects**: judged a power-key boot

## #39

- **Target**: PMIC reg 0xc8e
- **Reason**: "[PMIC ERROR]NO EFUSE!!" loop 0x206156
- **Method**: 0x1000 (stub)
- **Side effects**: the FG calibration value is fake

## #40

- **Target**: PMIC reg 0x546 bit3
- **Reason**: 0x2350d8 busy polling
- **Method**: 0 on read
- **Side effects**: (none recorded)

## #41

- **Target**: topckgen frequency meter 0x10000220/0x224
- **Reason**: FUN_0020dfd8
- **Method**: start bit cleared automatically, result 0x400 (=26 MHz)
- **Side effects**: 26 MHz whatever clock is selected

## #42~#44, #48~#49

- **Target**: DRAMC NAO (0x10234xxx/0x10244xxx)
- **Reason**: FUN_00221014/002210cc/00220d90, 0x2136fa
- **Method**: +0x88 response bit, +0x120 done, +0x170=8, +0x80 bit2, +0x54 bit0
- **Side effects**: MRW/MRR/test engine complete at once

## #43

- **Target**: 4 GiB DRAM mapping
- **Reason**: rank 2×2 GB
- **Method**: 0x40000000~0x13fffffff flat RAM
- **Side effects**: no DRAM PHY behaviour

## #45

- **Target**: LPDDR4X mode registers
- **Reason**: check_qvl (dramc_top.c:1626), table 0x251f50
- **Method**: MR5=0x01 (Samsung), MR8=0x10 (upper 16 bits of NAO+0x8c)
- **Side effects**: the 4 GB Samsung entry is selected

## #46

- **Target**: eMMC CID
- **Reason**: entry 3 of table 0x251f50
- **Method**: the device identity (MID 0x15, CBX 01, OID 00, PNM) is not written into the emulator source; at emulator init it is read from the 3rd entry of the preloader's own eMMC+LPDDR4X table (memory 0x252060, 9 bytes) and used as the CID
- **Side effects**: the real part name of this unit is unknown

## #47

- **Target**: code patch 0x213dcc
- **Reason**: rank1 RX calibration sweep (success=0)
- **Method**: `movs r0,#0; bx lr`
- **Side effects**: no calibration result

## #50~#53

- **Target**: DDRPHY NAO/AO status bits
- **Reason**: FUN_00210cc8, 0x20d432, 0x20d994
- **Method**: 0x10236510 b2, 0x10236010 b16/17, all of 0x109470b0
- **Side effects**: (none recorded)

## #54

- **Target**: eFuse controller 0x11c10000 (not in the DTB)
- **Reason**: literal at 0x242dd4, "[EFUSE] Start Check"
- **Method**: bit0=ready
- **Side effects**: (none recorded)

## #55

- **Target**: DXCC LCS/OTP
- **Reason**: FUN_00240f6c, 0x2412fc
- **Method**: +0xabc=1, +0xad4=5 (Secure), OTP[10]=0x30000
- **Side effects**: reports life cycle 5

## #56

- **Target**: TRNG 0x1020f000
- **Reason**: 0x240f24
- **Method**: bit31=ready, data 0
- **Side effects**: no entropy

## #57

- **Target**: RPMB
- **Reason**: 0x2283xx RPMB counter read
- **Method**: JEDEC frame when EXT_CSD[179]&7==3, no MAC check
- **Side effects**: no key

## #58

- **Target**: keypad KP_MEM1..5
- **Reason**: the normal path of FUN_002263a4
- **Method**: 0xffff (nothing pressed)
- **Side effects**: (none recorded)

## #59

- **Target**: code patch 0x227e62
- **Reason**: the SSPM firmware is not in the AP/BL package
- **Method**: SSPM load-failure branch → success path (0x22804c)
- **Side effects**: SSPM not running

## #60

- **Target**: gz1/gz2 partitions
- **Reason**: "[GZINIT] gz1 part. ATF load fail" is fatal
- **Method**: copy of tee-verified.img
- **Side effects**: the GZ image is not in the package

## #61

- **Target**: code patch 0x2305e2
- **Reason**: the log buffer (20 slots) overwrites the partition table (0x78ea4)
- **Method**: header sector copy length 0x200→0
- **Side effects**: no header kept

## #62

- **Target**: code patch 0x23648c/0x236492
- **Reason**: on NS-CHIP there is no heap reset call and free is an empty function
- **Method**: sec heap 0x10c020/4 KiB → 0x400000/128 KiB
- **Side effects**: (none recorded)

## #63

- **Target**: EXT_CSD[168] RPMB_SIZE_MULT
- **Reason**: FUN_00224ce8 requires RPMB size ≥ 0x20000 (otherwise it crashes on a bad %s)
- **Method**: 0x20 (4 MiB)
- **Side effects**: (none recorded)

## #64

- **Target**: chipid@0x08000000
- **Reason**: read by the boot-tag builder 0x224ef8. The hw_code of this SoC cannot be derived from the image
- **Method**: shadow block, value 0
- **Side effects**: the hw_code LK prints is 0

## #65

- **Target**: AArch32→AArch64 handoff
- **Reason**: FUN_00227a10: RVBAR write + RMR(AA64
- **Method**: a second AArch64 cortex-a55 (cpu1, created powered off). When cpu0 enters the WFI spin (0x226270), cpu1 is reset and started at RVBAR (the value at 0x0c53c900, here 0x48c03000), R0..R14 copied to X0..X14
- **Side effects**: RR) + WFI | QEMU cannot switch one CPU between AArch32 and AArch64

## #66

- **Target**: RAS error record registers
- **Reason**: BL31 accesses them at 0x48c26770; QEMU's minimal RAS makes them UNDEF
- **Method**: ERRSELR/ERXFR/ERXCTLR/ERXSTATUS/ERXADDR/ERXMISC0,1 defined RAZ/WI, ID_AA64PFR0.RAS=1
- **Side effects**: (none recorded)

## #67

- **Target**: cortex-a55 implementation-defined registers (crn=15)
- **Reason**: BL31 0x48c10d44..0x48c10d60 writes 0xf0 to c3_5 and polls c3_7[7:4]==0xf
- **Method**: all of opc1 0/6 stored RW, s3_0_c15_c3_7 mirrors c3_5
- **Side effects**: meaningless storage

## #68

- **Target**: MPIDR_EL1
- **Reason**: TEEGRIS looks the core up in the 8-entry table at 0x76a05cc8 (0x81000000, 0x81000100…) and does `b .` when absent
- **Method**: 0x81000000 (MT bit, Aff1=core)
- **Side effects**: (none recorded)

## #69

- **Target**: HACC 0x1000a104
- **Reason**: BL31 0x48c159d8
- **Method**: bit15=done
- **Side effects**: nothing computed

## #70

- **Target**: code patch 0x2249c0
- **Reason**: the gz1 partition has to be an ATF image, so the GZ sentinel ("ZGoN") is not set; then a GZ tag is added to the boot tags and the BL33 entry point becomes the GZ hypervisor (0x7ee00000, not provided)
- **Method**: `movs r0,#0; bx lr` ("GZ not used")
- **Side effects**: no GZ

## #71

- **Target**: GICv3
- **Reason**: LK accesses ICC_SRE (0x4825aad8)
- **Method**: arm-gicv3, 2 CPUs, distributor 0x0c000000 / redistributor 0x0c040000, security extensions on
- **Side effects**: only #75/#76 below are wired as interrupt sources

## #72

- **Target**: DXCC +0xa78/+0xa7c
- **Reason**: TEEGRIS udelay loop 0x76a4af10
- **Method**: 13 MHz 64-bit free-running counter
- **Side effects**: frequency unknown

## #73

- **Target**: AUXADC DAT0..15 (+0x14+4*ch)
- **Reason**: LK adc_api "wait for channel[6] ready"
- **Method**: bit12=ready
- **Side effects**: value 0

## #74

- **Target**: MSDC: CMD8(0x1aa)/CMD55/ACMD41/CMD5
- **Reason**: eMMC does not answer SD probes; if it answers, LK takes the SD path and fails
- **Method**: command timeout (INT bit9)
- **Side effects**: (none recorded)

## #75

- **Target**: MSDC0 IRQ → GIC SPI 99
- **Reason**: DTB interrupts <0 0x63 4>
- **Method**: level = INT & INTEN
- **Side effects**: switched on by the environment variable BOOTWEAVER_MSDC_IRQ

## #76

- **Target**: APXGPT 1..5 timers + IRQ (SPI 211)
- **Reason**: the LK scheduler tick = GPT5 (CMP 0x147 @32k = 10 ms)
- **Method**: CON/CLK/CNT/CMP, CLK bit4=32.768 kHz, one-shot/repeat, IRQSTA/ACK
- **Side effects**: BOOTWEAVER_TICK_SLOW lengthens the tick period

## #77

- **Target**: CPU affinity
- **Reason**: GICD_IROUTER=0 → affinity 0
- **Method**: cpu1 mp-affinity 0, cpu0 0x100
- **Side effects**: (none recorded)

## #78

- **Target**: MSDC descriptor DMA
- **Reason**: LK's DMA_SA was a GPD address, and the basic-mode model overwrote the descriptor and LK's event object (the cause of the timer/ISR crash)
- **Method**: DMA_CTRL bit8: copy by following the GPD (+BD chain), clear HWO
- **Side effects**: (none recorded)

## #79

- **Target**: UART LSR
- **Reason**: LK putc 0x48292d0a
- **Method**: 0x60 (THRE|TEMT)
- **Side effects**: (none recorded)

## #80

- **Target**: code patch 0x230da8
- **Reason**: keeps the preloader/LK log without a key press. With a key press (BOOTWEAVER_LOG_KEY), LK reads the home key and goes to another mode
- **Method**: `cbnz r0,0x230dba` → `b 0x230dc4` (skips the branch that turns the UART log off)
- **Side effects**: (none recorded)

## #81

- **Target**: PIT partition
- **Reason**: LK `get_pit_partinfo_byname` reads the partition "pit" and checks its magic (0x48254128). Without it: "emergency download"
- **Method**: `pit` in the GPT (16 KiB, Odin PIT: magic 0x12349876 + 132-byte entries, names in both upper and lower case)
- **Side effects**: only the start/size of an entry reflect the GPT; the other fields are guesses

## #82

- **Target**: additional partitions
- **Reason**: "partition not found" in the LK strings/log
- **Method**: `boot`, `dtbo`, `vbmeta`, `vbmeta_system`, `recovery`, `misc` (AP images), `param`, `up_param`, `efuse` (BL images, lz4 unpacked); the other partitions LK looks up by name (persistent/efs/steady/seccfg/proinfo/nvram/expdb/frp/metadata/prism/optics/hidden/cache/carrier/odm/vendor_boot/para/tzar/spmfw/audio/sec1/cam_vpu1/md1img/logo/nvcfg/nvdata/boot_para/btd/super/userdata) are empty partitions filled with 0
- **Side effects**: empty partition = content unknown

## #83

- **Target**: BOOTWEAVER_LOG_KEY
- **Reason**: pmic 0x2a bit3
- **Method**: an empty string means "no key pressed" (before, an empty value also counted as pressed and LK read `Key : VOL_DN`)
- **Side effects**: the three GPIO DIN/ADC/SPMI bypasses tried earlier were symptoms of this bug and were reverted

## #84

- **Target**: cpu1 power_state
- **Reason**: for a CPU created with start-powered-off, `arm_cpu_has_work()` is always false while PSCI_OFF → it never wakes from LK's first WFI (idle thread) and the scheduler tick dies (GPT5 IRQ not consumed after the 19th). This was the real cause of "LK stops after the logo"
- **Method**: set to `PSCI_ON` at start
- **Side effects**: (none recorded)

## #85

- **Target**: speed-up of the GPT 13 MHz counter
- **Reason**: the 32-bit sped-up counter wraps every 4.3 s / speed-up factor
- **Method**: BOOTWEAVER_TIME_SCALE set to 1 at the handoff
- **Side effects**: waits in the preloader stage still use the speed-up

## #86

- **Target**: MSDC0 IRQ (SPI 99) always wired
- **Reason**: LK `msdc_lk_intr_wait` waits for this interrupt (without it: DMA data error)
- **Method**: confirmed in the emulator source - the MSDC0 interrupt line is wired to `qdev_get_gpio_in(gic, 99)` (GIC SPI 99) and its level kept at `INT & INTEN` (the same wiring as #75)
- **Side effects**: (none recorded)

## #87

- **Target**: PMIC AUXADC result registers
- **Reason**: preloader "pmic_get_auxadc_value Time out"
- **Method**: 12 registers such as 0x10b0: bit15=ready, ch0 (BATADC) raw 20800 = 4.0 V
- **Side effects**: other channels 0

## #88

- **Target**: LK runtime code patch
- **Reason**: the LK boot-mode dispatcher gets 9 (battery/charger input not modelled)
- **Method**: virtual-time polling checks the original bytes in LK memory, then patches (BOOTWEAVER_LK_PATCHES). 0x4822b9b4: boot mode 9 (LOW_POWER_OFF_CHARGING) → 0
- **Side effects**: with mode 0, LK still goes to Odin → this patch was not the cause; off by default

## #89

- **Target**: 0x482c798a (oem img authentication FUN_482c794c)
- **Reason**: digest compare 0x7021 → overlay dtb not initialised → `sec_check_download=7` → Odin
- **Method**: `cbz r0,pass` → `b pass`
- **Side effects**: Samsung signature material cannot be reproduced

## #90

- **Target**: 0x482b9510/12 (`avb_safe_memcmp`)
- **Reason**: LK's SHA is SMC 0x8200010b~f → BL31 → DXCC hardware, and the DXCC model only does the handshake, so every digest is wrong (`avb_vbmeta_image.c:207 Hash does not match`)
- **Method**: `movs r0,#0; bx lr`
- **Side effects**: every AVB digest / signature padding comparison neutralised

## #91

- **Target**: 0x482861a0
- **Reason**: prism/optics are judged CUSTOM, so the state is red → download mode. red=3 confirmed in the state-name jump table (0x48285fa6)
- **Method**: `beq red_state_warning` → nop (boot state value 3 = red)
- **Side effects**: boot continues in the red state

## #92

- **Target**: 0x482928d2, 0x482928e8 (SPM firmware loader)
- **Reason**: the spmfw partition is not in the firmware → no SBC certificate container (0x6003) → red_state_warning
- **Method**: `bne cert_vfy_fail` nop at both places
- **Side effects**: continues without SPM firmware (affects power management only)

## #93

- **Target**: 0x482537e4 (SECURE CHECK error screen)
- **Reason**: md1img is missing, so the modem loader calls this function → shows secure_error.jpg and waits forever for key 8
- **Method**: `push {r4,lr}` → `bx lr`
- **Side effects**: continues without the modem

## #94 → #101

- **Target**: INFRACFG_AO bus protect
- **Reason**: code and register dumps of LK (0x482197d0: writes 0x80 to 0x12a0 and polls 0x1228 bit7) and kernel clk-mt6833-pg.c (VDE: SET 0x2d4, STA1 0x2ec)
- **Method**: a SET write → STA bit set at once, a SET+4 (CLR) write → cleared. Groups: 0x2a0→0x228, 0xb84→0xb90, 0x2a8→0x258, 0x2d4→0x2ec, 0x714→0x724, 0xdcc→0xdd8
- **Side effects**: the SET/CLR offsets of some groups are **guessed** from the EN+4/EN+8 pattern

## #95 → #103

- **Target**: SPM PWR_STATUS/2ND (0x1000616c/0x10006170)
- **Reason**: the LK modem power-off loop (bit0 polling), kernel spm_mtcmos_ctrl_*_pwr
- **Method**: after the handoff, bit k = PWR_ON (bit2) and PWR_ON_2ND (bit3) of PWR_CON[0x300+4k]. Before the handoff, the previous all-ones
- **Side effects**: the mapping of bit k to a register is confirmed only for MD1 (bit0); the rest is guessed

## #96

- **Target**: read of 0x0c53a840
- **Reason**: BL31 0x48c0c5f4 waits with `ldr w0,[0x0c53a840]; cmp w0,#0xc001; b.ne` (kernel-jump SMC handling)
- **Method**: 0xc001
- **Side effects**: the constant is the only evidence

## #97

- **Target**: CPU creation order
- **Reason**: BL31 sets the group/secure PPIs only for frame 0, by MPIDR (Aff0=0) as core 0. Frame 1 has IGROUPR0=0 (every PPI secure), so the kernel cannot enable the NS physical timer PPI (30): no tick, and after init_heavy_tlb it idles forever (confirmed by reading the GIC registers directly with gdb)
- **Method**: create the AArch64 CPU first (QEMU cpu index 0 = GIC CPU 0 = redistributor frame 0)
- **Side effects**: the preloader AArch32 CPU is index 1

## #98

- **Target**: SPM CPU_PWR_STATUS 0x10006174
- **Reason**: kernel PSCI CPU_ON → BL31 polls at 0x48c13100 until the core bit (mask 2) is set
- **Method**: 0xffffffff
- **Side effects**: (none recorded)

## #99

- **Target**: PMIC HWCID (pwrap register 0x8)
- **Reason**: kernel mt6358_probe: accepts only upper bytes 0x57/58/59/66/90, otherwise a NULL dereference on the error path (irq_domain_remove)
- **Method**: 0x5900 after the handoff
- **Side effects**: the lower (revision) byte is unknown = 0

## #100

- **Target**: `sspm_ipi_timeout_cb` 0xffffff80087cef24
- **Reason**: no SSPM firmware, so the PMIC regmap IPI times out → AEE + `kernel BUG at sspm_ipi_timeout_cb.c:61` → panic → PSCI reset
- **Method**: first instruction `ret`
- **Side effects**: (none recorded)

## #102

- **Target**: reads of SPM *_PWR_CON (0x10006300~3ff)
- **Reason**: clk-mt6833-pg.c: sets bit8 then waits for bit12; clears it then waits for the clear
- **Method**: ACK bits[15:12] = PDN bits[11:8]
- **Side effects**: applied to every domain at once

## #104

- **Target**: the two BUG branches of `read_all_tc_temperature` 0xffffff8008a354f8
- **Reason**: the LVTS thermal sensor is not modelled (raw value 0) → after 20 retries `kernel BUG at mtk_ts_cpu_noBank.c:1625`
- **Method**: branch to the function epilogue
- **Side effects**: temperature values are meaningless

## #105

- **Target**: `mtk_ipi_send_compl` 0xffffff80085c6188
- **Reason**: a 2 s timeout per PMIC register makes pid 1 extremely slow. At first it failed at once with -6, but then the PMIC regulators were not registered and `ERR_PTR(-EPROBE_DEFER)` dereference Oopses repeated in eem/pbm, so it was changed to success
- **Method**: `mov w0,wzr; ret` (returns success at once)
- **Side effects**: PMIC read values are garbage

## #106

- **Target**: `find_panel_ext` 0xffffff80086c28c0
- **Reason**: no LCM (LK: islcmfound=0, lcdtype=0) → the Samsung panel list is corrupted → garbage pointer dereference
- **Method**: `mov x0,xzr; ret`
- **Side effects**: no panel

## #107

- **Target**: `mtk_dsi_probe` 0xffffff80086a133c
- **Reason**: the panel re-probe repeats every 10 ms and fills the pstore ring (256 KiB) in a few hundred ms
- **Method**: `movn w0,#18; ret` (-ENODEV)
- **Side effects**: no display

## #108

- **Target**: `eem_probe` 0xffffff8008737a40
- **Reason**: `regulator_set_mode(ERR_PTR(-EPROBE_DEFER)+0x50)` Oops
- **Method**: -ENODEV
- **Side effects**: no EEM (CPU voltage tuning)

## #109

- **Target**: kernel `psci_cpu_boot` 0xffffff80080903b8 (physical 0x400903f6)
- **Reason**: QEMU has only 2 CPUs but the DT has 8: BL31 returns INVALID_PARAMS to CPU_ON, and the PPM hotplug thread prints `psci: failed to boot CPUn (-22)` thousands of times per second, shrinking the pstore ring to one second's worth and occupying the single TCG thread
- **Method**: `mov w20,w0` → `mov w20,wzr` (reports CPU_ON as successful)
- **Side effects**: the core does not come up and the kernel gives up on its own timeout

## #110

- **Target**: MSDC `DMA_SA_H4B` (0x8c) and the H4 bits of GPD/BD
- **Reason**: the kernel msdc driver uses buffers above 4 GiB. EXT_CSD (CMD8) was written to 0x128ee800 (not RAM), so SEC_COUNT was 0 → `mmcblk0: ... 0 B`, no partitions. 0x8c was found by logging the register writes that appear only in the kernel stage (`BOOTWEAVER_MSDC_TRACE2`)
- **Method**: 36-bit DMA address: GPD address = (H4<<32)|DMA_SA, PTR_H4 (bits 31:28) and NEXT_H4 (27:24) of GPD/BD applied, the basic DMA path the same
- **Side effects**: LK writes all upper bits as 0, so it is unaffected

## #111

- **Target**: eMMC CSD/EXT_CSD write groups
- **Reason**: the Samsung `add_partition` check `Start 0x7800 of disk mmcblk0 not write group aligned` (the unit was 16 MiB)
- **Method**: CSD ERASE_GRP_SIZE/MULT/WP_GRP_SIZE 0x1f → 0, EXT_CSD[224]=[221]=1
- **Side effects**: (none recorded)

## #112

- **Target**: eMMC CMD30/CMD31 (write-protect query)
- **Reason**: every partition add reads CMD31 by PIO and gets `msdc0 -> XXX PIO Data Timeout: CMD<31>` → `mmcblk0: pN could not be added: 5`
- **Method**: answers 4/8 bytes of 0
- **Side effects**: no protected group

## #113

- **Target**: eMMC CMD35/36/38 (erase)
- **Reason**: init tries to BLKDISCARD metadata. But the kernel mmc core ends with EINVAL before sending the command (cause undetermined), so this model is not used at present
- **Method**: the range is zeroed in the image (not saved to disk)
- **Side effects**: (none recorded)

## #114

- **Target**: kernel `cfq_completed_request` 0xffffff8008505540
- **Reason**: when the request that read metadata completes, the CFQ queue pointer is NULL (`Unable to handle kernel NULL pointer dereference at virtual address 000000b8`, mmcqd/0 Oops). A hook for I/O scheduler statistics
- **Method**: first instruction `ret`
- **Side effects**: (none recorded)

## #116

- **Target**: eMMC image mapping
- **Reason**: an 8 GB image cannot be copied into RAM; writes in the LK stage are not kept on disk
- **Method**: `MAP_PRIVATE|MAP_NORESERVE` mmap (an image of several GB); writes after the handoff are applied to the image (`emmc_write_done`)
- **Side effects**: writes persist only inside the process (the file is unchanged)

## #117

- **Target**: kernel `cfq_put_request` 0xffffff8008506064
- **Reason**: the I/O scheduler (CFQ) statistics/queue pointer is NULL, so the completion path dereferences NULL
- **Method**: first instruction `ret`
- **Side effects**: CFQ statistics missing

## #118

- **Target**: kernel `cfq_set_request` 0xffffff8008505d50
- **Reason**: the same reason (reported as an elv data allocation failure per request → only a `__get_request: request aux data allocation failed` warning remains and I/O proceeds)
- **Method**: `movn w0,#11; ret` (-ENOMEM)
- **Side effects**: a warning line per request

## #119

- **Target**: MSDC DMA once per command
- **Reason**: cause 1 above (repeated execution)
- **Method**: `rd_dma_done` flag: descriptor DMA runs only once per command
- **Side effects**: (none recorded)

## #120

- **Target**: MSDC `DMA_CTRL.START` / basic-DMA length / GPD HWO
- **Reason**: causes 1~3 above. Confirmed with `BOOTWEAVER_MSDC_TRACE6` (write order of 0x10/0x14/0x8c~0xa8): the kernel writes an RMW that includes START without updating DMA_SA, like `0x9c=2; 0x98=0x6403`
- **Method**: ① START is a write-1 pulse: bit0 removed from the stored and read value (raw register store included); with no data command yet it is remembered in `dma_armed` and run when the command arrives ② basic DMA transfers only `min(DMA_LEN, remaining length)` per START and continues in order ③ a GPD is processed only when HWO=1
- **Side effects**: matches the START behaviour of real hardware

## #121

- **Target**: LK `FUN_482b422c` (AVB ops get_device_unlocked) 0x482b424c
- **Reason**: seccfg is zero-filled, so lock_state reads as 2 (locked) and the cmdline says `device_state=locked`. The function computes `unlocked = !(lock_state ∈ {1,2,4})`
- **Method**: `ldr r2,[sp,#4]` (019a) → `movs r2,#3` (0322): lock_state becomes LKS_UNLOCK
- **Side effects**: seccfg itself is unchanged (its hash is bound to a hardware key); the `[AVB20] lock_state = 0x2` log line is still printed

## #122

- **Target**: LK `FUN_48286208` (boot state → cmdline string) TBB table 0x4828621a
- **Reason**: LK's state is RED (3) because the prism/optics signature check failed. Table: state 0 green, 1 yellow, 2 orange, 3 red → branches `14 02 0e 08`. The kernel cmdline becomes `verifiedbootstate=orange`
- **Method**: the state 3 (red) entry `08` → `0e` (the orange branch)
- **Side effects**: LK's internal state stays red (the warning screen is skipped by #91); init then tolerates dm-verity errors

## #123

- **Target**: kernel `softdog_fire` 0xffffff8008c88990 (PA 0x40c88990)
- **Reason**: userspace arms softdog with a 600 s margin and nobody pings it, so it panics with `Software Watchdog Timer expired` at ~13 min
- **Method**: the first instruction of the panic path branches to a normal return
- **Side effects**: watchdog neutralised

## #124

- **Target**: `/vendor/etc/init/teegris_v4.rc` (vendor block 7261)
- **Reason**: there is no TEEGRIS, so tzdaemon dies with status 1 and init waits forever in `on post-fs`
- **Method**: `wait_for_prop vendor.tz*daemon Ready` → `setprop … Ready` (same length), `write /proc/iccc_ready 1` commented out
- **Side effects**: TEE region stubbed (user instruction)

## #125

- **Target**: LK's veritymode string selection - PC-relative literals 0x482b50b0, 0x482b50c0 (they pointed at "enforcing")
- **Reason**: hash tree mismatch after the vendor modification
- **Method**: only the lower halfword of the two literals is changed (0x0348→0x0380, 0x0326→0x035e) so they point at the "logging" string LK already has (0x48325368) - no string in the emulator source
- **Side effects**: the vbmeta HASHTREE_DISABLED flag is not possible, because LK then waits forever for a key after `authinfo vbmeta`

## #126

- **Target**: kernel dm-verity corruption handler 0xffffff8008caed4c (PA 0x40caed4c)
- **Reason**: Samsung verity does `panic("dmv corrupt")` whatever the mode; the modified rc/fstab blocks are restored by FEC (RS(255,253), corrects up to 1 error), so an unused block of the same stripe (interval 470/474 blocks, `/etc/recovery-resource.dat`) is corrupted to defeat FEC
- **Method**: `mov w0,wzr; ret`
- **Side effects**: **corrupted data passes silently** (real corruption is hidden too - how #130 was found)

## #127

- **Target**: the userdata line of `/vendor/etc/fstab.emmc` (the file init actually reads; `mount_all --late` takes no argument)
- **Reason**: the real line requires a metadata encryption key made by keymaster/TEE; vold cannot format or unlock userdata, so `Rebooting into recovery`
- **Method**: `f2fs`→`ext4`, options and flags replaced at the same length (`fileencryption`/`keydirectory` removed)
- **Side effects**: an unencrypted /data

## #128

- **Target**: userdata partition
- **Reason**: fstab has no `formattable`, so an empty partition fails to mount
- **Method**: a host `mke2fs -t ext4` 2 GiB image written in advance (`mk8.sh`)
- **Side effects**: (none recorded)

## #129

- **Target**: kernel `idletime_get` 0xffffff80086baed4 (PA 0x406baed4)
- **Reason**: the getter of the debugfs attribute the `mtkPowerAIDL` HAL reads dereferences `+0x340` of the MTK idle driver's global object (never created)
- **Method**: `str xzr,[x1]; mov w0,wzr; ret`
- **Side effects**: no SPM/MCUSYS idle statistics

## #130

- **Target**: MSDC write path
- **Reason**: `BLK_NUM` is only an upper bound, but the model waited until that much had gathered and wrote it at once → with less, the command never ended and **data was lost**: the ART APEX apexd unpacked into `/data` had 33 zero blocks (3833–3839, 4070–4095), so zygote kept dying on a NULL dereference in `libart!Mutex::ExclusiveLock`
- **Method**: on every START the **bytes actually moved** are written at once at the command's current position; the write state is cleared on the next data command / CMD12 (only RPMB keeps the old way)
- **Side effects**: without clearing the write state, the START of the next read is taken for a write and LK falls into Odin download mode (`sec_check_download: 7`)
