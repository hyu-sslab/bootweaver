#!/usr/bin/env bash
# clean_env.sh - layered cleanup of the old environment for /bootweaver:init; reports removed paths and sizes as JSON.
# shellcheck source=scripts/env/platform.sh
. "$(dirname "$0")/platform.sh"

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
BOOTWEAVER_PLUGIN_DIR="$(cd "$HERE/../.." && pwd)"
export BOOTWEAVER_SCRIPTS_DIR="$HERE" BOOTWEAVER_PLUGIN_DIR
command -v python3 >/dev/null 2>&1 || {
    echo '{"ok":false,"notes":["python3 is missing, so nothing can be cleaned"]}'; exit 1; }
exec python3 - "$@" <<'PY'
import fnmatch, json, os, re, shutil, subprocess, sys, time

CREATOR = "bootweaver"
MARKER = ".bootweaver_created"
SIDECAR = ".bootweaver_created"
PIP_CMD = os.environ.get("PIP", "pip3")

HOME = os.path.expanduser("~")
SCRIPTS = os.environ["BOOTWEAVER_SCRIPTS_DIR"]
PLUGIN_DIR = os.environ["BOOTWEAVER_PLUGIN_DIR"]
BUILD_ROOT = os.environ.get("QEMU_BUILD_ROOT") or os.path.join(HOME, "qemu-build")
MANIFEST = os.environ.get("ENV_MANIFEST") or os.path.join(PLUGIN_DIR, "env_manifest.json")
STATE = os.environ.get("ENV_STATE") or os.path.join(HOME, ".bootweaver", "env.json")
TRACE_DIR = os.environ.get("TRACE_DIR") or os.path.join(HOME, ".bootweaver", "traces")
try:
    MIN_AGE = int(os.environ.get("CLEAN_MIN_AGE_SEC", "3600"))
except ValueError:
    MIN_AGE = 3600

def vtuple(v):
    return tuple(int(x) for x in re.findall(r"\d+", str(v or "")))

def vcmp(a, b):
    """-1/0/1 over dotted numbers, zero-padded so 5.0 == 5.0.0."""
    ta, tb = vtuple(a), vtuple(b)
    n = max(len(ta), len(tb))
    ta, tb = ta + (0,) * (n - len(ta)), tb + (0,) * (n - len(tb))
    return (ta > tb) - (ta < tb)

def to_int(value, default=-1):
    try:
        return int(value)
    except (TypeError, ValueError):
        return default

def load_json(path):
    try:
        with open(path) as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return None

def path_bytes(path):
    """What removing it frees. lstat only - never follow a symlink out of the tree."""
    try:
        st = os.lstat(path)
    except OSError:
        return 0
    if not os.path.isdir(path) or os.path.islink(path):
        return st.st_size
    total = 0
    for root, _dirs, files in os.walk(path):
        for name in files:
            try:
                total += os.lstat(os.path.join(root, name)).st_size
            except OSError:
                pass
    return total

def newest_mtime(path):
    """Newest mtime in a tree - a live writer keeps this fresh."""
    try:
        newest = os.lstat(path).st_mtime
    except OSError:
        return 0
    if os.path.isdir(path) and not os.path.islink(path):
        for root, dirs, files in os.walk(path):
            for name in dirs + files:
                try:
                    newest = max(newest, os.lstat(os.path.join(root, name)).st_mtime)
                except OSError:
                    pass
    return newest

def real_date(fmt):
    """The real clock through date(1) - a journal-grade timestamp, not an invented one."""
    try:
        p = subprocess.run(["date", fmt], capture_output=True, text=True)
        if p.returncode == 0 and p.stdout.strip():
            return p.stdout.strip()
    except OSError:
        pass
    return time.strftime(fmt.lstrip("+"))

def read_manifest():
    man = load_json(MANIFEST)
    if not isinstance(man, dict) or "env_revision" not in man or "qemu_version" not in man:
        return None
    return man

