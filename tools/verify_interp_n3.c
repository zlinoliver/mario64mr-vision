/*
 * B1 Verification: Arbitrary-t frame interpolation (N=3: t = 1/3, 2/3, 1.0)
 *
 * Verifies on Mac (stage 3 castle grounds, Mario walking + camera moving for 60 ticks):
 * 1. Static geometry (tag==0) world-space error across adjacent N=3 subframes (A4 standard).
 * 2. Mario (tag==1) centroid displacement ratio across (1/3, 2/3, 1.0) subframes (ideal 1:1:1).
 * 3. Per-tick CPU time for tick + 3x sm64unity_render_at (ms: median, P95, max).
 * 4. audio_count preservation and sm64unity_error() == 0.
 */

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include "sm64_bridge.h"

#define BTN_START 0x1000
#define BTN_A     0x8000
#define ASPECT_X_SCALE ((4.0f / 3.0f) / (1280.0f / 720.0f))

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec * 1e-6;
}

static int invert4x4(const double m[16], double invOut[16]) {
    double inv[16];
    inv[0] = m[5]*m[10]*m[15] - m[5]*m[11]*m[14] - m[9]*m[6]*m[15]
           + m[9]*m[7]*m[14] + m[13]*m[6]*m[11] - m[13]*m[7]*m[10];
    inv[4] = -m[4]*m[10]*m[15] + m[4]*m[11]*m[14] + m[8]*m[6]*m[15]
           - m[8]*m[7]*m[14] - m[12]*m[6]*m[11] + m[12]*m[7]*m[10];
    inv[8] = m[4]*m[9]*m[15] - m[4]*m[11]*m[13] - m[8]*m[5]*m[15]
           + m[8]*m[7]*m[13] + m[12]*m[5]*m[11] - m[12]*m[7]*m[9];
    inv[12] = -m[4]*m[9]*m[14] + m[4]*m[10]*m[13] + m[8]*m[5]*m[14]
            - m[8]*m[6]*m[13] - m[12]*m[5]*m[10] + m[12]*m[6]*m[9];
    inv[1] = -m[1]*m[10]*m[15] + m[1]*m[11]*m[14] + m[9]*m[2]*m[15]
           - m[9]*m[3]*m[14] - m[13]*m[2]*m[11] + m[13]*m[3]*m[10];
    inv[5] = m[0]*m[10]*m[15] - m[0]*m[11]*m[14] - m[8]*m[2]*m[15]
           + m[8]*m[3]*m[14] + m[12]*m[2]*m[11] - m[12]*m[3]*m[10];
    inv[9] = -m[0]*m[9]*m[15] + m[0]*m[11]*m[13] + m[8]*m[1]*m[15]
           - m[8]*m[3]*m[13] - m[12]*m[1]*m[11] + m[12]*m[3]*m[9];
    inv[13] = m[0]*m[9]*m[14] - m[0]*m[10]*m[13] - m[8]*m[1]*m[14]
            + m[8]*m[2]*m[13] + m[12]*m[1]*m[10] - m[12]*m[2]*m[9];
    inv[2] = m[1]*m[6]*m[15] - m[1]*m[7]*m[14] - m[5]*m[2]*m[15]
           + m[5]*m[3]*m[14] + m[13]*m[2]*m[7] - m[13]*m[3]*m[6];
    inv[6] = -m[0]*m[6]*m[15] + m[0]*m[7]*m[14] + m[4]*m[2]*m[15]
           - m[4]*m[3]*m[14] - m[12]*m[2]*m[7] + m[12]*m[3]*m[6];
    inv[10] = m[0]*m[5]*m[15] - m[0]*m[7]*m[13] - m[4]*m[1]*m[15]
            + m[4]*m[3]*m[13] + m[12]*m[1]*m[7] - m[12]*m[3]*m[5];
    inv[14] = -m[0]*m[5]*m[14] + m[0]*m[6]*m[13] + m[4]*m[1]*m[14]
            - m[4]*m[2]*m[13] - m[12]*m[1]*m[6] + m[12]*m[2]*m[5];
    inv[3] = -m[1]*m[6]*m[11] + m[1]*m[7]*m[10] + m[5]*m[2]*m[11]
           - m[5]*m[3]*m[10] - m[9]*m[2]*m[7] + m[9]*m[3]*m[6];
    inv[7] = m[0]*m[6]*m[11] - m[0]*m[7]*m[10] - m[4]*m[2]*m[11]
           + m[4]*m[3]*m[10] + m[8]*m[2]*m[7] - m[8]*m[3]*m[6];
    inv[11] = -m[0]*m[5]*m[11] + m[0]*m[7]*m[9] + m[4]*m[1]*m[11]
            - m[4]*m[3]*m[9] - m[8]*m[1]*m[7] + m[8]*m[3]*m[5];
    inv[15] = m[0]*m[5]*m[10] - m[0]*m[6]*m[9] - m[4]*m[1]*m[10]
            + m[4]*m[2]*m[9] + m[8]*m[1]*m[6] - m[8]*m[2]*m[5];
    double det = m[0]*inv[0] + m[1]*inv[4] + m[2]*inv[8] + m[3]*inv[12];
    if (fabs(det) < 1e-18) return 0;
    double invDet = 1.0 / det;
    for (int i = 0; i < 16; i++) invOut[i] = inv[i] * invDet;
    return 1;
}

