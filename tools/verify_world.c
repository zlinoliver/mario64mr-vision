#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "sm64_bridge.h"

#define BTN_A      0x8000
#define BTN_START  0x1000
#define BTN_CLEFT  0x0002

/* 4x4 matrix stored column-major (matching simd_float4x4): m[col*4 + row] */
static int mat4_invert(const float m[16], float invOut[16]) {
    double inv[16], det;
    double a[16];
    for (int i = 0; i < 16; i++) a[i] = (double)m[i];

    inv[0] = a[5]*a[10]*a[15] - a[5]*a[11]*a[14] - a[9]*a[6]*a[15] + a[9]*a[7]*a[14] + a[13]*a[6]*a[11] - a[13]*a[7]*a[10];
    inv[4] = -a[4]*a[10]*a[15] + a[4]*a[11]*a[14] + a[8]*a[6]*a[15] - a[8]*a[7]*a[14] - a[12]*a[6]*a[11] + a[12]*a[7]*a[10];
    inv[8] = a[4]*a[9]*a[15] - a[4]*a[11]*a[13] - a[8]*a[5]*a[15] + a[8]*a[7]*a[13] + a[12]*a[5]*a[11] - a[12]*a[7]*a[9];
    inv[12] = -a[4]*a[9]*a[14] + a[4]*a[10]*a[13] + a[8]*a[5]*a[14] - a[8]*a[6]*a[13] - a[12]*a[5]*a[10] + a[12]*a[6]*a[9];

    inv[1] = -a[1]*a[10]*a[15] + a[1]*a[11]*a[14] + a[9]*a[2]*a[15] - a[9]*a[3]*a[14] - a[13]*a[2]*a[11] + a[13]*a[3]*a[10];
    inv[5] = a[0]*a[10]*a[15] - a[0]*a[11]*a[14] - a[8]*a[2]*a[15] + a[8]*a[3]*a[14] + a[12]*a[2]*a[11] - a[12]*a[3]*a[10];
    inv[9] = -a[0]*a[9]*a[15] + a[0]*a[11]*a[13] + a[8]*a[1]*a[15] - a[8]*a[3]*a[13] - a[12]*a[1]*a[11] + a[12]*a[3]*a[9];
    inv[13] = a[0]*a[9]*a[14] - a[0]*a[10]*a[13] - a[8]*a[1]*a[14] + a[8]*a[2]*a[13] + a[12]*a[1]*a[10] - a[12]*a[2]*a[9];

    inv[2] = a[1]*a[6]*a[15] - a[1]*a[7]*a[14] - a[5]*a[2]*a[15] + a[5]*a[3]*a[14] + a[13]*a[2]*a[7] - a[13]*a[3]*a[6];
    inv[6] = -a[0]*a[6]*a[15] + a[0]*a[7]*a[14] + a[4]*a[2]*a[15] - a[4]*a[3]*a[14] - a[12]*a[2]*a[7] + a[12]*a[3]*a[6];
    inv[10] = a[0]*a[5]*a[15] - a[0]*a[7]*a[13] - a[4]*a[1]*a[15] + a[4]*a[3]*a[13] + a[12]*a[1]*a[7] - a[12]*a[3]*a[5];
    inv[14] = -a[0]*a[5]*a[14] + a[0]*a[6]*a[13] + a[4]*a[1]*a[14] - a[4]*a[2]*a[13] - a[12]*a[1]*a[6] + a[12]*a[2]*a[5];

    inv[3] = -a[1]*a[6]*a[11] + a[1]*a[7]*a[10] + a[5]*a[2]*a[11] - a[5]*a[3]*a[10] - a[9]*a[2]*a[7] + a[9]*a[3]*a[6];
    inv[7] = a[0]*a[6]*a[11] - a[0]*a[7]*a[10] - a[4]*a[2]*a[11] + a[4]*a[3]*a[10] + a[8]*a[2]*a[7] - a[8]*a[3]*a[6];
    inv[11] = -a[0]*a[5]*a[11] + a[0]*a[7]*a[9] + a[4]*a[1]*a[11] - a[4]*a[3]*a[9] - a[8]*a[1]*a[7] + a[8]*a[3]*a[5];
    inv[15] = a[0]*a[5]*a[10] - a[0]*a[6]*a[9] - a[4]*a[1]*a[10] + a[4]*a[2]*a[9] + a[8]*a[1]*a[6] - a[8]*a[2]*a[5];

    det = a[0]*inv[0] + a[1]*inv[4] + a[2]*inv[8] + a[3]*inv[12];
    if (fabs(det) < 1e-12) return 0;
    det = 1.0 / det;
    for (int i = 0; i < 16; i++) invOut[i] = (float)(inv[i] * det);
    return 1;
}