def read_marker(tree):
    """A tree's creation marker, or None. A marker that does not name us is not ours."""
    data = load_json(os.path.join(tree, MARKER))
    if isinstance(data, dict) and data.get("created_by") == CREATOR:
        return data
    return None

def read_env_state():
    """-> (state | None, foreign). foreign=True: a file exists but is not ours."""
    if not os.path.exists(STATE):
        return None, False
    data = load_json(STATE)
    if isinstance(data, dict) and data.get("created_by") == CREATOR:
        return data, False
    return None, True

def scan_trees():
    """Every qemu-* directory under the build root, with its marker (None if absent)."""
    trees = []
    try:
        names = sorted(os.listdir(BUILD_ROOT))
    except OSError:
        return trees
    for name in names:
        full = os.path.join(BUILD_ROOT, name)
        if not name.startswith("qemu-") or name.endswith(".tar.xz") or name.endswith(SIDECAR):
            continue
        if not os.path.isdir(full):
            continue
        symlink = os.path.islink(full)
        trees.append({"path": full, "name": name, "symlink": symlink,
                      "marker": None if symlink else read_marker(full)})
    return trees

def installed_version(name):
    try:
        from importlib import metadata
        return metadata.version(name)
    except Exception:
        return None

def pip_status(man):
    out = []
    for name, spec in sorted((man.get("pip") or {}).items()):
        low = (spec or {}).get("min")
        optional = bool((spec or {}).get("optional"))
        have = installed_version(name)
        if have is None:
            if not optional:
                out.append({"name": name, "installed": None, "min": low, "optional": optional})
        elif low and vcmp(have, low) < 0:
            out.append({"name": name, "installed": have, "min": low, "optional": optional})
    return out

def inspect_env(man):
    req_rev, req_ver = int(man["env_revision"]), str(man["qemu_version"])
    expected = os.path.join(BUILD_ROOT, "qemu-" + req_ver)
    env, foreign = read_env_state()
    trees = scan_trees()
    by_path = {t["path"]: t for t in trees}
    tree = by_path.get(expected)
    reasons, notes = [], []
    status = "ok"

    if tree is not None and tree["marker"] is None:
        status = "unmarked"
        reasons.append("%s exists without the marker (%s): not confirmed as made by this plugin, "
                       "so it is neither trusted as current nor deleted" % (expected, MARKER))
    elif tree is not None:
        mk = tree["marker"]
        binary = os.path.join(expected, "build", "qemu-system-aarch64")
        if mk.get("qemu_version") != req_ver:
            status = "stale"
            reasons.append("tree QEMU version %s differs from the required %s" % (mk.get("qemu_version"), req_ver))
        elif to_int(mk.get("env_revision")) < req_rev:
            status = "stale"
            reasons.append("tree env_revision %s is below the required %d" % (mk.get("env_revision"), req_rev))
        elif mk.get("state") != "built":
            status = "incomplete"
            reasons.append("QEMU build not finished (state=%s); setup_env.sh resumes it" % mk.get("state"))
        elif env is None:
            status = "stale"
            reasons.append("environment state file (%s) is missing or not made by this plugin" % STATE)
        elif env.get("qemu_version") != req_ver:
            status = "stale"
            reasons.append("env.json QEMU version %s differs from the required %s" % (env.get("qemu_version"), req_ver))
        elif to_int(env.get("env_revision")) < req_rev:
            status = "stale"
            reasons.append("env.json env_revision %s is below the required %d" % (env.get("env_revision"), req_rev))
        elif not (os.path.isfile(binary) and os.access(binary, os.X_OK)):
            status = "stale"
            reasons.append("build output missing: %s" % binary)
        elif to_int(env.get("env_revision")) > req_rev:
            notes.append("environment revision %s is newer than the required %d; kept as is" % (env.get("env_revision"), req_rev))
    else:
        status = "missing"
        reasons.append("%s does not exist" % expected)
        if env is not None:
            reasons.append("env.json remains but the tree it points to is gone")
    if foreign:
        notes.append("%s exists but was not made by this plugin; left untouched" % STATE)

    stale_trees = []
    for t in trees:
        mk = t["marker"]
        if mk is None:
            continue
        old = (mk.get("qemu_version") != req_ver) or (to_int(mk.get("env_revision")) < req_rev)
        if old or (t["path"] == expected and status == "stale"):
            stale_trees.append(t["path"])

    return {
        "status": status,
        "reasons": reasons,
        "notes": notes,
        "rebuild_needed": status != "ok",
        "blocked_by_unmarked": status == "unmarked",
        "required": {"env_revision": req_rev, "qemu_version": req_ver},
        "current": env,
        "build_root": BUILD_ROOT,
        "qemu_dir": expected,
        "env_state_path": STATE,
        "tree_present": tree is not None,
        "tree_marked": bool(tree and tree["marker"]),
        "stale_trees": stale_trees,
        "pip_outdated": pip_status(man),
        "_trees": trees, "_env": env, "_foreign_env": foreign,
    }

