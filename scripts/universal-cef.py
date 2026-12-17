#!/usr/bin/env python3
"""Makes a universal (arm64 + x86_64) CEF dist from an arm64 one and an x64 one of the same engine.

Usage: scripts/universal-cef.py ARM64_DIST X64_DIST OUT

The two dists are scripts/build-codec-cef.sh's (--arch arm64 and --arch x64, the same CEF version, patches and source),
or CEF's own stock ones. OUT is made anew (beside it as OUT.partial until it is whole, then renamed): every Mach-O file
both dists have becomes one file with both slices (`lipo -create`: the framework, its dylibs, libcef_dll_wrapper.a),
and every other file must be the same bytes in both, as Chrome's own universalizer requires. A file with its arch in
its name (v8_context_snapshot.arm64.bin, webui_code_cache.x86_64.pak) is in one dist only, and is taken from it. The
exceptions are the records that are per arch by nature:
- SOURCE-INPUTS.sha256 (what each build compiled: its out dir's generated files differ): the arm64 dist's stays, and
  the x64 dist's comes along as SOURCE-INPUTS-x86_64.sha256. SOURCE-STATE.diff must be the same: both arches built
  exactly the same source.
- The framework's Info.plist: everything must be the same apart from DewSourceInputsSHA256 and DewPGOProfile (each
  arch's own Chrome profile). The arm64 values stay under their names; the x64 ones go under the same name with
  "-x86_64" after it.
The crash symbols (symbols/) stay in each arch's own dist: they are looked up by each slice's UUID. OUT has none.
Left out too: Debug/ (a stock dist's Debug framework, which the app never links), and everything under build/ but
build/libcef_dll_wrapper/libcef_dll_wrapper.a: the rest is each arch's own CMake build tree from making the wrapper
(caches, ninja logs, compiler probes), never the same across arches and never used from the dist.

Exits 1, with every file that stopped it, when the dists don't make one engine: a Mach-O file in one only, or not of
its dist's arch alone, a file that differs and isn't one of the records above, or a file in one only without its arch
in its name.
"""
import os
import plistlib
import re
import shutil
import subprocess
import sys
from pathlib import Path

ARCHS = ("arm64", "x86_64")
LEFT_OUT = {"symbols", "Debug"}   # top-level folders OUT doesn't take
WRAPPER = "build/libcef_dll_wrapper/libcef_dll_wrapper.a"   # the one file OUT takes from build/
ARCH_NAMED = re.compile(r"(^|[._-])(arm64|x86_64)([._-]|$)")
PLIST = "Release/Chromium Embedded Framework.framework/Resources/Info.plist"
PER_ARCH_PLIST_KEYS = ("DewSourceInputsSHA256", "DewPGOProfile")
INPUTS = "SOURCE-INPUTS.sha256"
MACHO_MAGIC = {b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xfe\xed\xfa\xce",
               b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}


def files(dist):
    """Every file and symlink under the dist, by path relative to it, without what OUT leaves out (LEFT_OUT, and
    build/ but the wrapper)."""
    found = {}
    for folder, dirs, names in os.walk(dist):
        rel = Path(folder).relative_to(dist)
        if rel == Path("."):
            dirs[:] = [d for d in dirs if d not in LEFT_OUT]
        for name in names + [d for d in dirs if (Path(folder) / d).is_symlink()]:
            path = str(rel / name) if rel != Path(".") else name
            if path.startswith("build/") and path != WRAPPER:
                continue
            found[path] = Path(folder) / name
    return found


def is_macho(path):
    """A Mach-O file, thin or fat, or a static library (`ar` archive) lipo can read."""
    if path.is_symlink() or not path.is_file():
        return False
    with open(path, "rb") as f:
        head = f.read(8)
    if head[:4] in MACHO_MAGIC:
        return True
    return head == b"!<arch>\n" and subprocess.run(["lipo", "-archs", str(path)], capture_output=True).returncode == 0


def archs(path):
    result = subprocess.run(["lipo", "-archs", str(path)], capture_output=True, text=True)
    return sorted(result.stdout.split()) if result.returncode == 0 else None


