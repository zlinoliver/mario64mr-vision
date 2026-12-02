#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "sm64_bridge.h"

#define BTN_A     0x8000
#define BTN_START 0x1000

#define MAX_SEEN_SHADERS 512

static uint32_t seen_shaders[MAX_SEEN_SHADERS];
static int seen_shader_count = 0;

static void record_shader(uint32_t id) {
    for (int i = 0; i < seen_shader_count; i++) {
        if (seen_shaders[i] == id) return;
    }
    if (seen_shader_count < MAX_SEEN_SHADERS) {
        seen_shaders[seen_shader_count++] = id;
    }
}

static int cmp_u32(const void *a, const void *b) {
    uint32_t va = *(const uint32_t *)a;
    uint32_t vb = *(const uint32_t *)b;
    return (va > vb) - (va < vb);
}

static int validate_frame(const char *phase, int tick_idx, int *out_batches, int *out_floats) {
    int bcount = 0, fcount = 0;
    const struct UnityBatch *batches = sm64unity_batches(&bcount);
    const float *verts = sm64unity_vertices(&fcount);
    (void)verts;

    if (bcount < 0 || fcount < 0) {
        fprintf(stderr, "ERROR [%s tick %d]: negative counts bcount=%d fcount=%d\n",
                phase, tick_idx, bcount, fcount);
        return 0;
    }
    for (int i = 0; i < bcount; i++) {
        const struct UnityBatch *b = &batches[i];
        if (b->first_float < 0 || b->float_count < 0 || b->first_float + b->float_count > fcount) {
            fprintf(stderr, "ERROR [%s tick %d batch %d]: vertex range [%d..%d) out of bounds (%d)\n",
                    phase, tick_idx, i, b->first_float, b->first_float + b->float_count, fcount);
            return 0;
        }
        if (b->triangle_count < 0) {
            fprintf(stderr, "ERROR [%s tick %d batch %d]: negative triangle_count=%d\n",
                    phase, tick_idx, i, b->triangle_count);
            return 0;
        }
        if (b->triangle_count > 0 && (b->float_count % (b->triangle_count * 3)) != 0) {
            fprintf(stderr, "ERROR [%s tick %d batch %d]: float_count=%d not divisible by 3*tris=%d\n",
                    phase, tick_idx, i, b->float_count, b->triangle_count * 3);
            return 0;
        }
        record_shader(b->shader_id);
    }
    *out_batches = bcount;
    *out_floats = fcount;
    return 1;
}

typedef struct {
    int tick_idx;
    double queued_audio_frames;
    long long total_batches_interp;
    long long total_batches_curr;
    long long total_floats_interp;
    long long total_floats_curr;
    long long total_audio_samples;
    int audio_high_ticks;
    int audio_low_ticks;
    int max_batches;
    int max_floats;
    int stage_history[16];
    int stage_history_count;
} SimState;

static int step_one(SimState *s, uint16_t buttons, int8_t sx, int8_t sy) {
    /* Simulate 32 kHz playback consuming ~1066.67 frames per 30 Hz tick. */
    sm64unity_audio_buffered((int)s->queued_audio_frames);

    int tick_ok = sm64unity_tick(buttons, sx, sy);
    int b_interp = 0, f_interp = 0;
    if (!tick_ok || !validate_frame("interp", s->tick_idx, &b_interp, &f_interp)) return 0;

    int audio_samples = 0;
    sm64unity_audio(&audio_samples);
    if (audio_samples < 0 || audio_samples > 4096) {
        fprintf(stderr, "ERROR [tick %d]: audio_samples out of bounds: %d\n", s->tick_idx, audio_samples);
        return 0;
    }
    int produced_frames = audio_samples / 2;
    if (produced_frames >= 1088) s->audio_high_ticks++;
    else if (produced_frames > 0) s->audio_low_ticks++;

    s->queued_audio_frames += (double)produced_frames - (32000.0 / 30.0);
    if (s->queued_audio_frames < 0.0) s->queued_audio_frames = 0.0;

    int render_ok = sm64unity_render_current();
    int b_curr = 0, f_curr = 0;
    if (!render_ok || !validate_frame("current", s->tick_idx, &b_curr, &f_curr)) return 0;

    int err = sm64unity_error();
    if (err != 0) {
        fprintf(stderr, "ERROR [tick %d]: sm64unity_error() = %d\n", s->tick_idx, err);
        return 0;
    }

    int st = sm64unity_stage();
    if (s->stage_history_count == 0 || s->stage_history[s->stage_history_count - 1] != st) {
        if (s->stage_history_count < 16) {
            s->stage_history[s->stage_history_count++] = st;
        }
        printf("tick %4d: stage -> %d (interp batches=%d floats=%d | curr batches=%d floats=%d | audio=%d queued=%.0f)\n",
               s->tick_idx, st, b_interp, f_interp, b_curr, f_curr, audio_samples, s->queued_audio_frames);
    }

    s->total_batches_interp += b_interp;
    s->total_batches_curr += b_curr;
    s->total_floats_interp += f_interp;
    s->total_floats_curr += f_curr;
    s->total_audio_samples += audio_samples;
    if (b_curr > s->max_batches) s->max_batches = b_curr;
    if (f_curr > s->max_floats) s->max_floats = f_curr;
    s->tick_idx++;
    return 1;
}