def public(info):
    return {k: v for k, v in info.items() if not k.startswith("_")}

class Report:
    def __init__(self, args):
        self.args = args
        self.removed, self.kept, self.skipped = [], [], []
        self.workspaces_old, self.archived = [], []
        self.failed, self.notes = [], []
        self.needs_restart = False
        self.extra = {}

    def remove(self, path, layer, reason=""):
        size = path_bytes(path)
        if not self.args["dry_run"]:
            try:
                if os.path.isdir(path) and not os.path.islink(path):
                    shutil.rmtree(path)
                else:
                    os.remove(path)
            except OSError as exc:
                self.failed.append("%s: %s" % (path, exc))
                return False
        entry = {"path": path, "bytes": size, "layer": layer}
        if reason:
            entry["reason"] = reason
        self.removed.append(entry)
        return True

    def keep(self, path, layer, reason):
        self.kept.append({"path": path, "layer": layer, "reason": reason})

    def skip(self, path, layer, reason):
        self.skipped.append({"path": path, "layer": layer, "reason": reason})

def layer1(rep):
    cmd = ["bash", os.path.join(SCRIPTS, "purge_plugin_cache.sh")]
    if rep.args["dry_run"]:
        cmd.append("--dry-run")
    try:
        p = subprocess.run(cmd, capture_output=True, text=True)
    except OSError as exc:
        rep.failed.append("cannot run purge_plugin_cache.sh: %s" % exc)
        return
    try:
        j = json.loads(p.stdout)
    except ValueError:
        rep.failed.append("cannot read purge_plugin_cache.sh output (exit code %d)" % p.returncode)
        return
    for r in j.get("removed_detail", []):
        rep.removed.append({"path": r["path"], "bytes": r["bytes"], "layer": "L1",
                            "reason": "stale plugin version %s" % r["version"]})
    for r in j.get("pycache_detail", []):
        rep.removed.append({"path": r["path"], "bytes": r["bytes"], "layer": "L1",
                            "reason": "__pycache__"})
    for r in j.get("kept_detail", []):
        rep.keep(r["path"], "L1", "current version %s" % r["version"])
    for f in j.get("failed", []):
        rep.failed.append("L1 " + f)
    if j.get("needs_restart"):
        rep.needs_restart = True
        rep.extra["restart"] = {"note": j.get("note"), "commands": j.get("commands", []),
                                "session_version": j.get("session_version"), "keep": j.get("keep")}
        rep.notes.append(j.get("note") or "the session has a stale version loaded")