static void row_vec_mul(const double v[4], const double m[16], double out[4]) {
    for (int c = 0; c < 4; c++) {
        out[c] = v[0]*m[0*4+c] + v[1]*m[1*4+c] + v[2]*m[2*4+c] + v[3]*m[3*4+c];
    }
}

static int is_perspective(const float p[16]) {
    return !(fabsf(p[3]) < 1e-6f && fabsf(p[7]) < 1e-6f &&
             fabsf(p[11]) < 1e-6f && fabsf(p[15] - 1.0f) < 1e-5f);
}

typedef struct {
    uint32_t shader_id;
    uint32_t tex0;
    int tri_count;
    int tag;
    int vert_count;
    double *world_xyz;
} WorldBatch;

typedef struct {
    int count;
    WorldBatch *batches;
    double mario_centroid[3];
    int mario_verts;
} WorldFrame;

static void free_world_frame(WorldFrame *wf) {
    if (!wf) return;
    for (int i = 0; i < wf->count; i++) free(wf->batches[i].world_xyz);
    free(wf->batches);
    wf->batches = NULL;
    wf->count = 0;
}

static void capture_world_frame(WorldFrame *wf) {
    memset(wf, 0, sizeof(*wf));
    int bcount = 0, fcount = 0;
    const struct UnityBatch *batches = sm64unity_batches(&bcount);
    const float *verts = sm64unity_vertices(&fcount);
    const float *projs = sm64unity_projections();
    const float *camf = sm64unity_camera();
    const int *tags = sm64unity_tags();

    double cam[16], camInv[16];
    for (int i = 0; i < 16; i++) cam[i] = (double)camf[i];
    if (!invert4x4(cam, camInv)) return;

    wf->batches = (WorldBatch *)calloc((size_t)(bcount > 0 ? bcount : 1), sizeof(WorldBatch));
    double mx = 0, my = 0, mz = 0;
    int mverts = 0;

    for (int i = 0; i < bcount; i++) {
        const struct UnityBatch *b = &batches[i];
        if (b->triangle_count <= 0) continue;
        const float *pf = &projs[i * 16];
        if (!is_perspective(pf)) continue;
        double p[16], pInv[16];
        for (int k = 0; k < 16; k++) p[k] = (double)pf[k];
        if (!invert4x4(p, pInv)) continue;

        int vcount = b->triangle_count * 3;
        int stride = b->float_count / vcount;
        WorldBatch *wb = &wf->batches[wf->count++];
        wb->shader_id = b->shader_id;
        wb->tex0 = b->texture0;
        wb->tri_count = b->triangle_count;
        wb->tag = tags[i];
        wb->vert_count = vcount;
        wb->world_xyz = (double *)malloc((size_t)vcount * 3 * sizeof(double));

        for (int v = 0; v < vcount; v++) {
            const float *fv = &verts[b->first_float + v * stride];
            double clip[4] = { (double)fv[0] / (double)ASPECT_X_SCALE, (double)fv[1], (double)fv[2], (double)fv[3] };
            double view[4], world[4];
            row_vec_mul(clip, pInv, view);
            row_vec_mul(view, camInv, world);
            double w = fabs(world[3]) > 1e-12 ? world[3] : 1.0;
            double wx = world[0] / w, wy = world[1] / w, wz = world[2] / w;
            wb->world_xyz[v*3+0] = wx;
            wb->world_xyz[v*3+1] = wy;
            wb->world_xyz[v*3+2] = wz;
            if (wb->tag == 1) {
                mx += wx; my += wy; mz += wz;
                mverts++;
            }
        }
    }
    if (mverts > 0) {
        wf->mario_centroid[0] = mx / mverts;
        wf->mario_centroid[1] = my / mverts;
        wf->mario_centroid[2] = mz / mverts;
        wf->mario_verts = mverts;
    }
}