static void mat4_mul_vec4(const float m[16], const float v[4], float out[4]) {
    for (int r = 0; r < 4; r++) {
        out[r] = m[0*4 + r]*v[0] + m[1*4 + r]*v[1] + m[2*4 + r]*v[2] + m[3*4 + r]*v[3];
    }
}

static int is_perspective_projection(const float P[16]) {
    return fabsf(P[11] + 1.0f) < 1e-3f && fabsf(P[15]) < 1e-4f;
}

typedef struct {
    uint32_t shader_id;
    uint32_t texture0;
    int triangle_count;
    int tag;
    int vcount;
    float *world_xyz;
} WorldBatch;

typedef struct {
    WorldBatch *items;
    int count;
    float cam_pos[3];
    float cam_rot[9]; /* 3x3 world rotation of camera (camInv upper 3x3) */
} FrameWorld;

static void free_frame_world(FrameWorld *fw) {
    for (int i = 0; i < fw->count; i++) free(fw->items[i].world_xyz);
    free(fw->items);
    fw->items = NULL;
    fw->count = 0;
}

static FrameWorld extract_world_batches(void) {
    int bcount = 0, fcount = 0;
    const struct UnityBatch *batches = sm64unity_batches(&bcount);
    const float *verts = sm64unity_vertices(&fcount);
    const float *projs = sm64unity_projections();
    const float *cam = sm64unity_camera();
    const int *tags = sm64unity_tags();

    float camInv[16];
    int camOk = mat4_invert(cam, camInv);

    FrameWorld fw = {0};
    fw.items = calloc((size_t)(bcount > 0 ? bcount : 1), sizeof(WorldBatch));
    if (camOk) {
        fw.cam_pos[0] = camInv[12];
        fw.cam_pos[1] = camInv[13];
        fw.cam_pos[2] = camInv[14];
        for (int c = 0; c < 3; c++)
            for (int r = 0; r < 3; r++)
                fw.cam_rot[c*3 + r] = camInv[c*4 + r];
    }

    const float aspectX = (4.0f / 3.0f) / (1280.0f / 720.0f);

    for (int i = 0; i < bcount; i++) {
        const struct UnityBatch *b = &batches[i];
        const float *P = projs + i * 16;
        if (!is_perspective_projection(P) || !camOk || b->triangle_count <= 0) continue;

        float pInv[16];
        if (!mat4_invert(P, pInv)) continue;

        int vcount = b->triangle_count * 3;
        int stride = b->float_count / vcount;
        WorldBatch *wb = &fw.items[fw.count++];
        wb->shader_id = b->shader_id;
        wb->texture0 = b->texture0;
        wb->triangle_count = b->triangle_count;
        wb->tag = tags[i];
        wb->vcount = vcount;
        wb->world_xyz = malloc((size_t)vcount * 3 * sizeof(float));

        for (int v = 0; v < vcount; v++) {
            const float *src = verts + b->first_float + v * stride;
            float clip[4] = { src[0] / aspectX, src[1], src[2], src[3] };
            float view[4], world[4];
            mat4_mul_vec4(pInv, clip, view);
            mat4_mul_vec4(camInv, view, world);
            float invW = fabsf(world[3]) > 1e-6f ? (1.0f / world[3]) : 1.0f;
            wb->world_xyz[v*3 + 0] = world[0] * invW;
            wb->world_xyz[v*3 + 1] = world[1] * invW;
            wb->world_xyz[v*3 + 2] = world[2] * invW;
        }
    }
    return fw;
}

static float rot_angle_deg(const float r1[9], const float r2[9]) {
    /* trace(R1^T * R2) = 1 + 2 cos(theta) */
    double tr = 0.0;
    for (int col = 0; col < 3; col++) {
        for (int row = 0; row < 3; row++) {
            tr += (double)r1[col*3 + row] * (double)r2[col*3 + row];
        }
    }
    double c = (tr - 1.0) * 0.5;
    if (c > 1.0) c = 1.0;
    if (c < -1.0) c = -1.0;
    return (float)(acos(c) * 180.0 / M_PI);
}

typedef struct {
    uint32_t shader_id;
    uint32_t texture0;
    int triangle_count;
    int occurrences;
    double mean_err_sum;
    float max_mean_err;
} OutlierBatch;

static OutlierBatch outliers[256];
static int outlier_count = 0;