def layer2(rep, man):
    clean = rep.args["clean"]
    info = inspect_env(man)
    rep.extra["l2"] = public(info)
    req_ver = info["required"]["qemu_version"]
    trees = info["_trees"]
    stale = set(info["stale_trees"])
    removed_trees = []

    for t in trees:
        if t["marker"] is None:
            why = "symbolic link, not followed" if t["symlink"] else \
                "no marker (%s): not confirmed as made by this plugin, not deleted" % MARKER
            rep.skip(t["path"], "L2", why)
            continue
        if clean or t["path"] in stale:
            why = "--clean" if clean else "differs from the environment manifest"
            if rep.remove(t["path"], "L2", why):
                removed_trees.append(t["path"])
        else:
            rep.keep(t["path"], "L2", "matches the environment manifest" if t["path"] == info["qemu_dir"]
                     else "marker present, required version")

    try:
        names = sorted(os.listdir(BUILD_ROOT))
    except OSError:
        names = []
    for name in names:
        if not name.endswith(".tar.xz"):
            continue
        tar = os.path.join(BUILD_ROOT, name)
        side = tar + SIDECAR
        if not os.path.isfile(side):
            if os.path.isfile(tar):
                rep.skip(tar, "L2", "no download marker (%s); not deleted" % os.path.basename(side))
            continue
        m = re.fullmatch(r"qemu-(.+)\.tar\.xz", name)
        ver = m.group(1) if m else None
        if clean or ver != req_ver:
            if rep.remove(tar, "L2", "--clean" if clean else "tarball is not the required version %s" % req_ver):
                rep.remove(side, "L2")
        else:
            rep.keep(tar, "L2", "same-version source, reused for rebuilds (origin of the pristine reset)")

    for name in names:
        full = os.path.join(BUILD_ROOT, name)
        if name.startswith(".extract.") and os.path.isdir(full) and not os.path.islink(full):
            if clean or time.time() - newest_mtime(full) >= MIN_AGE:
                rep.remove(full, "L2", "temporary folder of an interrupted extraction")
            else:
                rep.keep(full, "L2", "recently modified, may be extracting; kept")

    env, foreign = info["_env"], info["_foreign_env"]
    if foreign:
        rep.skip(STATE, "L2", "no created_by=%s marker: not confirmed as made by this plugin, not deleted" % CREATOR)
    elif env is not None:
        if clean or info["status"] in ("stale", "missing"):
            rep.remove(STATE, "L2", "--clean" if clean else "its tree is missing or stale")
        else:
            rep.keep(STATE, "L2", "matches the environment manifest" if info["status"] == "ok" else "kept until the build resumes")

    if clean and env is not None:
        for name in env.get("pip_installed") or []:
            if installed_version(name) is None:
                continue
            if rep.args["dry_run"]:
                rep.removed.append({"path": "pip:%s" % name, "bytes": None, "layer": "L2", "reason": "--clean"})
                continue
            ok = False
            for extra in (["--break-system-packages"], []):
                p = subprocess.run([PIP_CMD, "uninstall", "-y"] + extra + [name], capture_output=True, text=True)
                if p.returncode == 0:
                    ok = True
                    break
            if ok:
                rep.removed.append({"path": "pip:%s" % name, "bytes": None, "layer": "L2", "reason": "--clean"})
            else:
                rep.failed.append("cannot remove pip module %s" % name)
    elif not clean and info["pip_outdated"]:
        for o in info["pip_outdated"]:
            rep.notes.append("pip module %s is below the minimum %s (installed %s); setup_env.sh reinstalls only this module"
                             % (o["name"], o["min"], o["installed"] or "none"))

    if not rep.args["dry_run"]:
        for d in (BUILD_ROOT, os.path.dirname(STATE)):
            try:
                if os.path.isdir(d) and not os.listdir(d) and (removed_trees or clean or d != BUILD_ROOT):
                    os.rmdir(d)
                    rep.removed.append({"path": d, "bytes": 0, "layer": "L2", "reason": "empty"})
            except OSError:
                pass

    if clean:
        info["rebuild_needed"] = True
        rep.extra["l2"]["rebuild_needed"] = True
    if not rep.args["dry_run"]:
        after = inspect_env(man)
        rep.extra["l2"]["status_after"] = after["status"]
        rep.extra["l2"]["rebuild_needed"] = after["rebuild_needed"]
        rep.extra["l2"]["blocked_by_unmarked"] = after["blocked_by_unmarked"]

def tmp_dirs():
    raw = os.environ.get("BOOTWEAVER_TMP_DIRS")
    cands = raw.split(":") if raw else [os.environ.get("TMPDIR") or "", "/tmp"]
    seen, out = set(), []
    for c in cands:
        if not c or not os.path.isdir(c):
            continue
        real = os.path.realpath(c)
        if real not in seen:
            seen.add(real)
            out.append(c)
    return out

