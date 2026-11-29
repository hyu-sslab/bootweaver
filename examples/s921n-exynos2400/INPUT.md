# INPUT: example input slot table (SM-S921N)

> Reference input for the SM-S921N example. `/bootweaver:start` writes `INPUT.md` in each workspace. Values belong to this device and are not reused for other firmware; `EXPECTED_OUTPUT.txt` is the console
> observed on it, not a pass criterion.

| Slot | Value |
|---|---|
| track | 1 |
| autonomous | true |
| model | SM-S921N |
| soc | Exynos 2400 (ARMv9) |
| build | S921NKSUEDZDR |
| target | A (help) |
| bl3_path | /path/to/<carved BL3 image> |
| workdir | /path/to/workdir |
| has_el3_guess | false |
| has_el2_guess | true |
| qemu_dir | ~/qemu-build/qemu-10.2.2 |
