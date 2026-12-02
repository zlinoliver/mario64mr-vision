/*
 * Stage 3 (B6) End-to-End Carry, Room Table, Palm Stand & Coin Touch Verification
 *
 * Exercises the full Stage 3 workflow using a synthetic room mesh (floor at y=0 +
 * 80 cm table at y=1600 with s_room = 0.0005 m/unit) and simulated hand inputs:
 *  1. Grab Mario outside castle (mode 1)
 *  2. Pull Mario out of window into room (mode 2)
 *  3. Release 20 cm (400 units) above the 80 cm table (mode 3)
 *  4. Verify Mario lands on table and sm64unity_room_floor() == table height (1600)
 *  5. Push stick to walk Mario off the table edge -> falls to floor (y == 0)
 *  6. Grab Mario again and put back into window (mode 0)
 *  7. Stand Mario on a simulated palm (room_hands) and move palm via displace() -> Mario moves with it
 *  8. Touch a yellow coin with game-coordinate palm triangles (game_hands) -> coin count += 1
 */

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ultra64.h>
#include "sm64.h"
#include "types.h"
#include "object_fields.h"
#include "model_ids.h"
#include "behavior_data.h"
#include "game/object_list_processor.h"
#include "game/spawn_object.h"
#include "game/level_update.h"
#include "game/area.h"
#include "game/object_helpers.h"
#include "game/mario.h"
#include "pc/cliopts.h"
#include "sm64_bridge.h"

static int failures = 0;
#define CHECK(cond, ...) do { \
    if (cond) { printf("  [PASS] " __VA_ARGS__); printf("\n"); } \
    else { printf("  [FAIL] " __VA_ARGS__); printf("\n"); failures++; } \
} while (0)

static void step(uint16_t btn, int8_t sx, int8_t sy) {
    sm64unity_audio_buffered(1100);
    sm64unity_tick(btn, sx, sy);
    sm64unity_render_at(1.0f / 3.0f);
    sm64unity_render_at(2.0f / 3.0f);
    sm64unity_render_at(1.0f);
}

static void steps(int n, uint16_t btn, int8_t sx, int8_t sy) {
    for (int i = 0; i < n; i++) step(btn, sx, sy);
}

static int append_quad(int16_t *dst, int offset_tris, int x0, int z0, int x1, int z1, int y) {
    int16_t v[18] = {
        (int16_t)x0, (int16_t)y, (int16_t)z0,
        (int16_t)x0, (int16_t)y, (int16_t)z1,
        (int16_t)x1, (int16_t)y, (int16_t)z1,
        (int16_t)x0, (int16_t)y, (int16_t)z0,
        (int16_t)x1, (int16_t)y, (int16_t)z1,
        (int16_t)x1, (int16_t)y, (int16_t)z0
    };
    memcpy(dst + offset_tris * 9, v, sizeof(v));
    return offset_tris + 2;
}