def layer3(rep):
    clean = rep.args["clean"]
    now = time.time()

    def maybe_remove(path, reason_old):
        if os.path.islink(path):
            rep.skip(path, "L3", "symbolic link, not deleted")
            return
        age = now - newest_mtime(path)
        if clean or age >= MIN_AGE:
            rep.remove(path, "L3", "--clean" if clean else reason_old)
        else:
            rep.keep(path, "L3", "modified within %d minutes, may be in use; kept" % max(1, int(MIN_AGE // 60)))

    for d in tmp_dirs():
        try:
            names = sorted(os.listdir(d))
        except OSError:
            continue
        for name in names:
            if fnmatch.fnmatch(name, "bootweaver_*"):
                maybe_remove(os.path.join(d, name), "temporary file")

    if os.path.isdir(TRACE_DIR):
        for name in sorted(os.listdir(TRACE_DIR)):
            full = os.path.join(TRACE_DIR, name)
            if fnmatch.fnmatch(name, "run_*.log"):
                maybe_remove(full, "trace of a past iteration")
            else:
                rep.skip(full, "L3", "name does not match the plugin pattern (run_*.log); not deleted")
        if not rep.args["dry_run"]:
            try:
                if not os.listdir(TRACE_DIR):
                    os.rmdir(TRACE_DIR)
            except OSError:
                pass

    man = read_manifest()
    if man:
        tree = os.path.join(BUILD_ROOT, "qemu-" + str(man["qemu_version"]))
        touched = os.path.join(tree, ".bootweaver_touched")
        try:
            n = sum(1 for line in open(touched) if line.strip())
        except OSError:
            n = 0
        if n and os.path.isdir(tree) and not clean:
            rep.keep(touched, "L3", "%d additions a previous firmware made to the QEMU tree; qemu_source.sh reset undoes them when Build starts" % n)

def plugin_version():
    j = load_json(os.path.join(PLUGIN_DIR, ".claude-plugin", "plugin.json"))
    return j.get("version") if isinstance(j, dict) else None

def layer4(rep, root):
    pv = plugin_version()
    if not os.path.isdir(root):
        rep.notes.append("workspace root does not exist: %s" % root)
        return
    if pv is None:
        rep.notes.append("cannot read the plugin version, so workspace versions were not judged")
    ids = [n for n in sorted(os.listdir(root))
           if not n.startswith("_") and not n.startswith(".")
           and os.path.isdir(os.path.join(root, n)) and not os.path.islink(os.path.join(root, n))]
    wipe = rep.args["wipe_workspaces"]
    archive = os.path.join(root, "_archive")
    stamp = real_date("+%Y%m%dT%H%M%S")
    moved_ids = []
    for wid in ids:
        full = os.path.join(root, wid)
        try:
            with open(os.path.join(full, ".bootweaver_version")) as fh:
                ver = fh.read().strip() or None
        except OSError:
            ver = None
        if pv is not None and ver != pv:
            rep.workspaces_old.append({
                "id": wid, "path": full, "version": ver,
                "reason": "no .bootweaver_version marker; the creating version is unknown" if ver is None
                else "made by plugin %s (current %s)" % (ver, pv)})
        if not wipe:
            rep.keep(full, "L4", "work record kept (--wipe-workspaces moves it to the archive)")
            continue
        dest = os.path.join(archive, "%s_%s" % (wid, stamp))
        n = 1
        while os.path.exists(dest):
            dest = os.path.join(archive, "%s_%s-%d" % (wid, stamp, n))
            n += 1
        size = path_bytes(full)
        if not rep.args["dry_run"]:
            try:
                os.makedirs(archive, exist_ok=True)
                shutil.move(full, dest)
            except OSError as exc:
                rep.failed.append("cannot archive %s: %s" % (full, exc))
                continue
        rep.archived.append({"from": full, "to": dest, "bytes": size})
        moved_ids.append(wid)
    if moved_ids:
        active = os.path.join(root, ".active")
        try:
            cur = open(active).read().strip()
        except OSError:
            cur = None
        if cur in moved_ids:
            rep.notes.append(".active points to an archived workspace (%s); the file is left as is" % cur)
        rep.notes.append("archived workspaces are moved, not deleted: %s" % archive)
    inbox = os.path.join(os.path.dirname(root), "inbox")
    if os.path.isdir(inbox):
        rep.keep(inbox, "L4", "firmware drop folder")

USAGE = ("usage: clean_env.sh [--dry-run] [--clean] [--wipe-workspaces] "
         "[--layers L1,L2,L3,L4] [--workspaces-root DIR] | --status")


def main(argv):
    args = {"dry_run": False, "clean": False, "wipe_workspaces": False, "status": False,
            "layers": ["L1", "L2", "L3", "L4"],
            "root": os.path.join(os.getcwd(), "bootweaver/workspaces")}
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--dry-run":
            args["dry_run"] = True
        elif a == "--clean":
            args["clean"] = True
        elif a == "--wipe-workspaces":
            args["wipe_workspaces"] = True
        elif a == "--status":
            args["status"] = True
        elif a == "--layers" and i + 1 < len(argv):
            args["layers"] = [x.strip().upper() for x in argv[i + 1].split(",") if x.strip()]
            i += 1
        elif a == "--workspaces-root" and i + 1 < len(argv):
            args["root"] = argv[i + 1]
            i += 1
        elif a in ("-h", "--help"):
            print(USAGE)
            return 0
        else:
            print("[bootweaver] init: unknown argument: %s" % a, file=sys.stderr)
            print(USAGE, file=sys.stderr)
            return 2
        i += 1
    bad = [x for x in args["layers"] if x not in ("L1", "L2", "L3", "L4")]
    if bad:
        print("[bootweaver] init: unknown layer: %s" % ",".join(bad), file=sys.stderr)
        return 2

    man = read_manifest()
    if args["status"]:
        if man is None:
            print(json.dumps({"status": "unknown", "rebuild_needed": True,
                              "reasons": ["cannot read the environment manifest: %s" % MANIFEST]},
                             ensure_ascii=False))
            return 0
        print(json.dumps(public(inspect_env(man)), ensure_ascii=False, indent=2))
        return 0

    rep = Report(args)
    ran = []
    if "L1" in args["layers"]:
        ran.append("L1")
        layer1(rep)
    if rep.needs_restart:
        rep.notes.append("the session runs a stale version, so cleaning stops here; restart Claude Code and run /bootweaver:init again for L2 and later")
    else:
        if "L2" in args["layers"]:
            ran.append("L2")
            if man is None:
                rep.failed.append("cannot read the environment manifest, L2 skipped: %s" % MANIFEST)
            else:
                layer2(rep, man)
        if "L3" in args["layers"]:
            ran.append("L3")
            layer3(rep)
        if "L4" in args["layers"]:
            ran.append("L4")
            layer4(rep, args["root"])

    notes = list(rep.notes)
    if args["dry_run"]:
        notes.insert(0, "dry-run: nothing changed; removed/archived list what would be removed")
    out = {
        "ok": not rep.needs_restart and not rep.failed,
        "dry_run": args["dry_run"], "clean": args["clean"], "wipe_workspaces": args["wipe_workspaces"],
        "plugin_version": plugin_version(),
        "layers": ran,
        "needs_restart": rep.needs_restart,
        "removed": rep.removed,
        "kept": rep.kept,
        "skipped_no_marker": rep.skipped,
        "workspaces_old": rep.workspaces_old,
        "archived": rep.archived,
        "failed": rep.failed,
        "freed_bytes": sum(r["bytes"] or 0 for r in rep.removed),
        "notes": notes,
    }
    out.update(rep.extra)
    print(json.dumps(out, ensure_ascii=False, indent=2))
    return 0 if out["ok"] else 1

sys.exit(main(sys.argv[1:]))
PY
