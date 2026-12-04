#!/usr/bin/env python3
"""
Build libsm64game-<platform>.a (macOS / visionOS / visionOS Simulator), SM64Game.xcframework,
and base.zip for Mario 64 MR on Apple platforms.

Reuses upstream mario64mr (third_party/mario64mr, fetched by tools/fetch_upstream.sh) install_mario64mr.py and native/fullgame/patch_sm64ex.py by importing them.
All outputs and intermediate build directories are placed under build/ (gitignored).
"""
import argparse
import os
import shutil
import stat
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
BRIDGE_HEADERS = REPO_ROOT / "Core/SM64Bridge/include"


def load_upstream(upstream_dir: Path):
    upstream_dir = upstream_dir.resolve()
    installer_path = upstream_dir / "install_mario64mr.py"
    if not installer_path.is_file():
        sys.exit(f"Upstream install_mario64mr.py not found at {installer_path}")
    sys.path.insert(0, str(upstream_dir))
    sys.path.insert(0, str(upstream_dir / "native/fullgame"))
    import install_mario64mr  # noqa: E402
    import patch_sm64ex  # noqa: E402
    return install_mario64mr, patch_sm64ex


def write_executable(path: Path, content: str):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def make_platform_wrappers(work: Path, platform_name: str, sdk: str, target: str):
    wrapper_dir = work / "wrappers" / platform_name
    obj_list_file = work / f"objs_{platform_name}.txt"
    cc = wrapper_dir / "cc"
    cxx = wrapper_dir / "cxx"
    ld = wrapper_dir / "ld"

    write_executable(
        cc,
        f"#!/bin/sh\nexec /usr/bin/xcrun -sdk {sdk} clang -target {target} \"$@\"\n",
    )
    write_executable(
        cxx,
        f"#!/bin/sh\nexec /usr/bin/xcrun -sdk {sdk} clang++ -target {target} \"$@\"\n",
    )
    # Capture the exact object files make passes to LD and touch the output target so make succeeds.
    write_executable(
        ld,
        f"""#!{sys.executable}
import os, sys
from pathlib import Path

objs = []
out_file = None
args = sys.argv[1:]
i = 0
while i < len(args):
    a = args[i]
    if a == "-o" and i + 1 < len(args):
        out_file = args[i + 1]
        i += 2
        continue
    if a.startswith("-o") and len(a) > 2:
        out_file = a[2:]
        i += 1
        continue
    if a.endswith(".o") or a.endswith(".a"):
        objs.append(os.path.abspath(a))
    i += 1

Path({str(obj_list_file)!r}).write_text("\\n".join(objs) + "\\n")
if out_file:
    Path(out_file).parent.mkdir(parents=True, exist_ok=True)
    Path(out_file).write_bytes(b"")
""",
    )
    return cc, cxx, ld, obj_list_file


def verify_exported_symbols(archive_path: Path):
    output = subprocess.check_output(["nm", "-gU", str(archive_path)], text=True)
    exported = []
    unexpected = []
    for line in output.splitlines():
        parts = line.split()
        if len(parts) < 3:
            continue
        sym_type, sym_name = parts[1], parts[2]
        if sym_type.isupper() and sym_type != "U":
            exported.append(sym_name)
            if not sym_name.startswith("_sm64unity_"):
                unexpected.append(f"{sym_type} {sym_name}")
    if unexpected:
        sys.exit(
            f"{archive_path}: unexpected exported symbols (expected only _sm64unity_*): "
            + ", ".join(unexpected[:10])
        )
    if not exported:
        sys.exit(f"{archive_path}: no _sm64unity_* symbols exported!")
    print(f"Verified {archive_path.name}: {len(exported)} exported _sm64unity_* symbols (no conflicts)", flush=True)


