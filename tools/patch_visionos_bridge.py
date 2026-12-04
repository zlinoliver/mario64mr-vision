#!/usr/bin/env python3
"""
Idempotent patch adding small host queries to sm64ex for the Vision Pro host.

  int sm64unity_menu_active(void)
      1 while the pause menu, a course menu, a dialog box or the options menu is open. The host uses it to stop
      remapping the stick (and masking the C buttons) for Mario in the room while a menu needs the raw input:
      the room stick remap made the pause menu's cursor unmovable on device.
"""

from pathlib import Path
import sys

MARKER = "/* visionos-bridge-queries-v1 */"

CODE = f"""
{MARKER}
extern s16 gMenuMode;
extern s16 gDialogID;
#ifdef EXT_OPTIONS_MENU
extern u8 optmenu_open;
#endif
int sm64unity_menu_active(void) {{
    int open = gMenuMode != -1 || gDialogID != -1;
#ifdef EXT_OPTIONS_MENU
    open = open || optmenu_open != 0;
#endif
    return open;
}}
"""


LAKITU_MARKER = "/* visionos-lakitu-room-v1 */"
LAKITU_OLD = "} else if (cur_obj_update_dialog_with_cutscene(2, DIALOG_UNK2_FLAG_0, CUTSCENE_DIALOG, DIALOG_034) != 0) {"
LAKITU_NEW = "} else if (!unity_mario_outside() && cur_obj_update_dialog_with_cutscene(2, DIALOG_UNK2_FLAG_0, CUTSCENE_DIALOG, DIALOG_034) != 0) {"


def apply_lakitu(sm64ex_dir: Path) -> None:
    """The castle-grounds intro Lakitu flies to Mario and starts its dialog within 5000 units. With Mario out in
    the room his room coordinates are read as game coordinates, so the dialog started there and froze him (the
    game camera is frozen while he is out); sending him back mid-dialog left him floating with no dialog box.
    Hold the dialog while Mario is out: once he is back Lakitu reaches him and talks as usual."""
    target = sm64ex_dir / "src/game/behaviors/camera_lakitu.inc.c"
    text = target.read_text(encoding="utf-8")
    if LAKITU_MARKER in text:
        print(f"  [skip] {target.name} already holds the Lakitu dialog while Mario is out", flush=True)
        return
    if LAKITU_OLD not in text:
        raise RuntimeError(f"Expected Lakitu dialog line not found in {target}")
    text = f"{LAKITU_MARKER}\nextern int unity_mario_outside(void);\n" + text.replace(LAKITU_OLD, LAKITU_NEW, 1)
    target.write_text(text, encoding="utf-8")
    print(f"  [ok] {target.name}: Lakitu intro dialog waits while Mario is out in the room", flush=True)


def apply(sm64ex_dir: Path) -> None:
    apply_lakitu(sm64ex_dir)
    target = sm64ex_dir / "src/game/ingame_menu.c"
    if not target.exists():
        raise FileNotFoundError(f"Expected {target} to exist after patch_sm64ex.prepare()")
    text = target.read_text(encoding="utf-8")
    if MARKER in text:
        print(f"  [skip] {target.name} already has the Vision Pro host queries", flush=True)
        return
    if "s16 gMenuMode = -1;" not in text or "s16 gDialogID = -1;" not in text:
        raise RuntimeError(f"Expected gMenuMode / gDialogID definitions not found in {target}")
    target.write_text(text + CODE, encoding="utf-8")
    print(f"  [ok] Added sm64unity_menu_active() to {target.name}", flush=True)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(f"Usage: {sys.argv[0]} <path-to-build/work/sm64ex>")
    apply(Path(sys.argv[1]))