static void record_outlier(uint32_t sid, uint32_t tex0, int tris, float bmean) {
    for (int i = 0; i < outlier_count; i++) {
        if (outliers[i].shader_id == sid && outliers[i].texture0 == tex0 && outliers[i].triangle_count == tris) {
            outliers[i].occurrences++;
            outliers[i].mean_err_sum += bmean;
            if (bmean > outliers[i].max_mean_err) outliers[i].max_mean_err = bmean;
            return;
        }
    }
    if (outlier_count < 256) {
        outliers[outlier_count++] = (OutlierBatch){ sid, tex0, tris, 1, bmean, bmean };
    }
}

static void compare_frames(
    const FrameWorld *prev,
    const FrameWorld *curr,
    float *tag0_errs, int *tag0_count, int max_errs,
    float *mario_errs, int *mario_count,
    int record_outliers_flag
) {
    for (int i = 0; i < prev->count; i++) {
        const WorldBatch *a = &prev->items[i];
        int count_prev = 0, count_curr = 0, match_j = -1;
        for (int k = 0; k < prev->count; k++) {
            if (prev->items[k].shader_id == a->shader_id && prev->items[k].texture0 == a->texture0 && prev->items[k].triangle_count == a->triangle_count)
                count_prev++;
        }
        if (count_prev != 1) continue;
        for (int j = 0; j < curr->count; j++) {
            if (curr->items[j].shader_id == a->shader_id && curr->items[j].texture0 == a->texture0 && curr->items[j].triangle_count == a->triangle_count) {
                count_curr++;
                match_j = j;
            }
        }
        if (count_curr != 1) continue;
        const WorldBatch *c = &curr->items[match_j];

        double bsum = 0.0;
        for (int v = 0; v < a->vcount; v++) {
            float dx = c->world_xyz[v*3+0] - a->world_xyz[v*3+0];
            float dy = c->world_xyz[v*3+1] - a->world_xyz[v*3+1];
            float dz = c->world_xyz[v*3+2] - a->world_xyz[v*3+2];
            float d = sqrtf(dx*dx + dy*dy + dz*dz);
            bsum += d;
            if (a->tag == 0) {
                if (*tag0_count < max_errs) tag0_errs[(*tag0_count)++] = d;
            } else if (a->tag == 1 || a->tag == 2) {
                if (*mario_count < max_errs) mario_errs[(*mario_count)++] = d;
            }
        }
        float bmean = (float)(bsum / (double)a->vcount);
        if (record_outliers_flag && a->tag == 0 && bmean > 5.0f) {
            record_outlier(a->shader_id, a->texture0, a->triangle_count, bmean);
        }
    }
}

static int cmp_float(const void *a, const void *b) {
    float fa = *(const float *)a, fb = *(const float *)b;
    return (fa > fb) - (fa < fb);
}