def build_platform(
    upstream_installer,
    sm64ex_dir: Path,
    work: Path,
    out: Path,
    platform_name: str,
    sdk: str,
    target: str,
):
    print(f"== Building libsm64game-{platform_name}.a ({sdk}, {target})", flush=True)
    cc, cxx, ld, obj_list_file = make_platform_wrappers(work, platform_name, sdk, target)
    build_dir = f"build/us_{platform_name}_60_ext"
    flags = "-Wno-error=implicit-function-declaration -Wno-error=int-conversion -Wno-error=incompatible-pointer-types"
    jobs = str(os.cpu_count() or 4)

    upstream_installer.run(
        [
            "make",
            "-j" + jobs,
            "HOST_OS=Linux",
            "OSX_BUILD=0",
            "BUILD_DIR=" + build_dir,
            "CC=" + str(cc),
            "CXX=" + str(cxx),
            "LD=" + str(ld),
            "CPP=" + str(cc) + " -E -P -x c",
            "RENDER_API=UNITY",
            "WINDOW_API=UNITY",
            "AUDIO_API=UNITY",
            "CONTROLLER_API=UNITY",
            "NOEXTRACT=1",
            "EXTERNAL_DATA=1",
            "EXT_OPTIONS_MENU=1",
            "TEXTURE_FIX=0",
            "BETTERCAMERA=0",
            "NODRAWINGDISTANCE=0",
            "LDFLAGS=",
            "OPT_FLAGS=-O2 -fPIC -fno-common " + flags,
            f"CC_CHECK={cc} -fsyntax-only -fPIC -Isrc -Iinclude -I. -I{build_dir} -I{build_dir}/include "
            f"-DVERSION_US -D_LANGUAGE_C -DNON_MATCHING -DAVOID_UB -DF3DEX_GBI_2E -DRAPI_UNITY -DWAPI_UNITY "
            f"-DAAPI_UNITY {flags}",
        ],
        cwd=sm64ex_dir,
    )

    if not obj_list_file.is_file():
        sys.exit(f"Object list file not generated: {obj_list_file}")
    objs = [line.strip() for line in obj_list_file.read_text().splitlines() if line.strip()]
    if not objs:
        sys.exit(f"No object files captured for {platform_name}")

    merged_obj = work / f"libsm64game-{platform_name}-merged.o"
    archive_path = out / f"libsm64game-{platform_name}.a"
    archive_path.parent.mkdir(parents=True, exist_ok=True)

    # Relocatable link merges all sm64ex object files and localizes every symbol except _sm64unity_*.
    upstream_installer.run(
        [
            "/usr/bin/xcrun",
            "-sdk",
            sdk,
            "ld",
            "-r",
            "-arch",
            "arm64",
            "-exported_symbol",
            "_sm64unity_*",
            "-filelist",
            str(obj_list_file),
            "-o",
            str(merged_obj),
        ]
    )
    upstream_installer.run(
        [
            "/usr/bin/xcrun",
            "-sdk",
            sdk,
            "libtool",
            "-static",
            "-o",
            str(archive_path),
            str(merged_obj),
        ]
    )
    verify_exported_symbols(archive_path)
    print(f"Built {archive_path} ({archive_path.stat().st_size / 1e6:.2f} MB)", flush=True)


