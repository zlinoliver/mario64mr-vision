#!/usr/bin/env python3
"""
Idempotent patch for build/work/sm64ex/src/pc/unity_options.inc.h on visionOS/macOS.

Hides options that are unsupported on Apple Vision Pro from the in-game Graphics menu:
  - UNITY_OPT_REFRESH (managed by Compositor Services)
  - UNITY_OPT_RESOLUTION (managed by Compositor Services)
  - UNITY_OPT_ANTIALIASING (MSAA deferred; avoid showing misleading "4x" when sampleCount=1)
  - UNITY_OPT_SHARPENING (Quest-only)
  - UNITY_OPT_HANDS (visionOS uses system passthrough hands)

IMPORTANT: Because each DEF_OPT_CHOICE binds directly to &gUnityOptions[UNITY_OPT_*],
hiding these entries from optsGraphics[] does NOT change enum UnityOption or
gUnityOptions[] layout/indices.
"""

from pathlib import Path
import sys

MARKER = "/* visionos-options-patched-v2 */"

HIDDEN_LINES = [
    "    DEF_OPT_CHOICE( mrMenuStr[4], &gUnityOptions[UNITY_OPT_REFRESH], mrRateChoices ),",
    "    DEF_OPT_CHOICE( mrMenuStr[5], &gUnityOptions[UNITY_OPT_RESOLUTION], mrScaleChoices ),",
    "    DEF_OPT_CHOICE( mrMenuStr[6], &gUnityOptions[UNITY_OPT_ANTIALIASING], mrAaChoices ),",
    "    DEF_OPT_CHOICE( mrMenuStr[9], &gUnityOptions[UNITY_OPT_SHARPENING], mrSharpenChoices ),",
    "    DEF_OPT_CHOICE( mrMenuStr[11], &gUnityOptions[UNITY_OPT_HANDS], mrHandsChoices ),",
]

ANCHOR = "static struct Option optsGraphics[] = {"


def apply(sm64ex_dir: Path) -> None:
    target = sm64ex_dir / "src/pc/unity_options.inc.h"
    if not target.exists():
        raise FileNotFoundError(f"Expected {target} to exist after patch_sm64ex.prepare()")

    text = target.read_text(encoding="utf-8")
    if MARKER in text:
        print(f"  [skip] {target.name} already patched for visionOS options", flush=True)
        return

    if ANCHOR not in text:
        raise RuntimeError(f"Anchor not found in {target}: {ANCHOR!r}")

    for line in HIDDEN_LINES:
        if line not in text:
            raise RuntimeError(f"Expected option entry not found in {target}: {line!r}")

    patched = f"{MARKER}\n" + text
    for line in HIDDEN_LINES:
        patched = patched.replace(line, f"    /* hidden on visionOS: {line.strip()} */", 1)

    target.write_text(patched, encoding="utf-8")
    print(f"  [ok] Patched {target.name}: hid {len(HIDDEN_LINES)} unsupported visionOS menu items", flush=True)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(f"Usage: {sys.argv[0]} <path-to-build/work/sm64ex>")
    apply(Path(sys.argv[1]))