int main(int argc, char **argv) {
    const char *run_dir = argc > 1 ? argv[1] : ".";
    char abs_dir[PATH_MAX];
    if (!realpath(run_dir, abs_dir)) {
        perror("realpath");
        return 1;
    }

    int reported_batch_size = sm64unity_batch_size();
    printf("sizeof(UnityBatch)=%zu sm64unity_batch_size()=%d interpolates=%d\n",
           sizeof(struct UnityBatch), reported_batch_size, sm64unity_interpolates());
    if ((int)sizeof(struct UnityBatch) != reported_batch_size) {
        fprintf(stderr, "ERROR: UnityBatch size mismatch!\n");
        return 1;
    }

    int init_ok = sm64unity_init(abs_dir);
    printf("sm64unity_init(\"%s\") = %d, error = %d\n", abs_dir, init_ok, sm64unity_error());
    if (!init_ok || sm64unity_error() != 0) {
        fprintf(stderr, "ERROR: sm64unity_init failed\n");
        return 1;
    }

    SimState sim;
    memset(&sim, 0, sizeof(sim));
    sim.queued_audio_frames = 1100.0;

    /* Phase 1: Intro (stage 0) -> Title screen (stage 1) */
    for (int guard = 0; guard < 1000 && sm64unity_stage() < 1; guard++) {
        if (!step_one(&sim, 0, 0, 0)) return 1;
    }
    if (sm64unity_stage() != 1) {
        fprintf(stderr, "ERROR: failed to reach stage 1 (title), got %d\n", sm64unity_stage());
        return 1;
    }

    /* Phase 2: Title screen (stage 1) -> press START -> File select (stage 2) */
    for (int guard = 0; guard < 1000 && sm64unity_stage() < 2; guard++) {
        uint16_t btn = (guard >= 15 && (guard % 20) < 2) ? BTN_START : 0;
        if (!step_one(&sim, btn, 0, 0)) return 1;
    }
    if (sm64unity_stage() != 2) {
        fprintf(stderr, "ERROR: failed to reach stage 2 (file select), got %d\n", sm64unity_stage());
        return 1;
    }

    /* Phase 3: File select (stage 2) -> click Slot 1 (62, 77) with A -> Castle Grounds (stage 3) */
    for (int guard = 0; guard < 1500 && sm64unity_stage() < 3; guard++) {
        sm64unity_cursor(1, 62.0f, 77.0f);
        uint16_t btn = (guard >= 20 && (guard % 20) < 2) ? BTN_A : 0;
        if (!step_one(&sim, btn, 0, 0)) return 1;
    }
    sm64unity_cursor(0, 0.0f, 0.0f);
    if (sm64unity_stage() != 3) {
        fprintf(stderr, "ERROR: failed to reach stage 3 (castle grounds), got %d\n", sm64unity_stage());
        return 1;
    }

    /* Phase 4: Wait until Mario is controllable (cutscene ends: sm64unity_mario() == 2) */
    float mario_start[8] = {0};
    for (int guard = 0; guard < 2000; guard++) {
        int mstatus = sm64unity_mario(mario_start);
        if (mstatus == 2) break;
        uint16_t btn = (guard % 30) < 2 ? BTN_A : 0;
        if (!step_one(&sim, btn, 0, 0)) return 1;
    }
    int mstatus_start = sm64unity_mario(mario_start);
    printf("tick %4d: Mario ready (status=%d) pos=(%.1f, %.1f, %.1f)\n",
           sim.tick_idx, mstatus_start, mario_start[0], mario_start[1], mario_start[2]);

    /* Phase 5: Push stick forward for 5 seconds (150 ticks at 30 Hz) */
    for (int i = 0; i < 150; i++) {
        if (!step_one(&sim, 0, 0, 80)) return 1;
    }
    float mario_end[8] = {0};
    int mstatus_end = sm64unity_mario(mario_end);
    float dx = mario_end[0] - mario_start[0];
    float dy = mario_end[1] - mario_start[1];
    float dz = mario_end[2] - mario_start[2];
    float dist = sqrtf(dx * dx + dy * dy + dz * dz);
    printf("tick %4d: After 5s walk (status=%d) pos=(%.1f, %.1f, %.1f) moved=%.1f\n",
           sim.tick_idx, mstatus_end, mario_end[0], mario_end[1], mario_end[2], dist);

    /* Assert stage progression 0 -> 1 -> 2 -> 3 */
    const int expected_stages[4] = {0, 1, 2, 3};
    int matched = 0;
    for (int i = 0; i < sim.stage_history_count && matched < 4; i++) {
        if (sim.stage_history[i] == expected_stages[matched]) matched++;
    }
    if (matched != 4) {
        fprintf(stderr, "ERROR: stage progression did not match 0->1->2->3 (matched=%d)\n", matched);
        return 1;
    }

    qsort(seen_shaders, (size_t)seen_shader_count, sizeof(uint32_t), cmp_u32);

    printf("\nSummary (%d total ticks):\n", sim.tick_idx);
    printf("  stage sequence         =");
    for (int i = 0; i < sim.stage_history_count; i++) {
        printf("%s%d", i == 0 ? " " : " -> ", sim.stage_history[i]);
    }
    printf("\n");
    printf("  total batches (interp) = %lld\n", sim.total_batches_interp);
    printf("  total batches (curr)   = %lld (max %d)\n", sim.total_batches_curr, sim.max_batches);
    printf("  total floats (interp)  = %lld\n", sim.total_floats_interp);
    printf("  total floats (curr)    = %lld (max %d)\n", sim.total_floats_curr, sim.max_floats);
    printf("  total audio samples    = %lld (avg %.1f/tick; high=%d ticks, low=%d ticks)\n",
           sim.total_audio_samples, (double)sim.total_audio_samples / sim.tick_idx,
           sim.audio_high_ticks, sim.audio_low_ticks);
    printf("  sm64unity_error()      = %d\n", sm64unity_error());
    printf("  unique shader_ids (%d):\n", seen_shader_count);
    for (int i = 0; i < seen_shader_count; i++) {
        printf("    0x%08X\n", seen_shaders[i]);
    }
    return sm64unity_error() == 0 ? 0 : 1;
}
