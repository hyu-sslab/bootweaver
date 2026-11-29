[bootweaver] Put firmware here:
  .zip / BL_*.tar.md5 / AP_*.tar.md5   (or already extracted sboot.bin / boot.img / super.img)

If the environment is not set up yet, run once:  /bootweaver:init   (about 18 minutes)

Then, in Claude Code:
  /bootweaver:start                          (default goal: early-kernel)
  /bootweaver:start bootloader               (bootloader chain only)
  /bootweaver:start early-kernel --firmware <path>

- One command runs recognition, unpacking, analysis, build, the iteration loop and verification.
- Each firmware gets its own workspace under bootweaver/workspaces/<model>_<build>/.
- Running start again resumes where it stopped.
- Progress: /bootweaver:status    Reproduction artifact: /bootweaver:export
