#!/usr/bin/env bash
# extract_boot_assets.sh - unpack the kernel boot assets (Image, DTB, initrd, super) from boot.img into <workdir>/storage.
BOOTWEAVER_FORWARD="UNPACK_BOOTIMG"
# shellcheck source=scripts/env/platform.sh
. "$(dirname "$0")/../env/platform.sh"
set -e

usage() {
    cat <<'USAGE'
usage: extract_boot_assets.sh <workdir> <boot.img> [super.img.lz4|super.img] [dtb]
Exit codes:
  0  storage/Image was extracted; a missing DTB, ramdisk or super is reported, not fatal
  1  missing arguments
  2  an input file is missing or unreadable (boot.img, the given super)
  3  boot.img could not be parsed (not an Android boot image, damaged, no kernel, broken gzip kernel)
  4  super could not be unpacked (no lz4, unpack failed); the boot.img assets are already in storage/
Last line (fixed format):
  assets: image=<0|1> dtb=<0|1> initrd=<0|1> super=<none|raw|sparse>
UNPACK_BOOTIMG selects the unpack tool (default: unpack_bootimg on PATH, else a built-in header parser).
USAGE
}
case "${1:-}" in -h|--help) usage; exit 0 ;; esac
WORKDIR="${1:-}"; BOOTIMG="${2:-}"; SUPER="${3:-}"; DTBIN="${4:-}"
if [ -z "$WORKDIR" ] || [ -z "$BOOTIMG" ]; then
    usage >&2
    exit 1
fi
if [ ! -f "$BOOTIMG" ] || [ ! -r "$BOOTIMG" ]; then
    echo "cannot read boot.img: $BOOTIMG" >&2
    exit 2
fi
if [ -n "$SUPER" ] && { [ ! -f "$SUPER" ] || [ ! -r "$SUPER" ]; }; then
    echo "cannot read super: $SUPER" >&2
    exit 2
fi

FW="$WORKDIR/storage"; mkdir -p "$FW"
rm -rf "$FW"/.stage.* 2>/dev/null || true
STAGE="$FW/.stage.$$"; OUT="$STAGE/out"
mkdir -p "$OUT"
trap 'rm -rf "$STAGE"' EXIT

is_gzip()   { [ "$(od -An -tx1 -N2 "$1" 2>/dev/null | tr -d ' \n')" = "1f8b" ]; }
is_sparse() { [ "$(od -An -tx1 -N4 "$1" 2>/dev/null | tr -d ' \n')" = "3aff26ed" ]; }

echo "== boot.img unpack =="
UNPACK="${UNPACK_BOOTIMG:-unpack_bootimg}"
if command -v "$UNPACK" >/dev/null 2>&1; then
    if ! "$UNPACK" --boot_img "$BOOTIMG" --out "$STAGE/_boot" >/dev/null 2>"$STAGE/unpack.err"; then
        echo "  ★ unpack_bootimg failed: $(head -c 300 "$STAGE/unpack.err" | tr '\n' ' ')" >&2
        exit 3
    fi
    if [ ! -s "$STAGE/_boot/kernel" ]; then
        echo "  ★ boot.img holds no kernel" >&2
        exit 3
    fi
    if is_gzip "$STAGE/_boot/kernel"; then cp "$STAGE/_boot/kernel" "$OUT/Image.gz"
    else cp "$STAGE/_boot/kernel" "$OUT/Image"; fi
    if [ -s "$STAGE/_boot/ramdisk" ]; then cp "$STAGE/_boot/ramdisk" "$OUT/initramfs.cpio.gz"; fi
    for d in "$STAGE/_boot"/dtb*; do
        if [ -f "$d" ]; then cp "$d" "$OUT/"; fi
    done
else
    echo "  no unpack_bootimg - python header parser fallback"
    if ! python3 - "$BOOTIMG" "$OUT" <<'PY'
import sys,struct,os
b=open(sys.argv[1],'rb').read(); fw=sys.argv[2]
if b[:8]!=b'ANDROID!':
    sys.stderr.write("  ★ not an Android boot image (no ANDROID! magic)\n"); sys.exit(3)
def u32(o): return struct.unpack_from('<I',b,o)[0]
hv=u32(0x28)
if hv>4: hv=0
ks=u32(0x08)                                    # kernel size
if hv>=3:
    ps=4096; rs=u32(0x0c)
else:
    ps=u32(0x24) or 4096; rs=u32(0x10)
if not (ps&(ps-1)==0 and 0x200<=ps<=0x40000):
    sys.stderr.write("  ★ invalid page size %d\n"%ps); sys.exit(3)
def rup(n): return (n+ps-1)//ps*ps
ko=ps; ro=ko+rup(ks)
print("  header v%d page %d kernel"%(hv,ps),ks,"ramdisk",rs)
if ks==0 or ko+ks>len(b) or ro+rs>len(b):
    sys.stderr.write("  ★ boot.img is shorter than its header says, or holds no kernel (kernel %d, ramdisk %d, file %d B)\n"%(ks,rs,len(b))); sys.exit(3)
