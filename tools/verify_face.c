/*
 * Stage 4 Part B Verification: Goddard Title Face Pulling & File Select Hand Cursor
 *
 * Verifies:
 * 1. Reach stage 1 (title screen), place cursor on Mario's face, hold A -> sm64unity_face_joint(-1, out) == 1 (picked).
 * 2. Move cursor by 30 pixels + apply hand_depth -> joint position moves significantly.
 * 3. Reach stage 2 (file select), map File 1 window position -> N64 cursor (62, 77), press A -> enters stage 3!
 */

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "sm64_bridge.h"

#define BTN_START 0x1000
#define BTN_A     0x8000
#define ASPECT_X_SCALE 0.75f

static int failures = 0;
#define CHECK(cond, ...) do { \
    if (cond) { printf("  [PASS] " __VA_ARGS__); printf("\n"); } \
    else { printf("  [FAIL] " __VA_ARGS__); printf("\n"); failures++; } \
} while (0)

static void step(uint16_t btn) {
    sm64unity_audio_buffered(1100);
    sm64unity_tick(btn, 0, 0);
    sm64unity_render_current();
}

static void window_local_to_cursor(float localX, float localY, float winW, float winH, float *cx, float *cy) {
    float ndcX = localX / (winW * 0.5f);
    float ndcY = localY / (winH * 0.5f);
    float x43 = ndcX / ASPECT_X_SCALE;
    float x = 160.0f + x43 * 160.0f;
    float y = 120.0f - ndcY * 120.0f;
    *cx = x < 0.0f ? 0.0f : (x > 319.0f ? 319.0f : x);
    *cy = y < 0.0f ? 0.0f : (y > 239.0f ? 239.0f : y);
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "Usage: %s <path-to-base.zip>\n", argv[0]);
        return 1;
    }
    char tmpdir[] = "/tmp/sm64_face_XXXXXX";
    if (!mkdtemp(tmpdir)) { perror("mkdtemp"); return 1; }
    char resdir[512], linkpath[512], abszip[1024];
    snprintf(resdir, sizeof(resdir), "%s/res", tmpdir);
    mkdir(resdir, 0755);
    snprintf(linkpath, sizeof(linkpath), "%s/res/base.zip", tmpdir);
    if (!realpath(argv[1], abszip)) { perror("realpath"); return 1; }
    if (symlink(abszip, linkpath) != 0) { perror("symlink"); return 1; }

    if (!sm64unity_init(tmpdir)) {
        fprintf(stderr, "sm64unity_init failed (err=%d)\n", sm64unity_error());
        return 1;
    }

    // 1. Advance to stage 1 (Goddard title screen) and let face intro finish (~220 ticks)
    for (int i = 0; i < 600 && sm64unity_stage() < 1; i++) step(0);
    for (int i = 0; i < 240; i++) step(0);
    CHECK(sm64unity_stage() == 1, "Reached stage 1 (Goddard title screen)");

    // Map center of window (0, 0) -> cursor (160, 120), or probe around center to find Mario's face joint
    float cx = 0, cy = 0;
    window_local_to_cursor(0.0f, 0.0f, 1.0f, 9.0f / 16.0f, &cx, &cy);
    printf("Window center (0, 0) -> cursor (%.1f, %.1f)\n", cx, cy);

    float joint0[8] = {0};
    int picked = 0;
    const float probes[][2] = {
        {160, 120}, {160, 135}, {160, 150}, {160, 105},
        {140, 120}, {180, 120}, {140, 140}, {180, 140},
        {120, 120}, {200, 120}, {160, 90},  {160, 165},
    };
    for (int p = 0; p < (int)(sizeof(probes)/sizeof(probes[0])) && !picked; p++) {
        cx = probes[p][0];
        cy = probes[p][1];
        sm64unity_cursor(1, cx, cy);
        sm64unity_hand_depth(0.0f);
        for (int i = 0; i < 4; i++) step(0);
        for (int i = 0; i < 6; i++) {
            step(BTN_A);
            if (sm64unity_face_joint(-1, joint0) == 1 && joint0[1] > 0.5f) {
                picked = 1;
                printf("  Picked face joint at cursor (%.1f, %.1f)\n", cx, cy);
                break;
            }
        }
    }
    if (!picked) {
        // Print diagnostic from any existing grabbable joint
        for (int jid = 0; jid < 50000; jid++) {
            float diag[8] = {0};
            if (sm64unity_face_joint(jid, diag) == 1) {
                printf("  [DIAG] first grabbable joint id=%d picked=%.0f csr=(%.1f, %.1f) btnA=%.0f\n",
                       jid, diag[1], diag[5], diag[6], diag[7]);
                break;
            }
        }
    }
    int pickedId = (int)joint0[0];
    CHECK(picked == 1, "Grabbed face joint id=%d at offset (%.2f, %.2f, %.2f), csr=(%.1f, %.1f), btnA=%.0f",
          pickedId, joint0[2], joint0[3], joint0[4], joint0[5], joint0[6], joint0[7]);

    // 2. Move cursor by +30 px in X and pull hand forward (hand_depth = 150) while holding A
    sm64unity_cursor(1, cx + 30.0f, cy - 10.0f);
    sm64unity_hand_depth(150.0f);
    for (int i = 0; i < 20; i++) step(BTN_A);
    float joint1[8] = {0};
    int ok1 = sm64unity_face_joint(pickedId, joint1);
    float dx = joint1[2] - joint0[2];
    float dy = joint1[3] - joint0[3];
    float dz = joint1[4] - joint0[4];
    float moveDist = sqrtf(dx*dx + dy*dy + dz*dz);
    CHECK(ok1 == 1 && moveDist > 1.0f,
          "Moved cursor +30px & depth=150 -> joint id=%d moved by %.2f units (d=(%.2f, %.2f, %.2f))",
          pickedId, moveDist, dx, dy, dz);

    // Release face, press START to enter stage 2 (file select)
    sm64unity_cursor(0, 0, 0);
    sm64unity_hand_depth(0.0f);
    for (int i = 0; i < 20; i++) step(0);
    for (int i = 0; i < 600 && sm64unity_stage() < 2; i++) {
        step((i % 20 < 2) ? BTN_START : 0);
    }
    CHECK(sm64unity_stage() == 2, "Reached stage 2 (file select)");

    // 3. Point cursor at File 1 (cursor 62, 77) via window-space inverse mapping and press A -> enter stage 3
    // Verify window-to-cursor formula round-trip for (62, 77):
    float file1LocalX = ((62.0f - 160.0f) / 160.0f) * ASPECT_X_SCALE * 0.5f;
    float file1LocalY = ((120.0f - 77.0f) / 120.0f) * (9.0f / 32.0f);
    float fcx = 0, fcy = 0;
    window_local_to_cursor(file1LocalX, file1LocalY, 1.0f, 9.0f / 16.0f, &fcx, &fcy);
    printf("File 1 window local (%.4f, %.4f) -> cursor (%.1f, %.1f)\n", file1LocalX, file1LocalY, fcx, fcy);
    sm64unity_cursor(1, fcx, fcy);
    for (int i = 0; i < 1500 && sm64unity_stage() < 3; i++) {
        step((i >= 20 && i % 20 < 2) ? BTN_A : 0);
    }
    sm64unity_cursor(0, 0, 0);
    CHECK(sm64unity_stage() == 3, "Selected File 1 via hand cursor -> entered stage 3 (Castle Grounds)");
    CHECK(sm64unity_error() == 0, "Zero bridge errors (err=%d)", sm64unity_error());

    printf("verify_face: %s (%d failures)\n", failures ? "FAILED" : "PASSED", failures);
    return failures != 0;
}
