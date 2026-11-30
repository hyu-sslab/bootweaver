# INPUT: example input slot table (SM-S921N)

> Reference input for the SM-S921N example. `/bootweaver:start` writes `INPUT.md` in each workspace. Values belong to
> this device and are not reused for other firmware; `EXPECTED_OUTPUT.txt` is the console observed on it, not a pass
> criterion.

| Slot | Value |
|---|---|
| model | SM-S921N |
| build | S921NKSUEDZDR |
| target | bootloader |
| bootloader_path | /path/to/<carved BL3 image> |
| has_super | unknown |
| has_super_evidence | unknown |
| arch | arm64 |
| arch_basis | emulator.c models an AArch64 CPU; `--detect-arch` output unknown |
| bl_surface | shell |
| soc_family | exynos |
| soc_family_evidence | Exynos 2400 (SM-S921N) |