typedef struct {
    double *data;
    size_t count;
    size_t cap;
} DoubleVec;

static void dv_push(DoubleVec *v, double x) {
    if (v->count == v->cap) {
        v->cap = v->cap ? v->cap * 2 : 16384;
        v->data = (double *)realloc(v->data, v->cap * sizeof(double));
    }
    v->data[v->count++] = x;
}

static int cmp_double(const void *a, const void *b) {
    double da = *(const double *)a, db = *(const double *)b;
    return (da > db) - (da < db);
}

static double dist3(const double a[3], const double b[3]) {
    double dx = a[0] - b[0], dy = a[1] - b[1], dz = a[2] - b[2];
    return sqrt(dx*dx + dy*dy + dz*dz);
}

static void compare_static_batches(const WorldFrame *a, const WorldFrame *b, DoubleVec *out) {
    uint8_t *used = (uint8_t *)calloc((size_t)(b->count > 0 ? b->count : 1), 1);
    for (int i = 0; i < a->count; i++) {
        const WorldBatch *ba = &a->batches[i];
        if (ba->tag != 0) continue;
        // Compute centroid of ba to disambiguate identical-signature static props (e.g. trees)
        double ca[3] = {0, 0, 0};
        for (int v = 0; v < ba->vert_count; v++) {
            ca[0] += ba->world_xyz[v*3+0];
            ca[1] += ba->world_xyz[v*3+1];
            ca[2] += ba->world_xyz[v*3+2];
        }
        ca[0] /= ba->vert_count; ca[1] /= ba->vert_count; ca[2] /= ba->vert_count;

        int match = -1;
        double bestDist = 1e18;
        for (int j = 0; j < b->count; j++) {
            if (used[j]) continue;
            const WorldBatch *bb = &b->batches[j];
            if (bb->tag == 0 && bb->shader_id == ba->shader_id &&
                bb->tex0 == ba->tex0 && bb->tri_count == ba->tri_count) {
                double cb[3] = {0, 0, 0};
                for (int v = 0; v < bb->vert_count; v++) {
                    cb[0] += bb->world_xyz[v*3+0];
                    cb[1] += bb->world_xyz[v*3+1];
                    cb[2] += bb->world_xyz[v*3+2];
                }
                cb[0] /= bb->vert_count; cb[1] /= bb->vert_count; cb[2] /= bb->vert_count;
                double d = dist3(ca, cb);
                if (d < bestDist) {
                    bestDist = d;
                    match = j;
                }
            }
        }
        if (match < 0 || bestDist > 500.0) continue;
        used[match] = 1;
        const WorldBatch *bb = &b->batches[match];
        for (int v = 0; v < ba->vert_count; v++) {
            double dx = ba->world_xyz[v*3+0] - bb->world_xyz[v*3+0];
            double dy = ba->world_xyz[v*3+1] - bb->world_xyz[v*3+1];
            double dz = ba->world_xyz[v*3+2] - bb->world_xyz[v*3+2];
            dv_push(out, sqrt(dx*dx + dy*dy + dz*dz));
        }
    }
    free(used);
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "Usage: %s <path-to-base.zip>\n", argv[0]);
        return 1;
    }
    char tmpdir[] = "/tmp/sm64_b1_XXXXXX";
    if (!mkdtemp(tmpdir)) { perror("mkdtemp"); return 1; }
    char resdir[512], linkpath[512];
    snprintf(resdir, sizeof(resdir), "%s/res", tmpdir);
    mkdir(resdir, 0755);
    snprintf(linkpath, sizeof(linkpath), "%s/res/base.zip", tmpdir);
    char abszip[1024];
    if (!realpath(argv[1], abszip)) { perror("realpath"); return 1; }
    if (symlink(abszip, linkpath) != 0) { perror("symlink"); return 1; }

    if (!sm64unity_init(tmpdir)) {
        fprintf(stderr, "sm64unity_init failed (err=%d)\n", sm64unity_error());
        return 1;
    }

    // Drive into stage 3 (castle grounds) using the exact same deterministic sequence as verify_world.c
    for (int g = 0; g < 600 && sm64unity_stage() < 1; g++) {
        sm64unity_audio_buffered(1100);
        sm64unity_tick(0, 0, 0);
        sm64unity_render_current();
    }
    for (int g = 0; g < 600 && sm64unity_stage() < 2; g++) {
        sm64unity_audio_buffered(1100);
        sm64unity_tick((g >= 20 && g % 20 < 2) ? BTN_START : 0, 0, 0);
        sm64unity_render_current();
    }
    for (int g = 0; g < 1500 && sm64unity_stage() < 3; g++) {
        sm64unity_audio_buffered(1100);
        sm64unity_cursor(1, 62, 77);
        sm64unity_tick((g >= 20 && g % 20 < 2) ? BTN_A : 0, 0, 0);
        sm64unity_render_current();
    }
    sm64unity_cursor(0, 0, 0);
    float mstate[8] = {0};
    for (int g = 0; g < 2000; g++) {
        if (sm64unity_mario(mstate) == 2) break;
        sm64unity_audio_buffered(1100);
        sm64unity_tick((g % 30) < 2 ? BTN_A : 0, 0, 0);
        sm64unity_render_current();
    }
    if (sm64unity_stage() != 3 || sm64unity_mario(mstate) != 2) {
        fprintf(stderr, "Failed to reach controllable Mario in stage 3 (stage=%d)\n", sm64unity_stage());
        return 1;
    }

    // Walk Mario in a gentle arc for 60 ticks (2 seconds) with N=3 subframes: t = 1/3, 2/3, 1.0
    DoubleVec staticErrs = {0};
    DoubleVec tickTimesMs = {0};
    DoubleVec ratio1 = {0}, ratio2 = {0}, ratio3 = {0};
    WorldFrame prevEnd = {0};
    int havePrev = 0;
    int audioMismatch = 0;

    for (int tick = 0; tick < 60; tick++) {
        double tStart = now_ms();
        sm64unity_audio_buffered(1100);
        // Push stick diagonally so Mario runs and camera orbits smoothly
        int8_t sx = (int8_t)(48 * cos(tick * 0.08));
        int8_t sy = (int8_t)(72);
        if (!sm64unity_tick(0, sx, sy)) {
            fprintf(stderr, "sm64unity_tick failed at tick %d (err=%d)\n", tick, sm64unity_error());
            return 1;
        }
        int audioAfterTick = 0;
        sm64unity_audio(&audioAfterTick);

        WorldFrame sub[3];
        const float ts[3] = { 1.0f / 3.0f, 2.0f / 3.0f, 1.0f };
        for (int k = 0; k < 3; k++) {
            if (!sm64unity_render_at(ts[k])) {
                fprintf(stderr, "sm64unity_render_at(%.3f) failed (err=%d)\n", ts[k], sm64unity_error());
                return 1;
            }
            int audioAfterRender = 0;
            sm64unity_audio(&audioAfterRender);
            if (audioAfterRender != audioAfterTick) audioMismatch++;
            capture_world_frame(&sub[k]);
        }
        double tEnd = now_ms();
        dv_push(&tickTimesMs, tEnd - tStart);

        if (havePrev) {
            compare_static_batches(&prevEnd, &sub[0], &staticErrs);
            compare_static_batches(&sub[0], &sub[1], &staticErrs);
            compare_static_batches(&sub[1], &sub[2], &staticErrs);

            if (prevEnd.mario_verts > 0 && sub[0].mario_verts > 0 &&
                sub[1].mario_verts > 0 && sub[2].mario_verts > 0) {
                double d1 = dist3(prevEnd.mario_centroid, sub[0].mario_centroid);
                double d2 = dist3(sub[0].mario_centroid, sub[1].mario_centroid);
                double d3 = dist3(sub[1].mario_centroid, sub[2].mario_centroid);
                double dSum = d1 + d2 + d3;
                if (dSum > 3.0) { // Mario actually moved this tick
                    double third = dSum / 3.0;
                    dv_push(&ratio1, d1 / third);
                    dv_push(&ratio2, d2 / third);
                    dv_push(&ratio3, d3 / third);
                }
            }
            free_world_frame(&prevEnd);
        }
        free_world_frame(&sub[0]);
        free_world_frame(&sub[1]);
        prevEnd = sub[2];
        havePrev = 1;
    }
    if (havePrev) free_world_frame(&prevEnd);

    qsort(staticErrs.data, staticErrs.count, sizeof(double), cmp_double);
    qsort(tickTimesMs.data, tickTimesMs.count, sizeof(double), cmp_double);
    qsort(ratio1.data, ratio1.count, sizeof(double), cmp_double);
    qsort(ratio2.data, ratio2.count, sizeof(double), cmp_double);
    qsort(ratio3.data, ratio3.count, sizeof(double), cmp_double);

    printf("[B1] N=3 (t=1/3, 2/3, 1.0) over 60 ticks (stage 3):\n");
    printf("[B1] sm64unity_error=%d audio_count_mismatches=%d\n", sm64unity_error(), audioMismatch);
    if (staticErrs.count > 0) {
        double med = staticErrs.data[staticErrs.count / 2];
        double p95 = staticErrs.data[(size_t)(staticErrs.count * 0.95)];
        double mx = staticErrs.data[staticErrs.count - 1];
        printf("[B1] Static (tag==0) adjacent N=3 subframes (%zu verts): median=%.6f, P95=%.6f, max=%.6f game units\n",
               staticErrs.count, med, p95, mx);
    }
    if (ratio1.count > 0) {
        printf("[B1] Mario (tag==1) displacement ratios vs ideal 1.000 (%zu moving ticks):\n", ratio1.count);
        printf("     step 0->1/3: median=%.4f (min=%.4f, max=%.4f)\n",
               ratio1.data[ratio1.count / 2], ratio1.data[0], ratio1.data[ratio1.count - 1]);
        printf("     step 1/3->2/3: median=%.4f (min=%.4f, max=%.4f)\n",
               ratio2.data[ratio2.count / 2], ratio2.data[0], ratio2.data[ratio2.count - 1]);
        printf("     step 2/3->1.0: median=%.4f (min=%.4f, max=%.4f)\n",
               ratio3.data[ratio3.count / 2], ratio3.data[0], ratio3.data[ratio3.count - 1]);
    }
    if (tickTimesMs.count > 0) {
        double med = tickTimesMs.data[tickTimesMs.count / 2];
        double p95 = tickTimesMs.data[(size_t)(tickTimesMs.count * 0.95)];
        double mx = tickTimesMs.data[tickTimesMs.count - 1];
        printf("[B1] Per-tick CPU time (tick + 3x render_at): median=%.3f ms, P95=%.3f ms, max=%.3f ms (budget 33.33 ms)\n",
               med, p95, mx);
    }

    int pass = (sm64unity_error() == 0) && (audioMismatch == 0) &&
               (staticErrs.count > 0 && staticErrs.data[staticErrs.count / 2] < 0.05) &&
               (ratio1.count > 10);
    printf("[B1] Result: %s\n", pass ? "PASS" : "FAIL");
    return pass ? 0 : 1;
}
