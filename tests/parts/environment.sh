#!/usr/bin/env bash
# Environment scripts (clean_env.sh, qemu_source.sh, sync_emulator.sh, check_env.sh, setup_env.sh, purge_plugin_cache.sh)
# against a temporary HOME, a fake plugin cache and registry, a fake QEMU tree and fake sudo/apt-get/dpkg-query/pip3/ninja/curl.
# No real build and no network. The plugin scripts are copied so the real repository is never touched. python3 inside
# the isolation hides every installed package (-S), so the pip tests behave the same with or without capstone installed.
. "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"
hdr "environment scripts: init cleanup layers, environment manifest, QEMU tree restore, setup_env"

IC="$(mktemp -d "$ROOT/init_clean.XXXXXX")"
IC_PLUG="$IC/plug"
mkdir -p "$IC_PLUG/scripts/env" "$IC_PLUG/scripts/build" "$IC_PLUG/.claude-plugin" "$IC/bin" "$IC/tmp" "$IC/site"
for icf in env/purge_plugin_cache.sh env/purge_plugin_cache.py env/python.sh env/clean_env.sh build/qemu_source.sh env/check_env.sh env/setup_env.sh build/sync_emulator.sh env/platform.sh; do
    cp "$REPO/scripts/$icf" "$IC_PLUG/scripts/$icf"
done
printf '{"name":"bootweaver","version":"9.9.9"}\n' > "$IC_PLUG/.claude-plugin/plugin.json"
cp "$REPO/env_manifest.json" "$IC_PLUG/env_manifest.json"
printf '{"plugins":[{"name":"bootweaver","version":"9.9.9"}]}\n' > "$IC/reg.json"

IC_REV="$(jget "$IC_PLUG/env_manifest.json" env_revision)"
IC_VER="$(jget "$IC_PLUG/env_manifest.json" qemu_version)"
IC_OLD=$((IC_REV - 1))

# Isolation helpers: a fresh HOME per test and no variable of the caller leaks in.
ICH=""      # a new HOME for every test
ic() {
    env -u QEMU -u QEMU_ROOT -u QEMU_SRC -u QEMU_TARBALL -u QEMU_BUILD_ROOT -u ENV_MANIFEST -u ENV_STATE \
        -u CLEAN_MIN_AGE_SEC -u CURL_FORBID \
        HOME="$ICH" TMPDIR="$IC/tmp" BOOTWEAVER_TMP_DIRS="$IC/tmp" CACHE_ROOT="$IC/cache" REGISTRY="$IC/reg.json" \
        TRACE_DIR="$ICH/.bootweaver/traces" \
        PATH="$IC/bin:$PATH" PYTHONPATH="$IC/site${PYTHONPATH:+:$PYTHONPATH}" "$@"
}
ic_home() {   # <name>: create a new HOME and set ICH
    ICH="$IC/h_$1"; rm -rf "$ICH"; mkdir -p "$ICH"
    IC_BR="$ICH/qemu-build"; IC_ENV="$ICH/.bootweaver/env.json"; IC_WS="$IC/wsr_$1"
    rm -rf "$IC_WS"
}
ic_yes_no() { if eval "$1" >/dev/null 2>&1; then echo yes; else echo no; fi; }
ic_clean() { ic bash "$IC_PLUG/scripts/env/clean_env.sh" --workspaces-root "$IC_WS" "$@" 2>/dev/null; }

ic_tree() {   # <root> <version> <revision> <state> <has build output 1/0>
    local d="$1/qemu-$2"; mkdir -p "$d/build"
    printf '{"created_by":"bootweaver","state":"%s","env_revision":%s,"qemu_version":"%s","plugin_version":"9.9.9","created_at":"t"}\n' \
        "$4" "$3" "$2" > "$d/.bootweaver_created"
    if [ "$5" = 1 ]; then
        printf '#!/bin/sh\necho "QEMU emulator version %s"\n' "$2" > "$d/build/qemu-system-aarch64"
        chmod +x "$d/build/qemu-system-aarch64"
    fi
    printf 'source\n' > "$d/README"
}
ic_envjson() {   # <path> <revision> <version> <created_by> <pip_installed JSON>
    mkdir -p "$(dirname "$1")"
    printf '{"created_by":"%s","env_revision":%s,"qemu_version":"%s","pip_installed":%s}\n' "$4" "$2" "$3" "${5:-[]}" > "$1"
}
ic_tarball() {   # <root> <version> <marker 1 = sidecar>
    mkdir -p "$1"; printf 'tar-bytes-%s' "$2" > "$1/qemu-$2.tar.xz"
    [ "$3" = 1 ] && : > "$1/qemu-$2.tar.xz.bootweaver_created"
    return 0
}
ic_snap() {   # snapshot of the names and contents of folders
    local d
    for d in "$@"; do
        [ -e "$d" ] || { echo "(missing $d)"; continue; }
        [ -f "$d" ] && { echo "(file $d)"; cksum < "$d"; continue; }
        ( cd "$d" && find . | LC_ALL=C sort && find . -type f | LC_ALL=C sort | while IFS= read -r icfile; do cksum < "$icfile"; done )
    done | cksum
}
ic_old() { touch -t 202001010000 "$@"; }

# Fake tools: pip3 (creates a dist-info on PYTHONPATH), sudo, apt-get, curl, ninja.
cat > "$IC/bin/pip3" <<EOF
#!/usr/bin/env bash
echo "\$@" >> "$IC/pip.log"
case "\$1" in
  install)
    mkdir -p "$IC/site/capstone-5.0.9.dist-info"
    printf 'Metadata-Version: 2.1\nName: capstone\nVersion: 5.0.9\n' > "$IC/site/capstone-5.0.9.dist-info/METADATA"
    printf '__version__ = "5.0.9"\n' > "$IC/site/capstone.py" ;;
esac
exit 0
EOF
# Fake sudo: passwordless by default. With FAKE_SUDO_PASSWORD=1 `sudo -n` fails at once like the real one,
# and a call without -n (which would wait for a password in the background) leaves PROMPTED and fails
# so the test never hangs. Every call is logged to sudo.log.
cat > "$IC/bin/sudo" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$IC/sudo.log"
if [ -n "\${FAKE_SUDO_PASSWORD:-}" ]; then
  [ "\$1" = "-n" ] && { echo "sudo: a password is required" >&2; exit 1; }
  echo "PROMPTED" >> "$IC/sudo.log"; exit 1