def create_xcframework(upstream_installer, out: Path):
    libs = [
        out / "libsm64game-macos.a",
        out / "libsm64game-xros.a",
        out / "libsm64game-xrsimulator.a",
    ]
    missing = [str(p) for p in libs if not p.is_file()]
    if missing:
        sys.exit(f"Cannot create SM64Game.xcframework; missing static libraries: {', '.join(missing)}")
    if not (BRIDGE_HEADERS / "sm64_bridge.h").is_file():
        sys.exit(f"Bridge header not found: {BRIDGE_HEADERS / 'sm64_bridge.h'}")

    xcfw = out / "SM64Game.xcframework"
    if xcfw.exists():
        shutil.rmtree(xcfw)

    cmd = ["xcodebuild", "-create-xcframework"]
    for lib in libs:
        cmd += ["-library", str(lib), "-headers", str(BRIDGE_HEADERS)]
    cmd += ["-output", str(xcfw)]
    print("== Creating SM64Game.xcframework", flush=True)
    upstream_installer.run(cmd)
    print(f"Created {xcfw}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rom", type=Path, required=True, help="Path to unmodified Super Mario 64 (USA) ROM")
    parser.add_argument(
        "--platform",
        choices=("macos", "xros", "xrsimulator", "all"),
        default="all",
        help="Target platform to build (default: all)",
    )
    parser.add_argument(
        "--upstream",
        type=Path,
        default=None,
        help="Path to the upstream mario64mr checkout (default: third_party/mario64mr, else ../mario64mr)",
    )
    parser.add_argument(
        "--work",
        type=Path,
        default=REPO_ROOT / "build/work",
        help="Working directory for sm64ex checkout and intermediates (default: build/work)",
    )
    parser.add_argument(
        "--out",
        type=Path,
        default=REPO_ROOT / "build",
        help="Output directory for static libs, SM64Game.xcframework, and base.zip (default: build)",
    )
    parser.add_argument("--macos-target", default="arm64-apple-macos15.0", help="Clang target triple for macOS")
    parser.add_argument("--xros-target", default="arm64-apple-xros26.0", help="Clang target triple for visionOS")
    parser.add_argument(
        "--xrsimulator-target",
        default="arm64-apple-xros26.0-simulator",
        help="Clang target triple for visionOS Simulator",
    )
    parser.add_argument(
        "--skip-pack",
        action="store_true",
        help="Skip only the final base.zip zipping step (still runs prepare_pack and build_pack so assets exist)",
    )
    parser.add_argument(
        "--no-xcframework",
        action="store_true",
        help="Do not package SM64Game.xcframework after building",
    )
    args = parser.parse_args()

    if args.upstream is None:
        candidates = [REPO_ROOT / "third_party/mario64mr", REPO_ROOT.parent / "mario64mr"]
        args.upstream = next((c for c in candidates if (c / "install_mario64mr.py").is_file()), candidates[0])
        if not (args.upstream / "install_mario64mr.py").is_file():
            sys.exit("Upstream mario64mr not found. Run tools/fetch_upstream.sh first (or pass --upstream).")
    upstream_installer, patch_sm64ex = load_upstream(args.upstream)

    try:
        rom = upstream_installer.read_rom(args.rom)
    except upstream_installer.RomError as problem:
        sys.exit(str(problem))

    for tool in ("git", "make", "patch", "xcrun", "xcodebuild"):
        if shutil.which(tool) is None:
            sys.exit(f"Required tool not found: {tool}")

    work = args.work.resolve()
    out = args.out.resolve()
    work.mkdir(parents=True, exist_ok=True)
    out.mkdir(parents=True, exist_ok=True)

    sm64ex_dir = work / "sm64ex"
    print("== Fetching pinned sm64ex revision", flush=True)
    rev = upstream_installer.SM64EX_REVISION
    have_rev = (sm64ex_dir / ".git").is_dir() and subprocess.run(
        ["git", "cat-file", "-e", f"{rev}^{{commit}}"], cwd=sm64ex_dir,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
    if have_rev:
        # Already fetched: skip the network round trip (same checkout the upstream fetch() ends with).
        print(f"   sm64ex {rev[:7]} already present; checking it out without fetching", flush=True)
        subprocess.run(["git", "checkout", "--quiet", "--force", "--detach", rev], cwd=sm64ex_dir, check=True)
    else:
        upstream_installer.fetch(
            upstream_installer.SM64EX,
            rev,
            sm64ex_dir,
            shallow=True,
        )

    print("== Preparing and extracting ROM assets", flush=True)
    upstream_installer.prepare_pack(sm64ex_dir, rom)
    upstream_installer.build_pack(sm64ex_dir)

    base_zip_out = out / "base.zip"
    if args.skip_pack:
        print("== Skipping final base.zip packaging (--skip-pack)", flush=True)
    else:
        print("== Packaging base.zip", flush=True)
        pack_staging = work / "pack_out"
        pack_staging.mkdir(parents=True, exist_ok=True)
        upstream_installer.pack(sm64ex_dir, pack_staging)
        shutil.copy2(pack_staging / "sm64/res/base.zip", base_zip_out)
        print(f"Copied {base_zip_out} ({base_zip_out.stat().st_size / 1e6:.2f} MB)", flush=True)

    print("== Applying upstream Mario 64 MR patches to sm64ex", flush=True)
    patch_sm64ex.prepare(sm64ex_dir, rom, sixty=True, external_data=True)
    for demo in (sm64ex_dir / "assets/demos").glob("*.bin"):
        demo.write_bytes(bytes(4))

    print("== Applying arbitrary-t interpolation patch", flush=True)
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import patch_arbitrary_t
    patch_arbitrary_t.apply(sm64ex_dir)

    print("== Applying visionOS options menu patch", flush=True)
    import patch_visionos_options
    patch_visionos_options.apply(sm64ex_dir)

    print("== Applying Vision Pro host query patch", flush=True)
    import patch_visionos_bridge
    patch_visionos_bridge.apply(sm64ex_dir)

    platforms = []
    if args.platform in ("macos", "all"):
        platforms.append(("macos", "macosx", args.macos_target))
    if args.platform in ("xros", "all"):
        platforms.append(("xros", "xros", args.xros_target))
    if args.platform in ("xrsimulator", "all"):
        platforms.append(("xrsimulator", "xrsimulator", args.xrsimulator_target))

    for platform_name, sdk, target in platforms:
        build_platform(upstream_installer, sm64ex_dir, work, out, platform_name, sdk, target)

    if not args.no_xcframework and (
        args.platform == "all"
        or all((out / f"libsm64game-{p}.a").is_file() for p in ("macos", "xros", "xrsimulator"))
    ):
        create_xcframework(upstream_installer, out)

    print("== Done", flush=True)


if __name__ == "__main__":
    main()