int main(int argc, char **argv) {
    const char *run_dir = argc > 1 ? argv[1] : ".";
    char abs_dir[PATH_MAX];
    if (!realpath(run_dir, abs_dir)) { perror("realpath"); return 1; }

    if (!sm64unity_init(abs_dir)) { fprintf(stderr, "init failed\n"); return 1; }
    sm64unity_mr_geometry(1);

    for (int g = 0; g < 1000 && sm64unity_stage() < 1; g++) {
        sm64unity_audio_buffered(1100); sm64unity_tick(0, 0, 0); sm64unity_render_current();
    }
    for (int g = 0; g < 1000 && sm64unity_stage() < 2; g++) {
        sm64unity_audio_buffered(1100); sm64unity_tick((g >= 15 && g % 20 < 2) ? BTN_START : 0, 0, 0); sm64unity_render_current();
    }
    for (int g = 0; g < 1500 && sm64unity_stage() < 3; g++) {
        sm64unity_audio_buffered(1100); sm64unity_cursor(1, 62, 77);
        sm64unity_tick((g >= 20 && g % 20 < 2) ? BTN_A : 0, 0, 0); sm64unity_render_current();
    }
    sm64unity_cursor(0, 0, 0);
    float mstate[8] = {0};
    for (int g = 0; g < 2000; g++) {
        if (sm64unity_mario(mstate) == 2) break;
        sm64unity_audio_buffered(1100); sm64unity_tick((g % 30) < 2 ? BTN_A : 0, 0, 0); sm64unity_render_current();
    }

    const int max_errs = 2000000;
    float *curr_tag0 = malloc((size_t)max_errs * sizeof(float));
    float *curr_mario = malloc((size_t)max_errs * sizeof(float));
    float *interp_tag0 = malloc((size_t)max_errs * sizeof(float));
    float *interp_mario = malloc((size_t)max_errs * sizeof(float));
    int curr_tag0_n = 0, curr_mario_n = 0, interp_tag0_n = 0, interp_mario_n = 0;

    double total_cam_disp = 0.0;
    double total_cam_rot_deg = 0.0;

    FrameWorld prev_curr = {0};
    for (int step = 0; step < 60; step++) {
        uint16_t btn = (step % 15 < 2) ? BTN_CLEFT : 0;
        int8_t sx = 35, sy = 20;

        sm64unity_audio_buffered(1100);
        sm64unity_tick(btn, sx, sy);
        FrameWorld fw_interp = extract_world_batches();

        sm64unity_render_current();
        FrameWorld fw_curr = extract_world_batches();

        if (prev_curr.count > 0) {
            float dx = fw_curr.cam_pos[0] - prev_curr.cam_pos[0];
            float dy = fw_curr.cam_pos[1] - prev_curr.cam_pos[1];
            float dz = fw_curr.cam_pos[2] - prev_curr.cam_pos[2];
            total_cam_disp += sqrtf(dx*dx + dy*dy + dz*dz);
            total_cam_rot_deg += rot_angle_deg(prev_curr.cam_rot, fw_curr.cam_rot);

            compare_frames(&prev_curr, &fw_curr, curr_tag0, &curr_tag0_n, max_errs, curr_mario, &curr_mario_n, 1);
            compare_frames(&fw_interp, &fw_curr, interp_tag0, &interp_tag0_n, max_errs, interp_mario, &interp_mario_n, 0);
        }
        free_frame_world(&fw_interp);
        free_frame_world(&prev_curr);
        prev_curr = fw_curr;
    }
    free_frame_world(&prev_curr);

    qsort(curr_tag0, (size_t)curr_tag0_n, sizeof(float), cmp_float);
    qsort(curr_mario, (size_t)curr_mario_n, sizeof(float), cmp_float);
    qsort(interp_tag0, (size_t)interp_tag0_n, sizeof(float), cmp_float);
    qsort(interp_mario, (size_t)interp_mario_n, sizeof(float), cmp_float);

    printf("=== A4 Non-Circular World-Space Verification (60 ticks = 2.0s) ===\n");
    printf("Camera motion over 2s: total_displacement=%.1f game units, total_rotation=%.2f deg\n",
           total_cam_disp, total_cam_rot_deg);

    printf("\n1) Adjacent CURRENT frames (classified strictly by tag):\n");
    if (curr_tag0_n > 0) {
        printf("  tag==0 (all non-Mario world batches, %d vertices):\n", curr_tag0_n);
        printf("    median = %.6f, P95 = %.6f, max = %.6f game units\n",
               curr_tag0[curr_tag0_n / 2], curr_tag0[(int)(curr_tag0_n * 0.95)], curr_tag0[curr_tag0_n - 1]);
    }
    if (curr_mario_n > 0) {
        printf("  tag==1|2 (Mario + shadow, %d vertices):\n", curr_mario_n);
        printf("    median = %.3f, P95 = %.3f, max = %.3f game units\n",
               curr_mario[curr_mario_n / 2], curr_mario[(int)(curr_mario_n * 0.95)], curr_mario[curr_mario_n - 1]);
    }

    printf("\n2) INTERPOLATED frame vs adjacent CURRENT frame (strictly by tag):\n");
    if (interp_tag0_n > 0) {
        printf("  tag==0 (%d vertices): median = %.6f, P95 = %.6f, max = %.6f game units\n",
               interp_tag0_n, interp_tag0[interp_tag0_n / 2],
               interp_tag0[(int)(interp_tag0_n * 0.95)], interp_tag0[interp_tag0_n - 1]);
    }
    if (interp_mario_n > 0) {
        printf("  tag==1|2 (%d vertices): median = %.3f, P95 = %.3f, max = %.3f game units\n",
               interp_mario_n, interp_mario[interp_mario_n / 2],
               interp_mario[(int)(interp_mario_n * 0.95)], interp_mario[interp_mario_n - 1]);
    }

    printf("\n3) tag==0 batches with mean error > 5.0 game units (%d distinct signatures):\n", outlier_count);
    for (int i = 0; i < outlier_count; i++) {
        OutlierBatch *o = &outliers[i];
        printf("  shader=0x%08X tex0=%u tris=%d occurrences=%d avg_mean_err=%.2f max_mean_err=%.2f\n",
               o->shader_id, o->texture0, o->triangle_count, o->occurrences,
               o->mean_err_sum / o->occurrences, o->max_mean_err);
    }

    printf("\nsm64unity_error() = %d\n", sm64unity_error());
    free(curr_tag0); free(curr_mario); free(interp_tag0); free(interp_mario);
    return sm64unity_error() == 0 ? 0 : 1;
}
