#!/usr/bin/env python3
"""
Idempotent patch adding small host queries to sm64ex for the Vision Pro host.

  int sm64unity_menu_active(void)
      1 while the pause menu, a course menu, a dialog box or the options menu is open. The host uses it to stop
      remapping the stick (and masking the C buttons) for Mario in the room while a menu needs the raw input:
      the room stick remap made the pause menu's cursor unmovable on device.

  void sm64unity_play_effect(int effect)
      Plays one of the game's own sound effects (see the table below) for the parkour course in the room.
"""

from pathlib import Path
import sys

MARKER = "/* visionos-bridge-queries-v2 */"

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

/* Order as in SM64Effect (SM64Bridge.swift). */
void sm64unity_play_effect(int effect) {{
    static const s32 effects[] = {{
        SOUND_MENU_ENTER_PIPE, SOUND_MENU_EXIT_PIPE, SOUND_GENERAL_BREAK_BOX, SOUND_GENERAL_COIN,
        SOUND_GENERAL_BOING1, SOUND_GENERAL_RACE_GUN_SHOT, SOUND_MENU_CAMERA_BUZZ, SOUND_MENU_STAR_SOUND,
    }};
    if (effect >= 0 && effect < (int) (sizeof(effects) / sizeof(effects[0]))) play_sound(effects[effect], gDefaultSoundArgs);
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


BRAKE_MARKER = "/* visionos-room-brake-v1 */"
BRAKE_EDITS = [
    ("    if ((m->forwardVel = approach_f32(m->forwardVel, 0.0f, 1.0f, 1.0f)) == 0.0f) {\n        stopped = TRUE;\n    }\n\n    mario_set_forward_vel(m, m->forwardVel);\n    mario_update_moving_sand(m);",
     "    f32 roomDecel = unity_mario_outside() ? 4.0f : 1.0f;\n\n    if ((m->forwardVel = approach_f32(m->forwardVel, 0.0f, roomDecel, roomDecel)) == 0.0f) {\n        stopped = TRUE;\n    }\n\n    mario_set_forward_vel(m, m->forwardVel);\n    mario_update_moving_sand(m);"),
    ("    if (apply_slope_decel(m, 2.0f)) {\n        return set_mario_action(m, ACT_BRAKING_STOP, 0);",
     "    if (apply_slope_decel(m, unity_mario_outside() ? 4.0f : 2.0f)) {\n        return set_mario_action(m, ACT_BRAKING_STOP, 0);"),
]


def apply_brake(sm64ex_dir: Path) -> None:
    """Letting go of the stick, Mario coasts 5-10 cm at his size in the room: nothing on the game's wide grounds, but
    the width of a brick there. Stop him sooner while he is out in the room; in the game nothing changes."""
    target = sm64ex_dir / "src/game/mario_actions_moving.c"
    text = target.read_text(encoding="utf-8")
    if BRAKE_MARKER in text:
        print(f"  [skip] {target.name} already brakes sooner in the room", flush=True)
        return
    for old, new in BRAKE_EDITS:
        if text.count(old) != 1:
            raise RuntimeError(f"Expected braking code not found once in {target}: {old[:70]!r}")
        text = text.replace(old, new)
    target.write_text(f"{BRAKE_MARKER}\nextern int unity_mario_outside(void);\n" + text, encoding="utf-8")
    print(f"  [ok] {target.name}: Mario stops sooner while he is out in the room", flush=True)


def apply(sm64ex_dir: Path) -> None:
    apply_lakitu(sm64ex_dir)
    apply_brake(sm64ex_dir)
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
    print(f"  [ok] Added sm64unity_menu_active() and sm64unity_play_effect() to {target.name}", flush=True)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(f"Usage: {sys.argv[0]} <path-to-build/work/sm64ex>")
    apply(Path(sys.argv[1]))