fi
[ "\$1" = "-n" ] && shift
exec "\$@"
EOF
# Fake apt-get records its calls (to see whether an install started).
cat > "$IC/bin/apt-get" <<EOF
#!/usr/bin/env bash
echo "\$@" >> "$IC/apt.log"
exit 0
EOF
# Fake dpkg-query: "not installed" by default; everything installed with FAKE_APT_INSTALLED=1.
cat > "$IC/bin/dpkg-query" <<EOF
#!/usr/bin/env bash
[ -n "\${FAKE_APT_INSTALLED:-}" ] && { printf 'install ok installed'; exit 0; }
echo "dpkg-query: no packages found matching the given name" >&2; exit 1
EOF
cat > "$IC/bin/ninja" <<'EOF'
#!/usr/bin/env bash
printf '#!/bin/sh\necho "QEMU emulator version 10.2.2"\n' > qemu-system-aarch64
chmod +x qemu-system-aarch64
EOF
# Fake curl writes the fake tarball to -o <file>; with CURL_FORBID it fails because it must not be called.
cat > "$IC/bin/curl" <<EOF
#!/usr/bin/env bash
echo "curl \$@" >> "$IC/curl.log"
[ -n "\${CURL_FORBID:-}" ] && { echo "curl must not be called" >&2; exit 99; }
out=""; while [ \$# -gt 0 ]; do [ "\$1" = "-o" ] && out="\$2"; shift; done
cp "$IC/qemu-$IC_VER.tar.xz" "\$out"
EOF
# python3 without any installed package: only the standard library and the fake site folder are visible.
printf '#!/usr/bin/env bash\nexec "%s" -S "$@"\n' "$(command -v python3)" > "$IC/bin/python3"
chmod +x "$IC/bin/"*

# Fake pristine tarball (structure only, not real QEMU): the tree is named qemu-<version>.
mkdir -p "$IC/fx/qemu-$IC_VER/hw/arm"
printf 'virt pristine\n' > "$IC/fx/qemu-$IC_VER/hw/arm/virt.c"
printf 'meson pristine\n' > "$IC/fx/qemu-$IC_VER/hw/arm/meson.build"
printf '#!/bin/sh\n: > build.ninja\n' > "$IC/fx/qemu-$IC_VER/configure"; chmod +x "$IC/fx/qemu-$IC_VER/configure"
if command -v xz >/dev/null 2>&1; then
    tar -C "$IC/fx" -cJf "$IC/qemu-$IC_VER.tar.xz" "qemu-$IC_VER"
else
    tar -C "$IC/fx" -cf "$IC/qemu-$IC_VER.tar.xz" "qemu-$IC_VER"
fi

hdr "environment manifest (env_manifest.json)"
ICM="$REPO/env_manifest.json"
chk "env_revision is an integer of at least 1" "$(jeval "$ICM" 'isinstance(d["env_revision"], int) and d["env_revision"] >= 1')" "True"
chk "the QEMU version is 10.2.2"           "$(jget "$ICM" qemu_version)" "10.2.2"
# A manifest tool that check_env.sh does not check would make requirement and check drift apart.
ICDRIFT=""
for ict in $(jeval "$ICM" '" ".join(c for x in d["tools"] for c in x["any_of"])'); do
    grep -q "$ict" "$REPO/scripts/env/check_env.sh" || ICDRIFT="$ICDRIFT $ict"
done
chk "every tool of the manifest is checked by check_env.sh" "${ICDRIFT:-none}" "none"

hdr "L1 plugin cache: old versions deleted, the latest kept, pycache removed"
ic_home l1
mkdir -p "$IC/cache/mk/bootweaver"/{0.2.0,0.17.0,9.9.9} "$IC/cache/other-plugin/1.0.0" "$IC_PLUG/scripts/__pycache__"
printf 'old' > "$IC/cache/mk/bootweaver/0.2.0/x"; printf 'older' > "$IC/cache/mk/bootweaver/0.17.0/x"
printf 'new' > "$IC/cache/mk/bootweaver/9.9.9/x"; printf 'pyc' > "$IC_PLUG/scripts/__pycache__/a.pyc"
ICJ="$(ic_clean --layers L1)"; ICRC=$?
chk "L1: exit code 0 when the session runs the latest version"        "$ICRC" "0"
chk "L1: the two old version folders are deleted"          "$(ic_yes_no "[ ! -d '$IC/cache/mk/bootweaver/0.2.0' ] && [ ! -d '$IC/cache/mk/bootweaver/0.17.0' ]")" "yes"
chk "L1: the latest stays"                       "$(ic_yes_no "[ -d '$IC/cache/mk/bootweaver/9.9.9' ]")" "yes"
chk "L1: other plugins are untouched"     "$(ic_yes_no "[ -d '$IC/cache/other-plugin/1.0.0' ]")" "yes"

# When the session runs an old version it stops after L1 (deleting the cache does not change what is loaded).
ic_home l1stop
mkdir -p "$IC/cache/mk/bootweaver/0.17.0"; ic_tree "$IC_BR" "$IC_VER" "$IC_OLD" built 1
printf '{"plugins":[{"name":"bootweaver","version":"0.17.0"}]}\n' > "$IC/reg.json"
ICJ="$(ic_clean)"; ICRC=$?
chk "an old session version exits 1"         "$ICRC" "1"
chk "  needs_restart is set and it stops at L1"  "$(echo "$ICJ" | jeval - 'd["needs_restart"] and d["layers"]==["L1"]')" "True"
chk "  stopping leaves the stale QEMU tree alone" "$(ic_yes_no "[ -d '$IC_BR/qemu-$IC_VER' ]")" "yes"
printf '{"plugins":[{"name":"bootweaver","version":"9.9.9"}]}\n' > "$IC/reg.json"
rm -rf "$IC/cache"

hdr "L2 toolchain: only a manifest mismatch is deleted"
ic_home l2stale
ic_tree "$IC_BR" "$IC_VER" "$IC_OLD" built 1
ic_envjson "$IC_ENV" "$IC_OLD" "$IC_VER" bootweaver '["fakepkg"]'
ic_tarball "$IC_BR" "$IC_VER" 1
printf 'mine' > "$IC_BR/user_notes.txt"
: > "$IC/pip.log"
ICJ="$(ic_clean --layers L2)"
chk "a lower revision is judged stale"            "$(echo "$ICJ" | jeval - 'd["l2"]["status"]')" "stale"
chk "  a marked stale tree is deleted"        "$(ic_yes_no "[ ! -d '$IC_BR/qemu-$IC_VER' ]")" "yes"
chk "  a tarball of the same version is kept for reuse" "$(ic_yes_no "[ -f '$IC_BR/qemu-$IC_VER.tar.xz' ]")" "yes"
chk "  user files are untouched"                "$(cat "$IC_BR/user_notes.txt")" "mine"

ic_home l2ver
ic_tree "$IC_BR" "10.1.0" "$IC_REV" built 1; ic_tarball "$IC_BR" "10.1.0" 1
ic_tree "$IC_BR" "$IC_VER" "$IC_REV" built 1; ic_envjson "$IC_ENV" "$IC_REV" "$IC_VER" bootweaver
ICJ="$(ic_clean --layers L2)"
chk "an old tree of another QEMU version is deleted"       "$(ic_yes_no "[ ! -d '$IC_BR/qemu-10.1.0' ]")" "yes"
chk "  the tree of the required version stays"             "$(ic_yes_no "[ -x '$IC_BR/qemu-$IC_VER/build/qemu-system-aarch64' ]")" "yes"

ic_home l2ok
ic_tree "$IC_BR" "$IC_VER" "$IC_REV" built 1; ic_envjson "$IC_ENV" "$IC_REV" "$IC_VER" bootweaver
ICJ="$(ic_clean --layers L2)"
chk "a match with the manifest is ok"              "$(echo "$ICJ" | jeval - 'd["l2"]["status"]')" "ok"
chk "  no rebuild needed"                       "$(echo "$ICJ" | jeval - 'd["l2"]["rebuild_needed"]')" "False"

ic_home l2inc
ic_tree "$IC_BR" "$IC_VER" "$IC_REV" building 0
ICJ="$(ic_clean --layers L2)"
chk "an interrupted build of ours is resumed, not deleted" "$(echo "$ICJ" | jeval - 'd["l2"]["status"]')" "incomplete"

hdr "unmarked trees are never deleted, whatever the options"
ic_home nomark
mkdir -p "$IC_BR/qemu-$IC_VER/build"; printf 'users own\n' > "$IC_BR/qemu-$IC_VER/mine.c"
mkdir -p "$IC_BR/qemu-9.0.0"; printf 'x' > "$IC_BR/qemu-9.0.0/y"
ic_tarball "$IC_BR" "$IC_VER" 0
ic_envjson "$IC_ENV" "$IC_OLD" "$IC_VER" someone-else
for icflags in "" "--clean"; do
    ICJ="$(ic_clean $icflags --layers L2)"
    chk "an unmarked tree stays (${icflags:-default})" \
        "$(ic_yes_no "[ -f '$IC_BR/qemu-$IC_VER/mine.c' ] && [ -f '$IC_BR/qemu-9.0.0/y' ]")" "yes"
    chk "  someone else's env.json stays (${icflags:-default})"     "$(ic_yes_no "[ -f '$IC_ENV' ]")" "yes"
done
chk "  reported as skipped_no_marker" \
    "$(echo "$ICJ" | jeval - 'sorted(s["path"].rsplit("/",1)[1] for s in d["skipped_no_marker"])')" "['env.json', 'qemu-10.2.2', 'qemu-10.2.2.tar.xz', 'qemu-9.0.0']"
chk "  judged unmarked and the rebuild is blocked" \
    "$(echo "$ICJ" | jeval - 'd["l2"]["status"]=="unmarked" and d["l2"]["blocked_by_unmarked"]')" "True"

hdr "L3 temporary and derived files"
ic_home l3
mkdir -p "$ICH/.bootweaver/traces"
printf 'old' > "$IC/tmp/bootweaver_old.log"; ic_old "$IC/tmp/bootweaver_old.log"
printf 'new' > "$IC/tmp/bootweaver_new.log"
printf 'keep' > "$IC/tmp/unrelated.txt"
printf 't1' > "$ICH/.bootweaver/traces/run_1.log"; ic_old "$ICH/.bootweaver/traces/run_1.log"
printf 't2' > "$ICH/.bootweaver/traces/run_2.log"
printf 'n' > "$ICH/.bootweaver/traces/notes.txt"; ic_old "$ICH/.bootweaver/traces/notes.txt"
ICJ="$(ic_clean --layers L3)"
chk "default: only old temporary files are deleted"         "$(ic_yes_no "[ ! -e '$IC/tmp/bootweaver_old.log' ] && [ -e '$IC/tmp/bootweaver_new.log' ]")" "yes"
chk "  only old traces are deleted"              "$(ic_yes_no "[ ! -e '$ICH/.bootweaver/traces/run_1.log' ] && [ -e '$ICH/.bootweaver/traces/run_2.log' ]")" "yes"
rm -f "$IC/tmp/"*

hdr "L4 workspaces: report only by default, archive on --wipe-workspaces"
ic_home l4
mkdir -p "$IC_WS/../inbox" "$IC_WS/wsCurrent" "$IC_WS/wsNoMark" "$IC_WS/wsOld"
printf 'readme' > "$IC_WS/../inbox/README.txt"
printf '9.9.9\n' > "$IC_WS/wsCurrent/.bootweaver_version"
printf '0.1.0\n' > "$IC_WS/wsOld/.bootweaver_version"
printf 'log-a' > "$IC_WS/wsCurrent/JOURNAL.md"; printf 'log-b' > "$IC_WS/wsNoMark/JOURNAL.md"; printf 'log-c' > "$IC_WS/wsOld/JOURNAL.md"
ICJ="$(ic_clean --layers L4)"
chk "default: old-version and unmarked workspaces are reported"  "$(echo "$ICJ" | jeval - 'sorted(w["id"] for w in d["workspaces_old"])')" "['wsNoMark', 'wsOld']"
chk "  nothing is moved or deleted" \
    "$(ic_yes_no "[ -f '$IC_WS/wsCurrent/JOURNAL.md' ] && [ -f '$IC_WS/wsNoMark/JOURNAL.md' ] && [ -f '$IC_WS/wsOld/JOURNAL.md' ] && [ ! -d '$IC_WS/_archive' ]")" "yes"
ICJ="$(ic_clean --layers L4 --wipe-workspaces)"
chk "--wipe-workspaces: all three are archived"            "$(echo "$ICJ" | jeval - 'len(d["archived"])')" "3"
chk "  the contents are intact under _archive/<id>_<timestamp> (moved, not deleted)" \
    "$(cat "$IC_WS"/_archive/wsNoMark_*/JOURNAL.md "$IC_WS"/_archive/wsOld_*/JOURNAL.md "$IC_WS"/_archive/wsCurrent_*/JOURNAL.md | tr -d '\n')" "log-blog-clog-a"
chk "  removed lists no workspace" "$(echo "$ICJ" | jeval - 'len([r for r in d["removed"] if r["layer"]=="L4"])')" "0"
ICJ="$(ic_clean --layers L4 --wipe-workspaces)"

hdr "--dry-run changes nothing, --clean deletes L1 to L3"
ic_rich() {   # a state where every layer has something to delete
    ic_home "$1"
    rm -rf "$IC/cache" "$IC/tmp"; mkdir -p "$IC/tmp" "$IC/cache/mk/bootweaver"/{0.17.0,9.9.9} "$IC_PLUG/scripts/__pycache__"
    printf 'p' > "$IC_PLUG/scripts/__pycache__/a.pyc"; printf 'o' > "$IC/cache/mk/bootweaver/0.17.0/x"
    ic_tree "$IC_BR" "$IC_VER" "$IC_REV" built 1; ic_envjson "$IC_ENV" "$IC_REV" "$IC_VER" bootweaver '["fakepkg"]'
    ic_tarball "$IC_BR" "$IC_VER" 1
    mkdir -p "$ICH/.bootweaver/traces" "$IC_WS/../inbox" "$IC_WS/wsA"
    printf 'x' > "$ICH/.bootweaver/traces/run_1.log"; printf 'x' > "$IC/tmp/bootweaver_fresh.log"; printf 'keep' > "$IC/tmp/other.txt"
    printf 'j' > "$IC_WS/wsA/JOURNAL.md"
    mkdir -p "$IC/site/fakepkg-1.0.dist-info"
    printf 'Metadata-Version: 2.1\nName: fakepkg\nVersion: 1.0\n' > "$IC/site/fakepkg-1.0.dist-info/METADATA"
}
ic_rich dry
ICS1="$(ic_snap "$ICH" "$IC/cache" "$IC/tmp" "$IC_WS" "$IC_PLUG")"
ICJ="$(ic_clean --clean --wipe-workspaces --dry-run)"
ICS2="$(ic_snap "$ICH" "$IC/cache" "$IC/tmp" "$IC_WS" "$IC_PLUG")"
chk "--dry-run: nothing changes"           "$ICS2" "$ICS1"

: > "$IC/pip.log"
ic_rich clean
ICJ="$(ic_clean --clean)"
chk "--clean: the old cache (L1)"                      "$(ic_yes_no "[ ! -d '$IC/cache/mk/bootweaver/0.17.0' ]")" "yes"
chk "  the matching tree (L2) is deleted unconditionally"       "$(ic_yes_no "[ ! -d '$IC_BR/qemu-$IC_VER' ]")" "yes"
chk "  the tarball, its marker and env.json are deleted"          "$(ic_yes_no "[ ! -e '$IC_BR/qemu-$IC_VER.tar.xz' ] && [ ! -e '$IC_BR/qemu-$IC_VER.tar.xz.bootweaver_created' ] && [ ! -e '$IC_ENV' ]")" "yes"
chk "  only pip modules init installed are requested for removal"      "$(grep -c 'uninstall -y --break-system-packages fakepkg' "$IC/pip.log")" "1"
chk "  L4 workspaces stay without --wipe-workspaces" "$(ic_yes_no "[ -f '$IC_WS/wsA/JOURNAL.md' ]")" "yes"
rm -rf "$IC/cache" "$IC/tmp"; mkdir -p "$IC/tmp"

hdr "qemu_source.sh: restore the pristine tree"
ICQT="$IC_PLUG/scripts/build/qemu_source.sh"
ic_qt_home() {   # a tree with its tarball next to it
    ic_home "$1"; mkdir -p "$IC_BR"
    cp "$IC/qemu-$IC_VER.tar.xz" "$IC_BR/"; tar -xf "$IC_BR/qemu-$IC_VER.tar.xz" -C "$IC_BR"
    ICQS="$IC_BR/qemu-$IC_VER"
}
ic_qt() { ic env QEMU_SRC="$ICQS" bash "$ICQT" "$@" 2>/dev/null; }
ic_qt_home ic_qt
printf 'patched virt\n' > "$ICQS/hw/arm/virt.c"                 # M: an original file edited
printf 'added by emulator\n' > "$ICQS/hw/arm/bootweaver_machine.c"    # A: added by us
printf 'user edit\n' > "$ICQS/hw/arm/user_edit.c"                # not in the ledger
printf 'M hw/arm/virt.c\nA hw/arm/bootweaver_machine.c\n' > "$ICQS/.bootweaver_touched"
ICJ="$(ic_qt reset)"; ICRC=$?
chk "reset: exit code 0"                           "$ICRC" "0"
chk "  an M entry is restored from the tarball"              "$(cat "$ICQS/hw/arm/virt.c")" "virt pristine"
chk "  an A entry is deleted"                          "$(ic_yes_no "[ ! -e '$ICQS/hw/arm/bootweaver_machine.c' ]")" "yes"
chk "  a file outside the ledger is untouched"          "$(cat "$ICQS/hw/arm/user_edit.c")" "user edit"
chk "  the ledger is emptied"                              "$(wc -c < "$ICQS/.bootweaver_touched" | tr -d ' ')" "0"
ICS1="$(ic_snap "$ICQS")"
ICJ="$(ic_qt reset)"; ICRC=$?


# Without an original to restore from it fails loudly and changes nothing.
printf 'patched virt\n' > "$ICQS/hw/arm/virt.c"; printf 'A hw/arm/bootweaver_machine.c\nM hw/arm/virt.c\n' > "$ICQS/.bootweaver_touched"
printf 'added\n' > "$ICQS/hw/arm/bootweaver_machine.c"
mv "$IC_BR/qemu-$IC_VER.tar.xz" "$IC_BR/hidden.tar"
ICS1="$(ic_snap "$ICQS")"
ic_qt reset >"$IC/out.json"; ICRC=$?
chk "without a tarball it fails (exit code 2)"           "$ICRC" "2"
mv "$IC_BR/hidden.tar" "$IC_BR/qemu-$IC_VER.tar.xz"

# A path pointing outside the tree is a broken ledger and nothing is changed.
printf 'victim\n' > "$IC_BR/outside.txt"
printf 'M hw/arm/virt.c\nA ../outside.txt\n' > "$ICQS/.bootweaver_touched"
ic_qt reset >/dev/null; ICRC=$?
chk "a ledger with a ../ path is refused (exit code 2)"       "$ICRC" "2"
chk "  the file outside the tree is safe"                       "$(cat "$IC_BR/outside.txt")" "victim"

# An M entry for a file the original QEMU never had cannot be restored, so it stops instead of guessing.
printf 'M hw/arm/not_in_qemu.c\n' > "$ICQS/.bootweaver_touched"; printf 'x\n' > "$ICQS/hw/arm/not_in_qemu.c"
ic_qt reset >/dev/null; ICRC=$?

# record: one line per path, M or A decided by the tarball
: > "$ICQS/.bootweaver_touched"
ic_qt record hw/arm/virt.c hw/arm/brand_new.c >/dev/null
ic_qt record hw/arm/virt.c >/dev/null
ic_qt record --kind A hw/arm/other_new.c >/dev/null
chk "record: M when the tarball has the file, A when not, one line per path" "$(tr '\n' ',' < "$ICQS/.bootweaver_touched")" "M hw/arm/virt.c,A hw/arm/brand_new.c,A hw/arm/other_new.c,"
ICJ="$(ic_qt status)"
mv "$IC_BR/qemu-$IC_VER.tar.xz" "$IC_BR/hidden.tar"
ic_qt record hw/arm/ambiguous.c >/dev/null; ICRC=$?
mv "$IC_BR/hidden.tar" "$IC_BR/qemu-$IC_VER.tar.xz"

hdr "sync_emulator.sh records the files it touched in the ledger"
ic_qt_home sync
mkdir -p "$IC/swd/emulator"; rm -f "$IC/swd/emulator/"*
printf 'int emulator;\n' > "$ICQS/hw/arm/bootweaver_m.c"              # an emulator copied by the build (not in the original QEMU)
printf 'int m1;\n' > "$IC/swd/emulator/emulator.c"
printf 'patched\n' > "$IC/swd/emulator/virt.c"              # overwrites an original QEMU file
printf 'int dev;\n' > "$IC/swd/emulator/newdev.c"            # a target named by the mapping that does not exist yet
printf 'newdev.c\t%s\n' "$ICQS/hw/arm/newdev.c" > "$IC/swd/emulator/qemu_targets.txt"
ICJ="$(ic bash "$IC_PLUG/scripts/build/sync_emulator.sh" "$IC/swd" bootweaver-m "$ICQS" 2>/dev/null)"; ICRC=$?
chk "  three files are copied"                          "$(echo "$ICJ" | jeval - 'd["synced"]')" "3"
chk "  an overwritten original is M, a new file is A"          "$(LC_ALL=C sort "$ICQS/.bootweaver_touched" | tr '\n' ',')" "A hw/arm/bootweaver_m.c,A hw/arm/newdev.c,M hw/arm/virt.c,"
ic bash "$IC_PLUG/scripts/build/sync_emulator.sh" "$IC/swd" bootweaver-m "$ICQS" >/dev/null 2>&1
printf 'int m2;\n' > "$IC/swd/emulator/emulator.c"
ic bash "$IC_PLUG/scripts/build/sync_emulator.sh" "$IC/swd" bootweaver-m "$ICQS" >/dev/null 2>&1
ic_qt reset >/dev/null
chk "  a following reset restores the original and deletes the added files" \
    "$(cat "$ICQS/hw/arm/virt.c" | tr -d '\n') $(ic_yes_no "[ ! -e '$ICQS/hw/arm/bootweaver_m.c' ] && [ ! -e '$ICQS/hw/arm/newdev.c' ]")" "virt pristine yes"

ic_home syncold
mkdir -p "$IC/old_tree/hw/arm"; printf 'int old;\n' > "$IC/old_tree/hw/arm/bootweaver_test.c"; rm -f "$IC/old_tree/.bootweaver_touched"
rm -f "$IC/swd/emulator/"*; printf 'int v1;\n' > "$IC/swd/emulator/emulator.c"
ICJ="$(ic bash "$IC_PLUG/scripts/build/sync_emulator.sh" "$IC/swd" bootweaver-test "$IC/old_tree" 2>/dev/null)"; ICRC=$?

hdr "check_env.sh reports a manifest mismatch as a problem"
ic_home chk_stale
ic_tree "$IC_BR" "$IC_VER" "$IC_OLD" built 1; ic_envjson "$IC_ENV" "$IC_OLD" "$IC_VER" bootweaver
ICJ="$(ic bash "$IC_PLUG/scripts/env/check_env.sh" "" bootloader 2>/dev/null)"
chk "a stale environment gives ok=false"                     "$(echo "$ICJ" | jeval - 'd["ok"]')" "False"
chk "  env_manifest.status=stale"                "$(echo "$ICJ" | jeval - 'd["env_manifest"]["status"]')" "stale"

ic_home chk_missing
ICJ="$(ic bash "$IC_PLUG/scripts/env/check_env.sh" "" bootloader 2>/dev/null)"
chk "no environment made by this plugin is reported as missing" \
    "$(echo "$ICJ" | jeval - 'd["env_manifest"]["status"]=="missing" and any("no QEMU environment built by this plugin" in p for p in d["problems"])')" "True"

ic_home chk_unmarked
mkdir -p "$IC_BR/qemu-$IC_VER/build"
ICJ="$(ic bash "$IC_PLUG/scripts/env/check_env.sh" "" bootloader 2>/dev/null)"
chk "an unmarked tree is reported as unmarked" \
    "$(echo "$ICJ" | jeval - 'd["env_manifest"]["status"]=="unmarked" and any("no marker" in p for p in d["problems"])')" "True"

ic_home chk_ok
ic_tree "$IC_BR" "$IC_VER" "$IC_REV" built 1; ic_envjson "$IC_ENV" "$IC_REV" "$IC_VER" bootweaver
ICJ="$(ic bash "$IC_PLUG/scripts/env/check_env.sh" "" bootloader 2>/dev/null)"
chk "a matching environment has no manifest problem" \
    "$(echo "$ICJ" | jeval - 'd["env_manifest"]["status"]=="ok" and not any(("manifest" in p or "QEMU environment" in p or "out of date" in p) for p in d["problems"])')" "True"

ICJ="$(ic env QEMU=/bin/true bash "$IC_PLUG/scripts/env/check_env.sh" "" bootloader 2>/dev/null)"
chk "naming QEMU directly skips the comparison and says so" "$(echo "$ICJ" | jeval - 'd["env_manifest"]["status"]')" "skipped"

hdr "setup_env.sh: reuse conditions and records (fake build)"
ic_plan() { ic bash "$IC_PLUG/scripts/env/setup_env.sh" --dry-run "$@" 2>/dev/null; }

ic_home su_plan
ICJ="$(ic_plan)"; chk "without a tree a new one is built (fresh)"             "$(echo "$ICJ" | jeval - 'd["action"]')" "fresh"
ic_tree "$IC_BR" "$IC_VER" "$IC_REV" built 1; ic_envjson "$IC_ENV" "$IC_REV" "$IC_VER" bootweaver
ICJ="$(ic_plan)"; chk "an env.json matching the requirement is reused (reuse)"      "$(echo "$ICJ" | jeval - 'd["action"]')" "reuse"
ic_envjson "$IC_ENV" "$IC_OLD" "$IC_VER" bootweaver
ICJ="$(ic_plan)"; chk "a lower env_revision is rebuilt (rebuild)"        "$(echo "$ICJ" | jeval - 'd["action"]')" "rebuild"
ic_envjson "$IC_ENV" "$IC_REV" "10.1.0" bootweaver
ICJ="$(ic_plan)"; chk "a different QEMU version is rebuilt"                      "$(echo "$ICJ" | jeval - 'd["action"]')" "rebuild"
rm -rf "$IC_BR"; ic_tree "$IC_BR" "$IC_VER" "$IC_REV" building 0
ICJ="$(ic_plan)"; chk "an interrupted build is resumed (resume)"                "$(echo "$ICJ" | jeval - 'd["action"]')" "resume"
rm -rf "$IC_BR"; mkdir -p "$IC_BR/qemu-$IC_VER"; printf 'mine\n' > "$IC_BR/qemu-$IC_VER/mine.c"
ic bash "$IC_PLUG/scripts/env/setup_env.sh" --dry-run >"$IC/out.json" 2>/dev/null; ICRC=$?
chk "an unmarked tree stops the run (exit code 4) and is not deleted"           "$ICRC $(cat "$IC_BR/qemu-$IC_VER/mine.c")" "4 mine"
chk "  the plan says blocked_unmarked"                                "$(jeval - 'd["action"]' < "$IC/out.json")" "blocked_unmarked"
ICJ="$(ic_plan --replace-unmarked)"
chk "  --replace-unmarked plans to move it aside (no deletion)"      "$(echo "$ICJ" | jeval - 'd["action"]')" "replace_unmarked"

# Whole fake build: download (fake curl), extract, configure, ninja, marker and env.json.
ic_home su_build
rm -f "$IC/site/capstone.py"; rm -rf "$IC/site/capstone-5.0.9.dist-info"; : > "$IC/pip.log"; : > "$IC/curl.log"
ic bash "$IC_PLUG/scripts/env/setup_env.sh" >"$IC/setup.log" 2>&1; ICRC=$?
chk "the fake build succeeds"                                 "$ICRC" "0"
[ "$ICRC" -ne 0 ] && tail -15 "$IC/setup.log" | sed 's/^/        /'
chk "  the tarball is placed next to the tree (downloaded)"                    "$(ic_yes_no "[ -f '$IC_BR/qemu-$IC_VER.tar.xz' ] && [ ! -e '$IC_BR/qemu-$IC_VER.tar.xz.part' ]")" "yes"
chk "  a marker next to the tarball says we downloaded it"           "$(ic_yes_no "[ -f '$IC_BR/qemu-$IC_VER.tar.xz.bootweaver_created' ]")" "yes"
chk "  the tree carries a marker (created_by, state=built)"                  "$(jeval - '(d["created_by"], d["state"], d["env_revision"], d["qemu_version"])' < "$IC_BR/qemu-$IC_VER/.bootweaver_created")" "('bootweaver', 'built', $IC_REV, '$IC_VER')"
chk "  ~/.bootweaver/env.json records the required fields" \
    "$(jeval - '(d["created_by"], d["env_revision"], d["qemu_version"], bool(d["built_at"]), d["plugin_version"], d["pip"]["capstone"])' < "$IC_ENV")" "('bootweaver', $IC_REV, '$IC_VER', True, '9.9.9', '5.0.9')"
chk "  pip modules newly installed by init are recorded"                   "$(jeval - 'd["pip_installed"]' < "$IC_ENV")" "['capstone']"
chk "  pip receives the minimum version"                          "$(grep -c 'capstone>=5.0.0' "$IC/pip.log")" "1"
chk "  the verdict right after the build is ok"                                   "$(ic_clean --status | jeval - 'd["status"]')" "ok"
ICJ="$(ic_plan)"; chk "  calling again reuses it"                        "$(echo "$ICJ" | jeval - 'd["action"]')" "reuse"

# A match is not rebuilt: no download, no build, env.json unchanged.
ICS1="$(ic_snap "$IC_BR" "$IC_ENV")"
: > "$IC/curl.log"
ic env CURL_FORBID=1 bash "$IC_PLUG/scripts/env/setup_env.sh" >"$IC/setup1b.log" 2>&1; ICRC=$?
chk "  a matching second run reuses and succeeds"                "$ICRC $(grep -c 'not rebuilding' "$IC/setup1b.log")" "0 1"
chk "  the tree and env.json are unchanged"                        "$(ic_snap "$IC_BR" "$IC_ENV")" "$ICS1"

# A higher environment revision rebuilds; a tarball of the same version is reused, not downloaded again.
python3 - "$IC_PLUG/env_manifest.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p)); m["env_revision"] += 1
json.dump(m, open(p, "w"), ensure_ascii=False, indent=2)
PY
ICJ="$(ic_plan)"; chk "a higher manifest revision plans a rebuild"          "$(echo "$ICJ" | jeval - 'd["action"]')" "rebuild"
: > "$IC/curl.log"
ic env CURL_FORBID=1 bash "$IC_PLUG/scripts/env/setup_env.sh" >"$IC/setup2.log" 2>&1; ICRC=$?
chk "  the rebuild succeeds (tarball reused, nothing downloaded)"  "$ICRC $(wc -c < "$IC/curl.log" | tr -d ' ')" "0 0"
chk "  the new revision is recorded"                                    "$(jeval - 'd["env_revision"]' < "$IC_ENV")" "$((IC_REV + 1))"
chk "  the previously installed pip list is inherited"                      "$(jeval - 'd["pip_installed"]' < "$IC_ENV")" "['capstone']"
chk "  the download marker of the tarball is kept"                 "$(ic_yes_no "[ -f '$IC_BR/qemu-$IC_VER.tar.xz.bootweaver_created' ]")" "yes"
cp "$REPO/env_manifest.json" "$IC_PLUG/env_manifest.json"

# A tarball placed in advance was not downloaded by us, so it gets no marker and is never deleted later.
ic_home su_pre
mkdir -p "$IC_BR"; cp "$IC/qemu-$IC_VER.tar.xz" "$IC_BR/"
ic env CURL_FORBID=1 bash "$IC_PLUG/scripts/env/setup_env.sh" >"$IC/setup3.log" 2>&1; ICRC=$?
chk "build from a tarball placed in advance (no download)"                "$ICRC" "0"
chk "  that tarball has no marker, so clean leaves it"    "$(ic_yes_no "[ ! -e '$IC_BR/qemu-$IC_VER.tar.xz.bootweaver_created' ]")" "yes"
ICJ="$(ic_clean --layers L2 --clean)"
chk "  --clean deletes only our tree and keeps the placed tarball"   "$(ic_yes_no "[ ! -d '$IC_BR/qemu-$IC_VER' ] && [ -f '$IC_BR/qemu-$IC_VER.tar.xz' ]")" "yes"
chk "  the kept tarball is reported as skipped_no_marker"               "$(echo "$ICJ" | jeval - 'any(s["path"].endswith(".tar.xz") for s in d["skipped_no_marker"])')" "True"

# An interrupted build is resumed in its tree (a half-done configure is redone).
ic_home su_resume
ic_tree "$IC_BR" "$IC_VER" "$IC_REV" building 0; mkdir -p "$IC_BR/qemu-$IC_VER/build"; printf 'half\n' > "$IC_BR/qemu-$IC_VER/build/partial"
printf '#!/bin/sh\n: > build.ninja\n' > "$IC_BR/qemu-$IC_VER/configure"; chmod +x "$IC_BR/qemu-$IC_VER/configure"
printf 'kept\n' > "$IC_BR/qemu-$IC_VER/hw_marker.txt"
ic env CURL_FORBID=1 bash "$IC_PLUG/scripts/env/setup_env.sh" >"$IC/setup5.log" 2>&1; ICRC=$?
chk "the interrupted build is completed"                                  "$ICRC $(jeval - 'd["state"]' < "$IC_BR/qemu-$IC_VER/.bootweaver_created")" "0 built"
chk "  the files of that tree are kept (not extracted anew)"                 "$(cat "$IC_BR/qemu-$IC_VER/hw_marker.txt")" "kept"

# An unmarked tree with --replace-unmarked is moved aside, not deleted, and a new one is built.
ic_home su_aside
mkdir -p "$IC_BR/qemu-$IC_VER"; printf 'users own\n' > "$IC_BR/qemu-$IC_VER/mine.c"; cp "$IC/qemu-$IC_VER.tar.xz" "$IC_BR/"; : > "$IC/pip.log"
ic env CURL_FORBID=1 bash "$IC_PLUG/scripts/env/setup_env.sh" >"$IC/setup6.log" 2>&1; ICRC=$?
chk "without the flag it stops (4) and installs nothing"           "$ICRC $(wc -c < "$IC/pip.log" | tr -d ' ')" "4 0"
: > "$IC/pip.log"
ic env CURL_FORBID=1 bash "$IC_PLUG/scripts/env/setup_env.sh" --replace-unmarked >"$IC/setup6.log" 2>&1; ICRC=$?
chk "--replace-unmarked: success"                                  "$ICRC" "0"
chk "  the user tree is not deleted and stays next to the new one"             "$(cat "$IC_BR"/qemu-"$IC_VER".unmarked.*/mine.c)" "users own"
chk "  the new tree is made with a marker"                           "$(ic_clean --status | jeval - 'd["status"]')" "ok"
chk "  the moved tree is skipped by later cleanups as well"            "$(ic_clean --layers L2 --clean | jeval - 'any("unmarked" in s["path"] for s in d["skipped_no_marker"])')" "True"

# When pip cannot meet the minimum version nothing is recorded and it stops (a fake pip installing only a low version).
ic_home su_lowpip
mkdir -p "$IC_BR"; cp "$IC/qemu-$IC_VER.tar.xz" "$IC_BR/"
rm -rf "$IC/site/capstone-5.0.9.dist-info" "$IC/site/capstone.py"
cp "$IC/bin/pip3" "$IC/bin/pip3.bak"
sed -i.tmp 's/5\.0\.9/4.0.0/g' "$IC/bin/pip3"; rm -f "$IC/bin/pip3.tmp"
ic env CURL_FORBID=1 bash "$IC_PLUG/scripts/env/setup_env.sh" >"$IC/setup4.log" 2>&1; ICRC=$?
chk "a pip version below the minimum exits 5"                         "$ICRC" "5"
chk "  that environment is not recorded in env.json"                   "$(ic_yes_no "[ ! -e '$IC_ENV' ]")" "yes"
mv "$IC/bin/pip3.bak" "$IC/bin/pip3"; rm -rf "$IC/site/capstone-4.0.0.dist-info" "$IC/site/capstone.py"

hdr "sudo preflight: a password requirement stops the run before anything is installed or deleted"
# init runs in the background; a sudo waiting for a password would hang unseen for the whole build.
ic_zero() { wc -c < "$1" | tr -d ' '; }
ic_reset_logs() { : > "$IC/pip.log"; : > "$IC/curl.log"; : > "$IC/apt.log"; : > "$IC/sudo.log"; }
ic_fresh_pip() { rm -f "$IC/site/capstone.py"; rm -rf "$IC/site/capstone-5.0.9.dist-info"; }

# A password is needed and apt packages are needed: nothing is done and the exit code is 7.
ic_home su_nosudo
ic_tree "$IC_BR" "$IC_VER" "$IC_OLD" built 1; ic_envjson "$IC_ENV" "$IC_OLD" "$IC_VER" bootweaver '["capstone"]'
ic_tarball "$IC_BR" "$IC_VER" 1
ic_fresh_pip; ic_reset_logs
ICS1="$(ic_snap "$IC_BR")$(cksum < "$IC_ENV")"
ic env FAKE_SUDO_PASSWORD=1 CURL_FORBID=1 bash "$IC_PLUG/scripts/env/setup_env.sh" >"$IC/nosudo.out" 2>"$IC/nosudo.err"; ICRC=$?
chk "a sudo that needs a password stops with exit code 7 (it does not hang)"  "$ICRC" "7"
chk "  BLOCKED_ENV and the apt-get command for the user are printed" \
    "$(grep -c 'BLOCKED_ENV' "$IC/nosudo.err")$(grep -c 'sudo apt-get update && sudo apt-get install -y build-essential' "$IC/nosudo.err")$(grep -c '/bootweaver:init' "$IC/nosudo.err")" "111"
chk "  sudo was only probed with -n true and never waited for a password" \
    "$(sort -u "$IC/sudo.log" | tr '\n' '|')" "-n true|"
chk "  neither apt-get, pip nor a download was started" \
    "$(ic_zero "$IC/apt.log")/$(ic_zero "$IC/pip.log")/$(ic_zero "$IC/curl.log")" "0/0/0"
chk "  the stale QEMU tree, env.json and tarball are not deleted (it stops before the rebuild)" "$(ic_snap "$IC_BR")$(cksum < "$IC_ENV")" "$ICS1"
chk "  stopping leaves a way forward: calling again still plans the rebuild" \
    "$(ic_plan | jeval - 'd["action"]')" "rebuild"

# --dry-run runs the same check, so it is known before the background run starts.
ic_reset_logs
ic env FAKE_SUDO_PASSWORD=1 bash "$IC_PLUG/scripts/env/setup_env.sh" --dry-run >"$IC/nosudo2.out" 2>/dev/null; ICRC=$?
chk "--dry-run also exits 7 with the plan JSON when sudo is blocked" "$ICRC $(jeval - 'd["apt"]["sudo"]' < "$IC/nosudo2.out")" "7 unavailable"
ic env bash "$IC_PLUG/scripts/env/setup_env.sh" --dry-run >"$IC/okdry.out" 2>/dev/null; ICRC=$?
chk "  when sudo is passwordless --dry-run exits 0 and reports passwordless" \
    "$ICRC $(jeval - 'd["apt"]["sudo"]' < "$IC/okdry.out")" "0 passwordless"
chk "  that check calls only sudo -n true and installs nothing" \
    "$(sort -u "$IC/sudo.log" | tr '\n' '|')/$(ic_zero "$IC/apt.log")" "-n true|/0"

# With every apt package present sudo is not needed, so a password-protected sudo does not matter.
ic_home su_aptok
mkdir -p "$IC_BR"; cp "$IC/qemu-$IC_VER.tar.xz" "$IC_BR/"
ic_fresh_pip; ic_reset_logs
ic env FAKE_SUDO_PASSWORD=1 FAKE_APT_INSTALLED=1 bash "$IC_PLUG/scripts/env/setup_env.sh" --dry-run >"$IC/aptok.out" 2>/dev/null; ICRC=$?
chk "with every apt package installed sudo is not even probed (dry-run exits 0)" \
    "$ICRC $(jeval - '(d["apt"]["needed"], d["apt"]["sudo"], d["apt"]["missing"])' < "$IC/aptok.out") $(ic_zero "$IC/sudo.log")" "0 (False, 'not_needed', []) 0"
ic env FAKE_SUDO_PASSWORD=1 FAKE_APT_INSTALLED=1 CURL_FORBID=1 bash "$IC_PLUG/scripts/env/setup_env.sh" >"$IC/aptok.log" 2>&1; ICRC=$?
chk "  the pip and QEMU steps succeed although sudo is blocked" "$ICRC $(ic_clean --status | jeval - 'd["status"]')" "0 ok"
chk "  neither sudo nor apt-get is called" "$(ic_zero "$IC/sudo.log")/$(ic_zero "$IC/apt.log")" "0/0"

# As root apt-get is called directly, so it also works in a root container without sudo.
mkdir -p "$IC/bin_root"
printf '#!/usr/bin/env bash\n[ "$1" = "-u" ] && { echo 0; exit 0; }\nexec /usr/bin/id "$@"\n' > "$IC/bin_root/id"; chmod +x "$IC/bin_root/id"
ic_home su_root
mkdir -p "$IC_BR"; cp "$IC/qemu-$IC_VER.tar.xz" "$IC_BR/"
ic_fresh_pip; ic_reset_logs
ic env PATH="$IC/bin_root:$IC/bin:$PATH" FAKE_SUDO_PASSWORD=1 CURL_FORBID=1 bash "$IC_PLUG/scripts/env/setup_env.sh" >"$IC/root.log" 2>&1; ICRC=$?
chk "root calls apt-get directly without sudo and succeeds" "$ICRC $(ic_zero "$IC/sudo.log") $(grep -c '^update$' "$IC/apt.log") $(grep -c '^install -y build-essential ' "$IC/apt.log")" "0 0 1 1"

hdr "Windows to WSL bridge (platform.sh)"

# path conversion
sed -n '/^__to_wsl() {/,/^}/p' "$S/env/platform.sh" > "$ROOT/to_wsl.sh"
tw() { echo "$(. "$ROOT/to_wsl.sh"; __to_wsl "$1")"; }
chk "a Windows backslash path is converted" "$(tw 'C:\Users\user\x.sh')" "/mnt/c/Users/user/x.sh"
chk "a Git Bash drive path is converted" "$(tw '/c/Users/user/ws')"      "/mnt/c/Users/user/ws"
chk "a Linux path stays as it is"    "$(tw '/home/user/project')"   "/home/user/project"
chk "an argument that is not a path stays as it is"    "$(tw 'code=BLOCKED_ENV')"       "code=BLOCKED_ENV"

# end to end with a fake Git Bash and a fake wsl.exe
WB="$ROOT/winbin"; mkdir -p "$WB"
printf '#!/usr/bin/env bash\necho "MINGW64_NT-10.0-22631"\n' > "$WB/uname"; chmod +x "$WB/uname"
# Like the real one: no environment crosses over, /mnt/c is the C: drive, uname is Linux inside,
# and stdin is pumped across whether or not the Linux side reads it.
cat > "$WB/wsl.exe" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "@ROOT@/argv.txt"
if [ ! -t 0 ]; then cat > "@ROOT@/wsl_stdin"; exec < "@ROOT@/wsl_stdin"; fi
printf '%s\n' "${MSYS_NO_PATHCONV:-unset}" > "@ROOT@/msys.txt"
d=Ubuntu; [ "$1" = "-d" ] && { d=$2; shift 2; }
[ "$1" = "-e" ] && shift
a=(); for x in "$@"; do a+=( "${x//\/mnt\/c\//@ROOT@/c/}" ); done
exec env -i HOME="$HOME" PATH="/usr/bin:/bin" WSL_DISTRO_NAME="$d" "${a[@]}"
EOF
sed -i.bak "s|@ROOT@|$ROOT|g" "$WB/wsl.exe"; rm -f "$WB/wsl.exe.bak"
chmod +x "$WB/wsl.exe"
mkdir -p "$ROOT/c/plug" "$ROOT/c/My Work/ws"; cp -R "$S" "$ROOT/c/plug/scripts"
cp -R "$REPO/.claude-plugin" "$ROOT/c/plug/.claude-plugin"
cat > "$ROOT/c/plug/scripts/env/probe.sh" <<'EOF'
#!/usr/bin/env bash
BOOTWEAVER_FORWARD="OWN_INPUT"
. "$(dirname "$0")/platform.sh"
printf 'uname=%s bridged=%s timeout=%s project=%s extra=%s own=%s unlisted=%s distro=%s\n' "$(uname -s)" \
    "${BOOTWEAVER_BRIDGED:-}" "${TIMEOUT:-}" "${CLAUDE_PROJECT_DIR:-}" "${BOOTWEAVER_EXTRA:-}" "${OWN_INPUT:-}" \
    "${UNLISTED:-}" "${WSL_DISTRO_NAME:-}"
EOF

PATH="$WB:$PATH" bash "$ROOT/c/plug/scripts/records/journal.sh" 'C:/My Work/ws' note "bridge" </dev/null >/dev/null 2>&1
chk "under Git Bash the call crosses over through wsl.exe" "$(head -1 "$ROOT/argv.txt")" "-e"
chk "a path with a space stays one argument" "$(grep -c '^/mnt/c/My Work/ws$' "$ROOT/argv.txt")" "1"
chk "after crossing over the file is really written"    "$([ -f "$ROOT/c/My Work/ws/JOURNAL.md" ] && echo yes)" "yes"

PATH="$WB:$PATH" bash "$ROOT/c/plug/scripts/env/python.sh" records/record.py 'C:/My Work/ws' blocker code=T detail=d </dev/null >/dev/null 2>&1
chk "python goes through the bridge too" "$([ -s "$ROOT/c/My Work/ws/blockers.jsonl" ] && echo yes)" "yes"

PR=$(PATH="$WB:$PATH" TIMEOUT=77 CLAUDE_PROJECT_DIR='C:/My Work/ws' BOOTWEAVER_EXTRA=/c/x OWN_INPUT=o UNLISTED=u \
    bash "$ROOT/c/plug/scripts/env/probe.sh" </dev/null 2>&1)
chk "inside, the shell is Linux and marked as bridged" "$(echo "$PR" | grep -oE 'uname=[^ ]+ bridged=[^ ]*')" "uname=$(uname -s) bridged=1"
chk "the variables the scripts read cross over, paths converted" \
    "$(echo "$PR" | grep -oE 'timeout=.* own=[^ ]*')" "timeout=77 project=$ROOT/c/My Work/ws extra=$ROOT/c/x own=o"
chk "a variable no script declared does not cross over (as with the real wsl.exe)" "$(echo "$PR" | grep -oE 'unlisted=[^ ]*')" "unlisted="
chk "Git Bash path rewriting is off when wsl.exe starts" "$(cat "$ROOT/msys.txt")" "1"
chk "the WSL distribution name is visible inside" "$(echo "$PR" | grep -oE 'distro=[^ ]*')" "distro=Ubuntu"

CV=$(PATH="$WB:$PATH" CACHE_ROOT='C:/cache/bootweaver/bootweaver' REGISTRY='C:/reg.json' \
    bash "$ROOT/c/plug/scripts/env/check_version.sh" 'C:/plug' </dev/null 2>/dev/null)
chk "the version check runs its Python inside WSL and prints JSON" "$(echo "$CV" | jeval - '"problems" in d')" "True"

# A workflow script runs bridged commands; it must not ride on stdin, or wsl.exe takes its remaining lines.
cat > "$ROOT/c/plug/scripts/env/stdin_probe.sh" <<'EOF'
#!/usr/bin/env bash
. "$(dirname "$0")/platform.sh"
cat
EOF
IB_SCRIPT="bash '$ROOT/c/plug/scripts/env/stdin_probe.sh' >/dev/null
echo after-bridge
printf piped | bash '$ROOT/c/plug/scripts/env/stdin_probe.sh'"
IB_CMD=$(node -e '
const s = require("fs").readFileSync(process.argv[1], "utf8")
const f = /function inBash\([\s\S]*?\n}\n/.exec(s)[0]
process.stdout.write(new Function(f + "return inBash")()(process.argv[2]))' "$REPO/workflows/orchestration.js" "$IB_SCRIPT")
IB_OUT=$(PATH="$WB:$PATH" bash -c "$IB_CMD" </dev/null 2>&1)
chk "a workflow script keeps its lines after a bridged command" "$(echo "$IB_OUT" | grep -c '^after-bridge$')" "1"
chk "  and a pipe inside it still reaches the bridged command" "$(echo "$IB_OUT" | grep -c '^piped$')" "1"
OLD_OUT=$(PATH="$WB:$PATH" bash -c "bash <<'BW_SH'
$IB_SCRIPT
BW_SH" </dev/null 2>&1)
chk "  (the fake wsl.exe reproduces the loss when the script is fed on stdin)" "$(echo "$OLD_OUT" | grep -c '^after-bridge$')" "0"

# Without wsl.exe it must fail honestly.
NB="$ROOT/nowsl"; mkdir -p "$NB"; cp "$WB/uname" "$NB/"
PATH="$NB:/usr/bin:/bin" bash "$ROOT/c/plug/scripts/records/journal.sh" 'C:/x' note y >/dev/null 2>&1
chk "without wsl.exe the exit code is EX_CONFIG (78)" "$?" "78"
JN=$(PATH="$NB:/usr/bin:/bin" bash "$ROOT/c/plug/scripts/env/check_env.sh" 'C:/x' 1 2>/dev/null)
chk "check_env still prints JSON" \
    "$(echo "$JN" | jget - ok)" "False"

# The guard does nothing on Linux/macOS.
JL=$(bash "$S/env/check_env.sh" "$(new_ws bridge)" 1 2>/dev/null)
chk "on Linux/macOS the guard does nothing" \
    "$(echo "$JL" | jeval - 'd["os"] in ("Linux", "Darwin")')" "True"

parts_finish