def same(a, b):
    if a.is_symlink() or b.is_symlink():
        return a.is_symlink() and b.is_symlink() and os.readlink(a) == os.readlink(b)
    return a.stat().st_size == b.stat().st_size and a.read_bytes() == b.read_bytes()


def merged_plist(arm, x64, problems):
    with open(arm, "rb") as f:
        a = plistlib.load(f)
    with open(x64, "rb") as f:
        x = plistlib.load(f)
    rest = sorted(k for k in set(a) | set(x) if k not in PER_ARCH_PLIST_KEYS and a.get(k) != x.get(k))
    if rest:
        problems.append(f"{PLIST}: differs in {', '.join(rest)}")
        return None
    for key in PER_ARCH_PLIST_KEYS:
        if key in x:
            a[f"{key}-x86_64"] = x[key]
    return plistlib.dumps(a, fmt=plistlib.FMT_XML)


def main(argv):
    if len(argv) != 3:
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 2
    arm_dist, x64_dist, out = (Path(p) for p in argv)
    for dist in (arm_dist, x64_dist):
        if not dist.is_dir():
            print(f"no dist at {dist}", file=sys.stderr)
            return 2
    arm, x64 = files(arm_dist), files(x64_dist)
    partial = out.with_name(out.name + ".partial")
    shutil.rmtree(partial, ignore_errors=True)
    partial.mkdir(parents=True)
    problems, lipos = [], 0

    def place(rel, source=None, data=None, name=None):
        target = partial / (name or rel)
        target.parent.mkdir(parents=True, exist_ok=True)
        if data is not None:
            target.write_bytes(data)
            shutil.copymode(source, target)
        elif source.is_symlink():
            os.symlink(os.readlink(source), target)
        else:
            shutil.copy2(source, target)

    for rel in sorted(set(arm) | set(x64)):
        a, x = arm.get(rel), x64.get(rel)
        if a is None or x is None:
            only, path = ("arm64", a) if x is None else ("x86_64", x)
            named = ARCH_NAMED.search(Path(rel).name)
            if is_macho(path):
                problems.append(f"{rel}: a Mach-O file only the {only} dist has")
            elif not named or named.group(2) != only:
                problems.append(f"{rel}: only the {only} dist has it, and its name doesn't say {only}")
            else:
                place(rel, path)
            continue
        if is_macho(a) or is_macho(x):
            wrong = [f"the {arch} dist's is {archs(p) or 'not Mach-O'}" for arch, p in (("arm64", a), ("x86_64", x))
                     if archs(p) != [arch]]
            if wrong:
                problems.append(f"{rel}: {'; '.join(wrong)}")
                continue
            target = partial / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            made = subprocess.run(["lipo", "-create", str(a), str(x), "-output", str(target)],
                                  capture_output=True, text=True)
            if made.returncode != 0:
                problems.append(f"{rel}: lipo -create failed: {made.stderr.strip()[-300:]}")
                continue
            shutil.copymode(a, target)
            lipos += 1
        elif same(a, x):
            place(rel, a)
        elif rel == INPUTS:
            place(rel, a)
            place(rel, x, name="SOURCE-INPUTS-x86_64.sha256")
        elif rel == PLIST:
            data = merged_plist(a, x, problems)
            if data is not None:
                place(rel, a, data=data)
        else:
            problems.append(f"{rel}: the two dists' differ")
    if problems:
        shutil.rmtree(partial, ignore_errors=True)
        print(f"not a universal engine: {len(problems)} file(s) don't make one:", file=sys.stderr)
        for problem in problems:
            print(f"  {problem}", file=sys.stderr)
        return 1
    for rel, path in files(partial).items():   # the result, checked as the app's build will read it
        if is_macho(path) and archs(path) != sorted(ARCHS):
            print(f"{rel} in the result is {archs(path)}, not {' and '.join(ARCHS)}", file=sys.stderr)
            shutil.rmtree(partial, ignore_errors=True)
            return 1
    shutil.rmtree(out, ignore_errors=True)
    partial.rename(out)
    print(f"universal engine: {out} ({lipos} Mach-O files with both slices)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