int main(int argc, char **argv) {
    const char *save_dir = (argc > 1) ? argv[1] : ".";
    gCLIOpts.SkipIntro = 1;
    if (!sm64unity_init(save_dir)) {
        fprintf(stderr, "sm64unity_init failed (err=%d)\n", sm64unity_error());
        return 1;
    }
    sm64unity_mr_geometry(1);

    // Enter Castle Grounds (stage 3)
    for (int i = 0; i < 2000 && sm64unity_stage() != 2; i++) {
        step((i % 20 < 2) ? START_BUTTON : 0, 0, 0);
    }
    for (int i = 0; i < 2000 && (sm64unity_stage() != 3 || !gMarioObject || gCurrLevelNum != LEVEL_CASTLE_GROUNDS); i++) {
        sm64unity_cursor(1, 62, 77);
        step((i % 20 < 2) ? A_BUTTON : 0, 0, 0);
    }
    sm64unity_cursor(0, 0, 0);
    steps(180, 0, 0, 0);

    float mstate[8] = {0};
    int mstatus = sm64unity_mario(mstate);
    printf("Castle Grounds ready: status=%d pos=(%.1f, %.1f, %.1f)\n", mstatus, mstate[0], mstate[1], mstate[2]);
    CHECK(mstatus == 2, "Mario controllable in Castle Grounds (status=%d)", mstatus);

    // Synthetic room mesh: s_room = 0.0005 m/unit
    // Floor: 6m x 6m at y=0 (-3000..3000); Table: 0.6m x 0.45m at y=1600 (80 cm high)
    const float s_room = 0.0005f;
    const float table_h_units = 0.80f / s_room; // 1600.0
    int16_t room_tris[4 * 9];
    int ntris = 0;
    ntris = append_quad(room_tris, ntris, -3000, -3000, 3000, 3000, 0);
    ntris = append_quad(room_tris, ntris, -600, -450, 600, 450, (int)table_h_units);
    int surf_count = sm64unity_room_mesh(room_tris, ntris);
    printf("Synthetic room mesh: s_room=%.4f m/unit, coverage=±%.1f m, tris=%d -> surfaces=%d\n",
           s_room, 8000.0f * s_room, ntris, surf_count);
    CHECK(surf_count == 4, "room_mesh accepted 4 surfaces (got %d)", surf_count);

    float orig_pos[3] = { mstate[0], mstate[1], mstate[2] };

    // Step 1: Grab Mario in game (mode 1)
    int ok1 = sm64unity_carry(1, orig_pos[0], orig_pos[1] + 150.0f, orig_pos[2], 0, 0, 0);
    step(0, 0, 0);
    CHECK(ok1 == 1 && sm64unity_carry_mode() == 1, "Step 1: grabbed Mario in game (mode=%d)", sm64unity_carry_mode());

    // Step 2: Pull Mario out of window into room (mode 2)
    int ok2 = sm64unity_carry(2, 0.0f, table_h_units + 400.0f, 0.0f, 0, 0, 0);
    step(0, 0, 0);
    CHECK(ok2 == 1 && sm64unity_carry_mode() == 2, "Step 2: pulled Mario into room (mode=%d)", sm64unity_carry_mode());

    // Step 3: Release 20 cm (400 units) above the 80 cm table (mode 3)
    int ok3 = sm64unity_carry(3, 0.0f, table_h_units + 400.0f, 0.0f, 0, 0, 0);
    CHECK(ok3 == 1 && sm64unity_carry_mode() == 3, "Step 3: released 20 cm above table (mode=%d)", sm64unity_carry_mode());

    // Step 4: Mario lands on table; room_floor equals table height (1600)
    steps(50, 0, 0, 0);
    sm64unity_mario(mstate);
    float rf_table = sm64unity_room_floor(mstate[0], mstate[1] + 100.0f, mstate[2]);
    CHECK(fabsf(rf_table - table_h_units) < 1.0f, "Step 4a: sm64unity_room_floor=%.1f == table %.1f", rf_table, table_h_units);
    CHECK(fabsf(mstate[1] - table_h_units) < 5.0f && sm64unity_carry_mode() == 3,
          "Step 4b: Mario landed on table at (%.1f, %.1f, %.1f)", mstate[0], mstate[1], mstate[2]);

    // Step 5: Push stick to walk Mario off the edge of the table -> falls to floor (y == 0)
    int fell_to_floor = 0;
    for (int t = 0; t < 180; t++) {
        step(0, 80, 0);
        sm64unity_mario(mstate);
        if (mstate[1] < 5.0f && fabsf(mstate[4]) < 1.0f) {
            fell_to_floor = 1;
            break;
        }
    }
    CHECK(fell_to_floor && sm64unity_carry_mode() == 3 && fabsf(mstate[1]) < 5.0f,
          "Step 5: walked off table edge and landed on floor (pos=(%.1f, %.1f, %.1f), mode=%d)",
          mstate[0], mstate[1], mstate[2], sm64unity_carry_mode());

    // Step 6: Grab again and put back into window (mode 0)
    int ok6a = sm64unity_carry(2, mstate[0], mstate[1] + 200.0f, mstate[2], 0, 0, 0);
    step(0, 0, 0);
    int ok6b = sm64unity_carry(0, orig_pos[0], orig_pos[1] + 100.0f, orig_pos[2], 0, 0, 0);
    steps(45, 0, 0, 0);
    sm64unity_mario(mstate);
    CHECK(ok6a == 1 && ok6b == 1 && sm64unity_carry_mode() == 0,
          "Step 6: returned Mario to game window (mode=%d, pos=(%.1f, %.1f, %.1f))",
          sm64unity_carry_mode(), mstate[0], mstate[1], mstate[2]);

    // Step 7: Stand Mario on simulated palm in room and move palm via displace()
    int16_t palm_tris[2 * 9];
    float palm_x = 0.0f, palm_y = 600.0f, palm_z = 0.0f;
    append_quad(palm_tris, 0, (int)(palm_x - 250), (int)(palm_z - 250), (int)(palm_x + 250), (int)(palm_z + 250), (int)palm_y);
    int hand_added = sm64unity_room_hands(palm_tris, 2);
    sm64unity_carry(2, palm_x, palm_y + 120.0f, palm_z, 0, 0, 0);
    step(0, 0, 0);
    sm64unity_carry(3, palm_x, palm_y + 120.0f, palm_z, 0, 0, 0);
    int stood_on_hand = 0;
    for (int t = 0; t < 40; t++) {
        step(0, 0, 0);
        if (sm64unity_mario_on_hand() == 1) { stood_on_hand = 1; break; }
    }
    sm64unity_mario(mstate);
    float start_x = mstate[0], start_y = mstate[1];
    sm64unity_hold_camera(2);
    for (int t = 0; t < 20; t++) {
        float dx = 15.0f, dy = 5.0f;
        palm_x += dx; palm_y += dy;
        append_quad(palm_tris, 0, (int)(palm_x - 250), (int)(palm_z - 250), (int)(palm_x + 250), (int)(palm_z + 250), (int)palm_y);
        sm64unity_room_hands(palm_tris, 2);
        sm64unity_displace(dx, dy, 0.0f);
        step(0, 0, 0);
    }
    sm64unity_mario(mstate);
    sm64unity_room_hands(NULL, 0);
    sm64unity_hold_camera(0);
    CHECK(hand_added == 2 && stood_on_hand == 1 && (mstate[0] - start_x) > 200.0f && (mstate[1] - start_y) > 60.0f,
          "Step 7: Mario stood on room palm (on_hand=%d) and moved with palm (dx=%.1f, dy=%.1f)",
          stood_on_hand, mstate[0] - start_x, mstate[1] - start_y);

    // Return Mario to game for Step 8 (hand touching coin in game coordinates)
    sm64unity_carry(0, orig_pos[0], orig_pos[1] + 100.0f, orig_pos[2], 0, 0, 0);
    steps(30, 0, 0, 0);

    // Step 8: Touch a yellow coin with game-coordinate palm triangles -> coin count += 1
    struct Object *coin = spawn_object(gMarioObject, MODEL_YELLOW_COIN, bhvYellowCoin);
    coin->oPosX = gMarioObject->oPosX + 350.0f;
    coin->oPosY = gMarioObject->oPosY + 50.0f;
    coin->oPosZ = gMarioObject->oPosZ;
    coin->oHomeX = coin->oPosX; coin->oHomeY = coin->oPosY; coin->oHomeZ = coin->oPosZ;
    coin->parentObj = coin;
    coin->oBehParams = 0; coin->oBehParams2ndByte = 0;
    steps(2, 0, 0, 0);

    s16 coins_before = gMarioState->numCoins;
    int16_t game_palm[2 * 9];
    append_quad(game_palm, 0,
                (int)(coin->oPosX - 80), (int)(coin->oPosZ - 80),
                (int)(coin->oPosX + 80), (int)(coin->oPosZ + 80),
                (int)(coin->oPosY + 10));
    sm64unity_hold_camera(1);
    for (int t = 0; t < 10; t++) {
        sm64unity_game_hands(game_palm, 2);
        step(0, 0, 0);
    }
    sm64unity_game_hands(NULL, 0);
    sm64unity_hold_camera(0);
    steps(5, 0, 0, 0);
    s16 coins_after = gMarioState->numCoins;
    CHECK(coins_after == coins_before + 1,
          "Step 8: hand touched coin in game coords -> numCoins %d -> %d", coins_before, coins_after);

    CHECK(sm64unity_error() == 0, "Zero bridge errors throughout (err=%d)", sm64unity_error());
    printf("verify_carry: %s (%d failures)\n", failures ? "FAILED" : "PASSED", failures);
    return failures != 0;
}