open(os.path.join(fw,'Image.gz' if b[ko:ko+2]==b'\x1f\x8b' else 'Image'),'wb').write(b[ko:ko+ks])
if rs: open(os.path.join(fw,'initramfs.cpio.gz'),'wb').write(b[ro:ro+rs])
if hv==2:
    ss=u32(0x18); rdo=u32(0x660); ds=u32(0x670)
    do=ro+rup(rs)+rup(ss)+rup(rdo)
    if ds and do+ds<=len(b): open(os.path.join(fw,'dtb'),'wb').write(b[do:do+ds])
PY
    then
        exit 3
    fi
fi

if [ -f "$OUT/Image.gz" ]; then
    rc=0
    gzip -dc "$OUT/Image.gz" > "$OUT/Image" 2>"$STAGE/gunzip.err" || rc=$?
    if { [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ]; } || [ ! -s "$OUT/Image" ]; then
        echo "  ★ could not gunzip the kernel: $(head -c 200 "$STAGE/gunzip.err" | tr '\n' ' ')" >&2
        exit 3
    fi
    rm -f "$OUT/Image.gz"
    echo "  gunzip Image"
fi
if [ ! -s "$OUT/Image" ]; then
    echo "  ★ could not extract the kernel" >&2
    exit 3
fi

echo "== DTB =="
if [ -n "$DTBIN" ] && [ -f "$DTBIN" ]; then
    cp "$DTBIN" "$OUT/board.dtb"; echo "  copied $DTBIN"
elif [ -n "$DTBIN" ]; then
    echo "  ★ the given DTB was not found: $DTBIN"
fi

for f in "$OUT"/*; do
    if [ -f "$f" ]; then mv -f "$f" "$FW/"; fi
done
has_dtb=0
for f in "$FW"/*.dtb "$FW/dtb"; do
    if [ -s "$f" ]; then has_dtb=1; break; fi
done
if [ "$has_dtb" -eq 0 ]; then
    echo "  ★ no DTB obtained - get it from dtbo.img or a separate partition (magic 0xd00dfeed)"
fi

echo "== super =="
SUPER_STATE=none
SUPER_RC=0
if [ -n "$SUPER" ]; then
    if [ "$SUPER" -ef "$FW/super.img" ]; then
        echo "  already storage/super.img - not unpacking again"
    elif [ -s "$FW/super.img" ] && [ ! "$SUPER" -nt "$FW/super.img" ] && ! is_sparse "$FW/super.img"; then
        echo "  storage/super.img is newer than the source - not unpacking again"
    else
        case "$SUPER" in
          *.lz4)
            if ! command -v lz4 >/dev/null 2>&1; then
                echo "  ★ super is .lz4 but there is no lz4 - install lz4" >&2
                SUPER_RC=4
            elif ! lz4 -d -f "$SUPER" "$STAGE/super.img" >/dev/null 2>&1; then
                echo "  ★ lz4 unpack failed: $SUPER" >&2
                SUPER_RC=4
            fi;;
          *) cp "$SUPER" "$STAGE/super.img";;
        esac
        if [ "$SUPER_RC" -eq 0 ] && is_sparse "$STAGE/super.img"; then
            if command -v simg2img >/dev/null 2>&1; then
                if simg2img "$STAGE/super.img" "$STAGE/super_raw.img"; then
                    mv -f "$STAGE/super_raw.img" "$STAGE/super.img"; echo "  simg2img"
                else
                    echo "  ★ simg2img failed" >&2
                    SUPER_RC=4
                fi
            else
                echo "  ★ super is sparse but there is no simg2img - install the standard simg2img, or port"
                echo "     the worked example (simg2img.py), then convert to raw"
            fi
        fi
        if [ "$SUPER_RC" -eq 0 ] && [ -f "$STAGE/super.img" ]; then
            mv -f "$STAGE/super.img" "$FW/super.img"
        fi
    fi
    if [ -s "$FW/super.img" ]; then
        echo "  super -> $FW/super.img (carve system/vendor with liblp/lp_tool.py, EROFS magic 0xe0f5e1e2)"
    fi
fi
if [ -s "$FW/super.img" ]; then
    if is_sparse "$FW/super.img"; then SUPER_STATE=sparse; else SUPER_STATE=raw; fi
fi

echo "== result =="
# shellcheck disable=SC2010
ls -la "$FW" | grep -v '\.stage\.' || true
echo "next: the firmware-analyzer derives the emulator skeleton and kernel checks from the DTB"
yn() { if [ -s "$1" ]; then echo 1; else echo 0; fi; }
echo "assets: image=$(yn "$FW/Image") dtb=$has_dtb initrd=$(yn "$FW/initramfs.cpio.gz") super=$SUPER_STATE"
exit "$SUPER_RC"
