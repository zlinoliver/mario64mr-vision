#!/usr/bin/env python3
"""
Idempotent post-patch for sm64ex adding arbitrary-t frame interpolation:
  EXPORT int sm64unity_render_at(float t);

Computes every interpolated camera, perspective, and modelview matrix from
immutable per-tick (prev, curr) state rather than mutating the display list's
source matrices in place, so calling sm64unity_render_at(1/3),
sm64unity_render_at(2/3), sm64unity_render_at(1.0) in sequence produces exact
world-space static geometry and uniform sub-frame object motion.
"""

from pathlib import Path
import sys

MARKER = "/* SM64_ARBITRARY_T_PATCHED */"
MARKER_ALL5 = "/* SM64_ARBITRARY_T_ALL5_PATCHED */"


def replace_once(path: Path, old: str, new: str, label: str) -> None:
    text = path.read_text(encoding="utf-8")
    count = text.count(old)
    if count != 1:
        raise RuntimeError(
            f"patch_arbitrary_t: expected 1 occurrence of [{label}] in {path}, found {count}"
        )
    path.write_text(text.replace(old, new, 1), encoding="utf-8")


def patch_graph_node_h(sm64ex_dir: Path) -> None:
    p = sm64ex_dir / "src/engine/graph_node.h"
    text = p.read_text(encoding="utf-8")
    if MARKER in text:
        return
    replace_once(
        p,
        """struct DisplayListNode
{
    Mtx *transform;
    void *transformInterpolated;
    void *displayList;
    void *displayListInterpolated;
    struct DisplayListNode *next;
    int unityTag;
};""",
        f"""{MARKER}
struct DisplayListNode
{{
    Mtx *transform;
    void *transformInterpolated;
    void *displayList;
    void *displayListInterpolated;
    struct DisplayListNode *next;
    int unityTag;
    s32 matPairIndex;
}};""",
        "struct DisplayListNode",
    )


def patch_rendering_graph_node_c(sm64ex_dir: Path) -> None:
    p = sm64ex_dir / "src/game/rendering_graph_node.c"
    text = p.read_text(encoding="utf-8")
    if MARKER in text:
        return

    # 1. Replace gMtxTbl + mtx_patch_interpolated with immutable (prev, curr) tables + arbitrary-t patcher
    replace_once(
        p,
        """static Gfx *sPerspectivePos;
static Mtx *sPerspectiveMtx;

struct {
    Gfx *pos;
    void *mtx;
    void *displayList;
} gMtxTbl[6400];
s32 gMtxTblSize;

static Gfx *sViewportPos;
static Vp sPrevViewport;

void mtx_patch_interpolated(void) {
    s32 i;

    if (sPerspectivePos != NULL) {
        gSPMatrix(sPerspectivePos, VIRTUAL_TO_PHYSICAL(sPerspectiveMtx), G_MTX_PROJECTION | G_MTX_LOAD | G_MTX_NOPUSH);
    }

    for (i = 0; i < gMtxTblSize; i++) {
        Gfx *pos = gMtxTbl[i].pos;
        gSPMatrix(pos++, VIRTUAL_TO_PHYSICAL(gMtxTbl[i].mtx),
                  G_MTX_MODELVIEW | G_MTX_LOAD | G_MTX_NOPUSH);
        gSPDisplayList(pos++, gMtxTbl[i].displayList);
    }

    if (sViewportPos != NULL) {
        Gfx *saved = gDisplayListHead;
        gDisplayListHead = sViewportPos;
        make_viewport_clip_rect(&sPrevViewport);
        gSPViewport(gDisplayListHead, VIRTUAL_TO_PHYSICAL(&sPrevViewport));
        gDisplayListHead = saved;
    }

    gMtxTblSize = 0;
    sPerspectivePos = NULL;
    sViewportPos = NULL;
}""",
        f"""{MARKER}
static Gfx *sPerspectivePos;
static Mtx *sPerspectiveMtx;
static Mtx sPerspScratchMtx;
static s32 sPerspInterpValid;
static f32 sPerspPrevFov;
static f32 sPerspCurrFov;
static f32 sPerspAspect;
static f32 sPerspNear;
static f32 sPerspFar;

static s32 sCamRecorded;
static s32 sCamInterpValid;
static Vec3f sCamPrevPos;
static Vec3f sCamCurrPos;
static Vec3f sCamPrevFocus;
static Vec3f sCamCurrFocus;
static s16 sCamRoll;
static Mat4 sCamCurrMat;
static Mat4 sCamHalfMat;
static Mat4 sCamCurrInv;
static Mat4 sCamHalfInv;

struct MatPairEntry {{
    Mat4 objPrev;
    Mat4 objCurr;
    u8 hasCamera;
}};
static struct MatPairEntry sMatPairPool[6400];
static s32 sMatPairCount;
static Mtx gMtxScratch[6400];

struct {{
    Gfx *pos;
    void *mtx;
    void *displayList;
    void *displayListInterpolated;
    s32 matPairIndex;
}} gMtxTbl[6400];
s32 gMtxTblSize;

static Gfx *sViewportPos;
static Vp sPrevViewport;

static void rigid_lookat_inverse(Mat4 dst, Mat4 src) {{
    s32 r, c;
    for (r = 0; r < 3; r++) {{
        for (c = 0; c < 3; c++) {{
            dst[r][c] = src[c][r];
        }}
        dst[r][3] = 0.0f;
    }}
    for (c = 0; c < 3; c++) {{
        dst[3][c] = -(src[3][0] * dst[0][c] + src[3][1] * dst[1][c] + src[3][2] * dst[2][c]);
    }}
    dst[3][3] = 1.0f;
}}

void mtx_reset_interpolations(void) {{
    gMtxTblSize = 0;
    sMatPairCount = 0;
    sPerspectivePos = NULL;
    sPerspectiveMtx = NULL;
    sPerspInterpValid = 0;
    sViewportPos = NULL;
    sCamRecorded = 0;
    sCamInterpValid = 0;
}}

void mtx_patch_interpolated_at(f32 t) {{
    s32 i;
    Mat4 camMatT;

    if (t < 0.0f) t = 0.0f;
    if (t > 1.0f) t = 1.0f;

    if (sCamRecorded) {{
        if (sCamInterpValid && t < 0.999f) {{
            Vec3f posT, focusT;
            f32 omt = 1.0f - t;
            posT[0] = omt * sCamPrevPos[0] + t * sCamCurrPos[0];
            posT[1] = omt * sCamPrevPos[1] + t * sCamCurrPos[1];
            posT[2] = omt * sCamPrevPos[2] + t * sCamCurrPos[2];
            focusT[0] = omt * sCamPrevFocus[0] + t * sCamCurrFocus[0];
            focusT[1] = omt * sCamPrevFocus[1] + t * sCamCurrFocus[1];
            focusT[2] = omt * sCamPrevFocus[2] + t * sCamCurrFocus[2];
            unity_camera_further(posT, focusT);
            mtxf_lookat(camMatT, posT, focusT, sCamRoll);
        }} else {{
            mtxf_copy(camMatT, sCamCurrMat);
        }}
        unity_set_camera_interpolated(&camMatT[0][0]);
    }}

    if (sPerspectivePos != NULL) {{
        if (sPerspInterpValid && t < 0.999f) {{
            u16 perspNorm;
            f32 fovT = (1.0f - t) * sPerspPrevFov + t * sPerspCurrFov;
            guPerspective(&sPerspScratchMtx, &perspNorm, fovT, sPerspAspect, sPerspNear, sPerspFar, 1.0f);
            gSPMatrix(sPerspectivePos, VIRTUAL_TO_PHYSICAL(&sPerspScratchMtx),
                      G_MTX_PROJECTION | G_MTX_LOAD | G_MTX_NOPUSH);
        }} else {{
            gSPMatrix(sPerspectivePos, VIRTUAL_TO_PHYSICAL(sPerspectiveMtx),
                      G_MTX_PROJECTION | G_MTX_LOAD | G_MTX_NOPUSH);
        }}
    }}

    for (i = 0; i < gMtxTblSize; i++) {{
        Gfx *pos = gMtxTbl[i].pos;
        s32 idx = gMtxTbl[i].matPairIndex;
        if (t >= 0.999f || idx < 0 || idx >= sMatPairCount) {{
            gSPMatrix(pos++, VIRTUAL_TO_PHYSICAL(gMtxTbl[i].mtx),
                      G_MTX_MODELVIEW | G_MTX_LOAD | G_MTX_NOPUSH);
            gSPDisplayList(pos++, gMtxTbl[i].displayList);
        }} else {{
            Mat4 objT, mvT;
            f32 omt = 1.0f - t;
            s32 r, c;
            for (r = 0; r < 4; r++) {{
                for (c = 0; c < 4; c++) {{
                    objT[r][c] = omt * sMatPairPool[idx].objPrev[r][c] + t * sMatPairPool[idx].objCurr[r][c];
                }}
            }}
            if (sMatPairPool[idx].hasCamera && sCamRecorded) {{
                mtxf_mul(mvT, objT, camMatT);
            }} else {{
                mtxf_copy(mvT, objT);
            }}
            mtxf_to_mtx(&gMtxScratch[i], mvT);
            gSPMatrix(pos++, VIRTUAL_TO_PHYSICAL(&gMtxScratch[i]),
                      G_MTX_MODELVIEW | G_MTX_LOAD | G_MTX_NOPUSH);
            gSPDisplayList(pos++, gMtxTbl[i].displayListInterpolated);
        }}
    }}

    if (t >= 0.999f && sViewportPos != NULL) {{
        Gfx *saved = gDisplayListHead;
        gDisplayListHead = sViewportPos;
        make_viewport_clip_rect(&sPrevViewport);
        gSPViewport(gDisplayListHead, VIRTUAL_TO_PHYSICAL(&sPrevViewport));
        gDisplayListHead = saved;
    }}
}}

void mtx_patch_interpolated(void) {{
    mtx_patch_interpolated_at(1.0f);
}}""",
        "gMtxTbl and mtx_patch_interpolated",
    )

    # 2. Record displayListInterpolated and matPairIndex in geo_process_master_list_sub
    replace_once(
        p,
        """                if ((u32) gMtxTblSize < sizeof(gMtxTbl) / sizeof(gMtxTbl[0])) {
                    gMtxTbl[gMtxTblSize].pos = gDisplayListHead;
                    gMtxTbl[gMtxTblSize].mtx = currList->transform;
                    gMtxTbl[gMtxTblSize++].displayList = currList->displayList;
                }""",
        """                if ((u32) gMtxTblSize < sizeof(gMtxTbl) / sizeof(gMtxTbl[0])) {
                    gMtxTbl[gMtxTblSize].pos = gDisplayListHead;
                    gMtxTbl[gMtxTblSize].mtx = currList->transform;
                    gMtxTbl[gMtxTblSize].displayList = currList->displayList;
                    gMtxTbl[gMtxTblSize].displayListInterpolated = currList->displayListInterpolated;
                    gMtxTbl[gMtxTblSize++].matPairIndex = currList->matPairIndex;
                }""",
        "geo_process_master_list_sub gMtxTbl fill",
    )

    # 3. Record immutable (objPrev, objCurr) in geo_append_display_list2
    replace_once(
        p,
        """        listNode->transform = gMatStackFixed[gMatStackIndex];
        listNode->transformInterpolated = gMatStackInterpolatedFixed[gMatStackIndex];
        listNode->displayList = displayList;
        listNode->unityTag = gMarioObject && gCurGraphNodeObject == &gMarioObject->header.gfx ? (unity_shadow_tag ? 2 : 1) : 0;
        listNode->displayListInterpolated = displayListInterpolated;
        listNode->next = 0;""",
        """        listNode->transform = gMatStackFixed[gMatStackIndex];
        listNode->transformInterpolated = gMatStackInterpolatedFixed[gMatStackIndex];
        listNode->displayList = displayList;
        listNode->unityTag = gMarioObject && gCurGraphNodeObject == &gMarioObject->header.gfx ? (unity_shadow_tag ? 2 : 1) : 0;
        listNode->displayListInterpolated = displayListInterpolated;
        listNode->matPairIndex = -1;
        if (sMatPairCount < (s32)(sizeof(sMatPairPool) / sizeof(sMatPairPool[0]))) {
            s32 idx = sMatPairCount++;
            s32 r, c;
            if (gCurGraphNodeCamera != NULL && sCamRecorded) {
                Mat4 objHalf;
                mtxf_mul(sMatPairPool[idx].objCurr, gMatStack[gMatStackIndex], sCamCurrInv);
                mtxf_mul(objHalf, gMatStackInterpolated[gMatStackIndex], sCamHalfInv);
                for (r = 0; r < 4; r++) {
                    for (c = 0; c < 4; c++) {
                        sMatPairPool[idx].objPrev[r][c] = 2.0f * objHalf[r][c] - sMatPairPool[idx].objCurr[r][c];
                    }
                }
                sMatPairPool[idx].hasCamera = 1;
            } else {
                mtxf_copy(sMatPairPool[idx].objCurr, gMatStack[gMatStackIndex]);
                for (r = 0; r < 4; r++) {
                    for (c = 0; c < 4; c++) {
                        sMatPairPool[idx].objPrev[r][c] = 2.0f * gMatStackInterpolated[gMatStackIndex][r][c] - gMatStack[gMatStackIndex][r][c];
                    }
                }
                sMatPairPool[idx].hasCamera = 0;
            }
            listNode->matPairIndex = idx;
        }
        listNode->next = 0;""",
        "geo_append_display_list2 matPairPool",
    )

    # 4. Save perspective (prevFov, currFov, aspect, near, far) in geo_process_perspective
    replace_once(
        p,
        """            sPerspectivePos = gDisplayListHead;
            sPerspectiveMtx = mtx;
            gSPMatrix(gDisplayListHead++, VIRTUAL_TO_PHYSICAL(mtxInterpolated),
                      G_MTX_PROJECTION | G_MTX_LOAD | G_MTX_NOPUSH);""",
        """            sPerspectivePos = gDisplayListHead;
            sPerspectiveMtx = mtx;
            sPerspInterpValid = 1;
            sPerspPrevFov = node->prevFov;
            sPerspCurrFov = node->fov;
            sPerspAspect = aspect;
            sPerspNear = node->near;
            sPerspFar = node->far;
            gSPMatrix(gDisplayListHead++, VIRTUAL_TO_PHYSICAL(mtxInterpolated),
                      G_MTX_PROJECTION | G_MTX_LOAD | G_MTX_NOPUSH);""",
        "geo_process_perspective save fov pair",
    )

    # 5. Save camera (prevPos, currPos, prevFocus, currFocus, roll, V_curr, V_half, inverses) in geo_process_camera
    replace_once(
        p,
        """    { Vec3f unityPos; vec3f_copy(unityPos, node->pos); unity_camera_further(unityPos, node->focus);
    mtxf_lookat(cameraTransform, unityPos, node->focus, node->roll); }
    unity_set_camera(&cameraTransform[0][0]);
    mtxf_mul(gMatStack[gMatStackIndex + 1], cameraTransform, gMatStack[gMatStackIndex]);

    if (gGlobalTimer == node->prevTimestamp + 1 && gGlobalTimer != gLakituState.skipCameraInterpolationTimestamp) {
        interpolate_vectors(posInterpolated, node->prevPos, node->pos);
        interpolate_vectors(focusInterpolated, node->prevFocus, node->focus);
        float magnitude = 0;
        for (int i = 0; i < 3; i++) {
            float diff = node->pos[i] - node->prevPos[i];
            magnitude += diff * diff;
        }
        if (magnitude > 500000) {
            // Observed ~479000 in BBH when toggling R camera
            // Can get over 3 million in VCUTM though...
            vec3f_copy(posInterpolated, node->pos);
            vec3f_copy(focusInterpolated, node->focus);
        }
    } else {
        vec3f_copy(posInterpolated, node->pos);
        vec3f_copy(focusInterpolated, node->focus);
    }
    vec3f_copy(node->prevPos, node->pos);
    vec3f_copy(node->prevFocus, node->focus);
    node->prevTimestamp = gGlobalTimer;
    unity_camera_further(posInterpolated, focusInterpolated);
    mtxf_lookat(cameraTransform, posInterpolated, focusInterpolated, node->roll);
    unity_set_camera_interpolated(&cameraTransform[0][0]);
    mtxf_mul(gMatStackInterpolated[gMatStackIndex + 1], cameraTransform, gMatStackInterpolated[gMatStackIndex]);""",
        """    { Vec3f unityPos; vec3f_copy(unityPos, node->pos); unity_camera_further(unityPos, node->focus);
    mtxf_lookat(cameraTransform, unityPos, node->focus, node->roll); }
    unity_set_camera(&cameraTransform[0][0]);
    mtxf_copy(sCamCurrMat, cameraTransform);
    rigid_lookat_inverse(sCamCurrInv, sCamCurrMat);
    sCamRecorded = 1;
    sCamRoll = node->roll;
    vec3f_copy(sCamCurrPos, node->pos);
    vec3f_copy(sCamCurrFocus, node->focus);
    sCamInterpValid = 0;
    mtxf_mul(gMatStack[gMatStackIndex + 1], cameraTransform, gMatStack[gMatStackIndex]);

    if (gGlobalTimer == node->prevTimestamp + 1 && gGlobalTimer != gLakituState.skipCameraInterpolationTimestamp) {
        interpolate_vectors(posInterpolated, node->prevPos, node->pos);
        interpolate_vectors(focusInterpolated, node->prevFocus, node->focus);
        float magnitude = 0;
        for (int i = 0; i < 3; i++) {
            float diff = node->pos[i] - node->prevPos[i];
            magnitude += diff * diff;
        }
        if (magnitude > 500000) {
            // Observed ~479000 in BBH when toggling R camera
            // Can get over 3 million in VCUTM though...
            vec3f_copy(posInterpolated, node->pos);
            vec3f_copy(focusInterpolated, node->focus);
        } else {
            sCamInterpValid = 1;
            vec3f_copy(sCamPrevPos, node->prevPos);
            vec3f_copy(sCamPrevFocus, node->prevFocus);
        }
    } else {
        vec3f_copy(posInterpolated, node->pos);
        vec3f_copy(focusInterpolated, node->focus);
    }
    if (!sCamInterpValid) {
        vec3f_copy(sCamPrevPos, node->pos);
        vec3f_copy(sCamPrevFocus, node->focus);
    }
    vec3f_copy(node->prevPos, node->pos);
    vec3f_copy(node->prevFocus, node->focus);
    node->prevTimestamp = gGlobalTimer;
    unity_camera_further(posInterpolated, focusInterpolated);
    mtxf_lookat(cameraTransform, posInterpolated, focusInterpolated, node->roll);
    mtxf_copy(sCamHalfMat, cameraTransform);
    rigid_lookat_inverse(sCamHalfInv, sCamHalfMat);
    unity_set_camera_interpolated(&cameraTransform[0][0]);
    mtxf_mul(gMatStackInterpolated[gMatStackIndex + 1], cameraTransform, gMatStackInterpolated[gMatStackIndex]);""",
        "geo_process_camera save camera pair",
    )


def patch_pc_main_c(sm64ex_dir: Path) -> None:
    p = sm64ex_dir / "src/pc/pc_main.c"
    text = p.read_text(encoding="utf-8")
    if MARKER in text:
        return

    replace_once(
        p,
        """void produce_one_frame(void) {
    gfx_start_frame();""",
        f"""{MARKER}
void produce_one_frame(void) {{
    extern void mtx_reset_interpolations(void);
    extern void reset_bubble_particle_interpolations(void);
    gfx_start_frame();
    mtx_reset_interpolations();
    reset_bubble_particle_interpolations();""",
        "produce_one_frame reset interpolations",
    )

    replace_once(
        p,
        """int unity_sixty = 1;
void produce_current_frame(void) {
    gfx_start_frame();
    patch_interpolations();
    send_display_list(gGfxSPTask);
    gfx_end_frame();
}""",
        """int unity_sixty = 1;
/* SM64_ARBITRARY_T_ALL5_PATCHED */
void produce_interpolated_frame(float t) {
    extern void mtx_patch_interpolated_at(float t);
    extern void patch_interpolated_bubble_particles_at(float t);
    extern void patch_interpolated_snow_particles_at(float t);
    extern void patch_screen_transition_interpolated_at(float t);
    extern void patch_title_screen_scales_at(float t);
    extern void patch_interpolated_dialog_at(float t);
    extern void patch_interpolated_hud_at(float t);
    extern void patch_interpolated_paintings_at(float t);
    gfx_start_frame();
    mtx_patch_interpolated_at(t);
    patch_interpolated_bubble_particles_at(t);
    patch_interpolated_snow_particles_at(t);
    patch_screen_transition_interpolated_at(t);
    patch_title_screen_scales_at(t);
    patch_interpolated_dialog_at(t);
    patch_interpolated_hud_at(t);
    patch_interpolated_paintings_at(t);
    send_display_list(gGfxSPTask);
    gfx_end_frame();
}

void produce_current_frame(void) {
    produce_interpolated_frame(1.0f);
}""",
        "produce_interpolated_frame",
    )


def patch_unity_bridge_c(sm64ex_dir: Path) -> None:
    p = sm64ex_dir / "src/pc/unity_bridge.c"
    text = p.read_text(encoding="utf-8")
    if MARKER in text:
        return

    replace_once(
        p,
        """EXPORT int sm64unity_render_current(void) {
    if (!initialized || !unity_sixty) return 0;
    int audio=audio_count; uint64_t frames=frame_count;
    memcpy(camera_matrix,camera_current,sizeof(camera_matrix));
    produce_current_frame();
    audio_count=audio; frame_count=frames;
    return bridge_error == 0;
}""",
        f"""{MARKER}
extern void produce_interpolated_frame(float t);
EXPORT int sm64unity_render_at(float t) {{
    if (!initialized || !unity_sixty) return 0;
    if (t < 0.0f) t = 0.0f;
    if (t > 1.0f) t = 1.0f;
    int audio=audio_count; uint64_t frames=frame_count;
    memcpy(camera_matrix,camera_current,sizeof(camera_matrix));
    produce_interpolated_frame(t);
    audio_count=audio; frame_count=frames;
    return bridge_error == 0;
}}
EXPORT int sm64unity_render_current(void) {{
    return sm64unity_render_at(1.0f);
}}""",
        "sm64unity_render_at",
    )


def patch_envfx_bubbles_c(sm64ex_dir: Path) -> None:
    p = sm64ex_dir / "src/game/envfx_bubbles.c"
    text = p.read_text(encoding="utf-8")
    if MARKER in text:
        return

    replace_once(
        p,
        """static Gfx sGfxSaved[60 / 5];
static Gfx *sBubbleInterpolatedDisplayListPos[60 / 5];
static Vec3s sPrevBubblePositions[60];

void patch_interpolated_bubble_particles(void) {
    s32 i;
    for (i = 0; i < 60 / 5; i++) {
        if (sBubbleInterpolatedDisplayListPos[i] != NULL) {
            *sBubbleInterpolatedDisplayListPos[i] = sGfxSaved[i];
            sBubbleInterpolatedDisplayListPos[i] = NULL;
        }
    }
}""",
        f"""{MARKER}
static Gfx sGfxSaved[60 / 5];
static Gfx *sBubbleInterpolatedDisplayListPos[60 / 5];
static Vtx *sBubbleHalfPtr[60 / 5];
static Vtx *sBubbleCurrPtr[60 / 5];
static Vtx sBubbleScratchVtx[60 / 5][15];
static Vec3s sPrevBubblePositions[60];

void reset_bubble_particle_interpolations(void) {{
    s32 i;
    for (i = 0; i < 60 / 5; i++) {{
        sBubbleInterpolatedDisplayListPos[i] = NULL;
        sBubbleHalfPtr[i] = NULL;
        sBubbleCurrPtr[i] = NULL;
    }}
}}

void patch_interpolated_bubble_particles_at(f32 t) {{
    s32 i, v, c;
    f32 omt = 1.0f - t;
    for (i = 0; i < 60 / 5; i++) {{
        if (sBubbleInterpolatedDisplayListPos[i] == NULL) continue;
        if (t >= 0.999f || sBubbleHalfPtr[i] == NULL || sBubbleCurrPtr[i] == NULL) {{
            *sBubbleInterpolatedDisplayListPos[i] = sGfxSaved[i];
        }} else {{
            for (v = 0; v < 15; v++) {{
                sBubbleScratchVtx[i][v] = sBubbleCurrPtr[i][v];
                for (c = 0; c < 3; c++) {{
                    f32 cur = (f32)sBubbleCurrPtr[i][v].v.ob[c];
                    f32 half = (f32)sBubbleHalfPtr[i][v].v.ob[c];
                    f32 prev = 2.0f * half - cur;
                    sBubbleScratchVtx[i][v].v.ob[c] = (s16)(omt * prev + t * cur);
                }}
            }}
            gSPVertex(sBubbleInterpolatedDisplayListPos[i], VIRTUAL_TO_PHYSICAL(sBubbleScratchVtx[i]), 15, 0);
        }}
    }}
}}

void patch_interpolated_bubble_particles(void) {{
    patch_interpolated_bubble_particles_at(1.0f);
}}""",
        "envfx_bubbles patch_interpolated_bubble_particles",
    )

    replace_once(
        p,
        """        gSPVertex(sGfxCursor++, VIRTUAL_TO_PHYSICAL(interpolatedVertBuf), 15, 0);
        append_bubble_vertex_buffer(&sGfxSaved[i / 5], i, vertex1, vertex2, vertex3, (Vtx *) gBubbleTempVtx);""",
        """        sBubbleHalfPtr[i / 5] = interpolatedVertBuf;
        gSPVertex(sGfxCursor++, VIRTUAL_TO_PHYSICAL(interpolatedVertBuf), 15, 0);
        append_bubble_vertex_buffer(&sGfxSaved[i / 5], i, vertex1, vertex2, vertex3, (Vtx *) gBubbleTempVtx);
        sBubbleCurrPtr[i / 5] = (Vtx *) sGfxSaved[i / 5].words.w1;""",
        "envfx_bubbles save half/curr pointers",
    )


def patch_envfx_snow_c(sm64ex_dir: Path) -> None:
    p = sm64ex_dir / "src/game/envfx_snow.c"
    text = p.read_text(encoding="utf-8")
    if MARKER in text:
        return

    replace_once(
        p,
        """static struct {
    Gfx *pos;
    Vtx vertices[15];
} sPrevSnowVertices[140 / 5];
static s16 sPrevSnowParticleCount;
static u32 sPrevSnowTimestamp;

void patch_interpolated_snow_particles(void) {
    int i;

    if (gGlobalTimer != sPrevSnowTimestamp + 1) {
        return;
    }

    for (i = 0; i < sPrevSnowParticleCount; i += 5) {
        gSPVertex(sPrevSnowVertices[i / 5].pos,
                  VIRTUAL_TO_PHYSICAL(sPrevSnowVertices[i / 5].vertices), 15, 0);
    }
}""",
        f"""{MARKER}
static struct {{
    Gfx *pos;
    Vtx vertices[15];
    Vtx halfVertices[15];
}} sPrevSnowVertices[140 / 5];
static Vtx sSnowScratchVertices[140 / 5][15];
static s16 sPrevSnowParticleCount;
static u32 sPrevSnowTimestamp;

void patch_interpolated_snow_particles_at(f32 t) {{
    int i, v, c;
    f32 omt = 1.0f - t;

    if (gGlobalTimer != sPrevSnowTimestamp + 1) {{
        return;
    }}

    for (i = 0; i < sPrevSnowParticleCount; i += 5) {{
        int b = i / 5;
        if (sPrevSnowVertices[b].pos == NULL) continue;
        if (t >= 0.999f) {{
            gSPVertex(sPrevSnowVertices[b].pos,
                      VIRTUAL_TO_PHYSICAL(sPrevSnowVertices[b].vertices), 15, 0);
        }} else {{
            for (v = 0; v < 15; v++) {{
                sSnowScratchVertices[b][v] = sPrevSnowVertices[b].vertices[v];
                for (c = 0; c < 3; c++) {{
                    f32 cur = (f32)sPrevSnowVertices[b].vertices[v].v.ob[c];
                    f32 half = (f32)sPrevSnowVertices[b].halfVertices[v].v.ob[c];
                    f32 prev = 2.0f * half - cur;
                    sSnowScratchVertices[b][v].v.ob[c] = (s16)(omt * prev + t * cur);
                }}
            }}
            gSPVertex(sPrevSnowVertices[b].pos,
                      VIRTUAL_TO_PHYSICAL(sSnowScratchVertices[b]), 15, 0);
        }}
    }}
}}

void patch_interpolated_snow_particles(void) {{
    patch_interpolated_snow_particles_at(1.0f);
}}""",
        "envfx_snow patch_interpolated_snow_particles",
    )

    replace_once(
        p,
        """        *v = vertBuf[i];
    }
    sPrevSnowVertices[index / 5].pos = gfx;""",
        """        *v = vertBuf[i];
        sPrevSnowVertices[index / 5].halfVertices[i] = vertBufInterpolated[i];
    }
    sPrevSnowVertices[index / 5].pos = gfx;""",
        "envfx_snow save halfVertices",
    )


def patch_pc_main_c_upgrade_all5(sm64ex_dir: Path) -> None:
    """Upgrades an already-patched pc_main.c from Stage 2b to call all 5 new _at(t) hooks."""
    p = sm64ex_dir / "src/pc/pc_main.c"
    text = p.read_text(encoding="utf-8")
    if MARKER_ALL5 in text:
        return
    old_block = """void produce_interpolated_frame(float t) {
    extern void mtx_patch_interpolated_at(float t);
    extern void patch_interpolated_bubble_particles_at(float t);
    extern void patch_interpolated_snow_particles_at(float t);
    gfx_start_frame();
    mtx_patch_interpolated_at(t);
    patch_interpolated_bubble_particles_at(t);
    patch_interpolated_snow_particles_at(t);
    if (t >= 0.999f) {
        extern void patch_screen_transition_interpolated(void);
        extern void patch_title_screen_scales(void);
        extern void patch_interpolated_dialog(void);
        extern void patch_interpolated_hud(void);
        extern void patch_interpolated_paintings(void);
        patch_screen_transition_interpolated();
        patch_title_screen_scales();
        patch_interpolated_dialog();
        patch_interpolated_hud();
        patch_interpolated_paintings();
    }
    send_display_list(gGfxSPTask);
    gfx_end_frame();
}"""
    new_block = f"""{MARKER_ALL5}
void produce_interpolated_frame(float t) {{
    extern void mtx_patch_interpolated_at(float t);
    extern void patch_interpolated_bubble_particles_at(float t);
    extern void patch_interpolated_snow_particles_at(float t);
    extern void patch_screen_transition_interpolated_at(float t);
    extern void patch_title_screen_scales_at(float t);
    extern void patch_interpolated_dialog_at(float t);
    extern void patch_interpolated_hud_at(float t);
    extern void patch_interpolated_paintings_at(float t);
    gfx_start_frame();
    mtx_patch_interpolated_at(t);
    patch_interpolated_bubble_particles_at(t);
    patch_interpolated_snow_particles_at(t);
    patch_screen_transition_interpolated_at(t);
    patch_title_screen_scales_at(t);
    patch_interpolated_dialog_at(t);
    patch_interpolated_hud_at(t);
    patch_interpolated_paintings_at(t);
    send_display_list(gGfxSPTask);
    gfx_end_frame();
}}"""
    replace_once(p, old_block, new_block, "pc_main upgrade all5")


def patch_paintings_c(sm64ex_dir: Path) -> None:
    p = sm64ex_dir / "src/game/paintings.c"
    text = p.read_text(encoding="utf-8")
    if MARKER in text:
        return
    replace_once(
        p,
        """static Vtx sLastVertices[2 * 264 * 3];
static u32 sLastVerticesTimestamp;
static Vtx *sVerticesPtr[2];
static s32 sVerticesCount;

void patch_interpolated_paintings(void) {
    if (sVerticesPtr[0] != NULL) {
        s32 i;
        if (sVerticesPtr[1] != NULL) {
            for (i = 0; i < sVerticesCount / 2; i++) {
                sVerticesPtr[0][i] = sLastVertices[i];
            }
            for (; i < sVerticesCount; i++) {
                sVerticesPtr[1][i - sVerticesCount / 2] = sLastVertices[i];
            }
        } else {
            for (i = 0; i < sVerticesCount; i++) {
                sVerticesPtr[0][i] = sLastVertices[i];
            }
        }
        sVerticesPtr[0] = NULL;
        sVerticesPtr[1] = NULL;
        sVerticesCount = 0;
    }
}""",
        f"""{MARKER}
static Vtx sPrevVertices[2 * 264 * 3];
static Vtx sLastVertices[2 * 264 * 3];
static u32 sLastVerticesTimestamp;
static u32 sVerticesCaptureTimer;
static Vtx *sVerticesPtr[2];
static s32 sVerticesCount;

void patch_interpolated_paintings_at(f32 t) {{
    if (sVerticesPtr[0] != NULL && sVerticesCaptureTimer == gGlobalTimer) {{
        s32 i, c;
        f32 omt = 1.0f - t;
        s32 half = sVerticesCount / 2;
        for (i = 0; i < sVerticesCount; i++) {{
            Vtx *dst = (sVerticesPtr[1] != NULL && i >= half)
                ? &sVerticesPtr[1][i - half]
                : &sVerticesPtr[0][i];
            *dst = sLastVertices[i];
            if (t < 0.999f) {{
                for (c = 0; c < 3; c++) {{
                    dst->n.ob[c] = (s16)(omt * (f32)sPrevVertices[i].n.ob[c] + t * (f32)sLastVertices[i].n.ob[c]);
                    dst->n.n[c]  = (s8) (omt * (f32)sPrevVertices[i].n.n[c]  + t * (f32)sLastVertices[i].n.n[c]);
                }}
            }}
        }}
    }}
}}

void patch_interpolated_paintings(void) {{
    patch_interpolated_paintings_at(1.0f);
}}""",
        "paintings patch_interpolated_paintings",
    )
    replace_once(
        p,
        """    if (sVerticesCount >= numVtx * 2) {
        sVerticesCount = 0;
    }
    for (map = 0; map < numVtx; map++) {
        Vtx v = verts[map];
        if (gGlobalTimer == sLastVerticesTimestamp + 1) {
            s32 i;
            for (i = 0; i < 3; i++) {
                verts[map].n.ob[i] = (v.n.ob[i] + sLastVertices[sVerticesCount + map].n.ob[i]) / 2;
                verts[map].n.n[i] = (v.n.n[i] + sLastVertices[sVerticesCount + map].n.n[i]) / 2;
            }
        }
        sLastVertices[sVerticesCount + map] = v;
    }
    sVerticesPtr[sVerticesCount / numVtx] = verts;
    sVerticesCount += numVtx;""",
        """    if (sVerticesCaptureTimer != gGlobalTimer || sVerticesCount >= numVtx * 2) {
        sVerticesCount = 0;
        sVerticesPtr[0] = NULL;
        sVerticesPtr[1] = NULL;
    }
    for (map = 0; map < numVtx; map++) {
        Vtx v = verts[map];
        if (gGlobalTimer == sLastVerticesTimestamp + 1) {
            s32 i;
            sPrevVertices[sVerticesCount + map] = sLastVertices[sVerticesCount + map];
            for (i = 0; i < 3; i++) {
                verts[map].n.ob[i] = (v.n.ob[i] + sLastVertices[sVerticesCount + map].n.ob[i]) / 2;
                verts[map].n.n[i] = (v.n.n[i] + sLastVertices[sVerticesCount + map].n.n[i]) / 2;
            }
        } else {
            sPrevVertices[sVerticesCount + map] = v;
        }
        sLastVertices[sVerticesCount + map] = v;
    }
    sVerticesPtr[sVerticesCount / numVtx] = verts;
    sVerticesCount += numVtx;
    sVerticesCaptureTimer = gGlobalTimer;""",
        "paintings save prev vertices",
    )


def patch_hud_c(sm64ex_dir: Path) -> None:
    p = sm64ex_dir / "src/game/hud.c"
    text = p.read_text(encoding="utf-8")
    if MARKER in text:
        return
    replace_once(
        p,
        """static u32 sPowerMeterLastRenderTimestamp;
static s16 sPowerMeterLastY;
static Gfx *sPowerMeterDisplayListPos;

void patch_interpolated_hud(void) {
    if (sPowerMeterDisplayListPos != NULL) {
        Mtx *mtx = alloc_display_list(sizeof(Mtx));
        guTranslate(mtx, (f32) sPowerMeterHUD.x, (f32) sPowerMeterHUD.y, 0);
        gSPMatrix(sPowerMeterDisplayListPos, VIRTUAL_TO_PHYSICAL(mtx),
              G_MTX_MODELVIEW | G_MTX_MUL | G_MTX_PUSH);
        sPowerMeterDisplayListPos = NULL;
    }
}""",
        f"""{MARKER}
static u32 sPowerMeterLastRenderTimestamp;
static s16 sPowerMeterLastY;
static f32 sPowerMeterPrevY;
static f32 sPowerMeterCurrY;
static Mtx sPowerMeterInterpMtx;
static Gfx *sPowerMeterDisplayListPos;

void patch_interpolated_hud_at(f32 t) {{
    if (sPowerMeterDisplayListPos != NULL && sPowerMeterLastRenderTimestamp == gGlobalTimer) {{
        f32 y = sPowerMeterPrevY + (sPowerMeterCurrY - sPowerMeterPrevY) * t;
        guTranslate(&sPowerMeterInterpMtx, (f32) sPowerMeterHUD.x, y, 0);
        gSPMatrix(sPowerMeterDisplayListPos, VIRTUAL_TO_PHYSICAL(&sPowerMeterInterpMtx),
                  G_MTX_MODELVIEW | G_MTX_MUL | G_MTX_PUSH);
    }}
}}

void patch_interpolated_hud(void) {{
    patch_interpolated_hud_at(1.0f);
}}""",
        "hud patch_interpolated_hud",
    )
    replace_once(
        p,
        """    if (gGlobalTimer == sPowerMeterLastRenderTimestamp + 1) {
        interpolatedY = (sPowerMeterLastY + sPowerMeterHUD.y) / 2.0f;
    } else {
        interpolatedY = sPowerMeterHUD.y;
    }
    guTranslate(mtx, (f32) sPowerMeterHUD.x, interpolatedY, 0);
    sPowerMeterLastY = sPowerMeterHUD.y;""",
        """    if (gGlobalTimer == sPowerMeterLastRenderTimestamp + 1) {
        sPowerMeterPrevY = (f32) sPowerMeterLastY;
        interpolatedY = (sPowerMeterLastY + sPowerMeterHUD.y) / 2.0f;
    } else {
        sPowerMeterPrevY = (f32) sPowerMeterHUD.y;
        interpolatedY = sPowerMeterHUD.y;
    }
    sPowerMeterCurrY = (f32) sPowerMeterHUD.y;
    guTranslate(mtx, (f32) sPowerMeterHUD.x, interpolatedY, 0);
    sPowerMeterLastY = sPowerMeterHUD.y;""",
        "hud capture prev/curr Y",
    )


def patch_ingame_menu_c(sm64ex_dir: Path) -> None:
    p = sm64ex_dir / "src/game/ingame_menu.c"
    text = p.read_text(encoding="utf-8")
    if MARKER in text:
        return
    replace_once(
        p,
        """static Gfx *sInterpolatedDialogOffsetPos;
static f32 sInterpolatedDialogOffset;
static Gfx *sInterpolatedDialogRotationPos;
static f32 sInterpolatedDialogScale;
static f32 sInterpolatedDialogRotation;
static Gfx *sInterpolatedDialogZoomPos;

void patch_interpolated_dialog(void) {
    Mtx *matrix;

    if (sInterpolatedDialogOffsetPos != NULL) {
        matrix = (Mtx *) alloc_display_list(sizeof(Mtx));
        guTranslate(matrix, 0, sInterpolatedDialogOffset, 0);
        gSPMatrix(sInterpolatedDialogOffsetPos, VIRTUAL_TO_PHYSICAL(matrix), G_MTX_MODELVIEW | G_MTX_MUL | G_MTX_NOPUSH);
        sInterpolatedDialogOffsetPos = NULL;
    }
    if (sInterpolatedDialogRotationPos != NULL) {
        matrix = (Mtx *) alloc_display_list(sizeof(Mtx));
        guScale(matrix, 1.0 / sInterpolatedDialogScale, 1.0 / sInterpolatedDialogScale, 1.0f);
        gSPMatrix(sInterpolatedDialogRotationPos++, VIRTUAL_TO_PHYSICAL(matrix), G_MTX_MODELVIEW | G_MTX_MUL | G_MTX_NOPUSH);
        matrix = (Mtx *) alloc_display_list(sizeof(Mtx));
        guRotate(matrix, sInterpolatedDialogRotation * 4.0f, 0, 0, 1.0f);
        gSPMatrix(sInterpolatedDialogRotationPos, VIRTUAL_TO_PHYSICAL(matrix), G_MTX_MODELVIEW | G_MTX_MUL | G_MTX_NOPUSH);
        sInterpolatedDialogRotationPos = NULL;
    }
    if (sInterpolatedDialogZoomPos != NULL) {
        matrix = (Mtx *) alloc_display_list(sizeof(Mtx));
        guTranslate(matrix, 65.0 - (65.0 / sInterpolatedDialogScale), (40.0 / sInterpolatedDialogScale) - 40, 0);
        gSPMatrix(sInterpolatedDialogZoomPos++, VIRTUAL_TO_PHYSICAL(matrix), G_MTX_MODELVIEW | G_MTX_MUL | G_MTX_NOPUSH);
        matrix = (Mtx *) alloc_display_list(sizeof(Mtx));
        guScale(matrix, 1.0 / sInterpolatedDialogScale, 1.0 / sInterpolatedDialogScale, 1.0f);
        gSPMatrix(sInterpolatedDialogZoomPos, VIRTUAL_TO_PHYSICAL(matrix), G_MTX_MODELVIEW | G_MTX_MUL | G_MTX_NOPUSH);
        sInterpolatedDialogZoomPos = NULL;
    }
}""",
        f"""{MARKER}
static Gfx *sInterpolatedDialogOffsetPos;
static f32 sInterpolatedDialogOffset;
static f32 sInterpolatedDialogOffsetPrev;
static u32 sInterpolatedDialogOffsetTimer;
static Mtx sDialogOffsetMtx;

static Gfx *sInterpolatedDialogRotationPos;
static f32 sInterpolatedDialogScale;
static f32 sInterpolatedDialogScalePrev;
static f32 sInterpolatedDialogRotation;
static f32 sInterpolatedDialogRotationPrev;
static u32 sInterpolatedDialogRotationTimer;
static Mtx sDialogRotScaleMtx;
static Mtx sDialogRotAngleMtx;

static Gfx *sInterpolatedDialogZoomPos;
static u32 sInterpolatedDialogZoomTimer;
static Mtx sDialogZoomTransMtx;
static Mtx sDialogZoomScaleMtx;

void patch_interpolated_dialog_at(f32 t) {{
    if (sInterpolatedDialogOffsetPos != NULL && sInterpolatedDialogOffsetTimer == gGlobalTimer) {{
        f32 off = sInterpolatedDialogOffsetPrev + (sInterpolatedDialogOffset - sInterpolatedDialogOffsetPrev) * t;
        guTranslate(&sDialogOffsetMtx, 0, off, 0);
        gSPMatrix(sInterpolatedDialogOffsetPos, VIRTUAL_TO_PHYSICAL(&sDialogOffsetMtx), G_MTX_MODELVIEW | G_MTX_MUL | G_MTX_NOPUSH);
    }}
    if (sInterpolatedDialogRotationPos != NULL && sInterpolatedDialogRotationTimer == gGlobalTimer) {{
        f32 sc = sInterpolatedDialogScalePrev + (sInterpolatedDialogScale - sInterpolatedDialogScalePrev) * t;
        f32 rot = sInterpolatedDialogRotationPrev + (sInterpolatedDialogRotation - sInterpolatedDialogRotationPrev) * t;
        guScale(&sDialogRotScaleMtx, 1.0f / sc, 1.0f / sc, 1.0f);
        gSPMatrix(sInterpolatedDialogRotationPos, VIRTUAL_TO_PHYSICAL(&sDialogRotScaleMtx), G_MTX_MODELVIEW | G_MTX_MUL | G_MTX_NOPUSH);
        guRotate(&sDialogRotAngleMtx, rot * 4.0f, 0, 0, 1.0f);
        gSPMatrix(sInterpolatedDialogRotationPos + 1, VIRTUAL_TO_PHYSICAL(&sDialogRotAngleMtx), G_MTX_MODELVIEW | G_MTX_MUL | G_MTX_NOPUSH);
    }}
    if (sInterpolatedDialogZoomPos != NULL && sInterpolatedDialogZoomTimer == gGlobalTimer) {{
        f32 sc = sInterpolatedDialogScalePrev + (sInterpolatedDialogScale - sInterpolatedDialogScalePrev) * t;
        guTranslate(&sDialogZoomTransMtx, 65.0f - (65.0f / sc), (40.0f / sc) - 40.0f, 0);
        gSPMatrix(sInterpolatedDialogZoomPos, VIRTUAL_TO_PHYSICAL(&sDialogZoomTransMtx), G_MTX_MODELVIEW | G_MTX_MUL | G_MTX_NOPUSH);
        guScale(&sDialogZoomScaleMtx, 1.0f / sc, 1.0f / sc, 1.0f);
        gSPMatrix(sInterpolatedDialogZoomPos + 1, VIRTUAL_TO_PHYSICAL(&sDialogZoomScaleMtx), G_MTX_MODELVIEW | G_MTX_MUL | G_MTX_NOPUSH);
    }}
}}

void patch_interpolated_dialog(void) {{
    patch_interpolated_dialog_at(1.0f);
}}""",
        "ingame_menu patch_interpolated_dialog",
    )
    replace_once(
        p,
        """                sInterpolatedDialogRotationPos = gDisplayListHead;
                if (gDialogBoxState == DIALOG_STATE_OPENING) {
                    sInterpolatedDialogScale = gDialogBoxScale - 2 / 2;
                    sInterpolatedDialogRotation = gDialogBoxOpenTimer - 7.5f / 2;
                } else {
                    sInterpolatedDialogScale = gDialogBoxScale + 2 / 2;
                    sInterpolatedDialogRotation = gDialogBoxOpenTimer + 7.5f / 2;
                }""",
        """                sInterpolatedDialogRotationPos = gDisplayListHead;
                sInterpolatedDialogRotationTimer = gGlobalTimer;
                sInterpolatedDialogScalePrev = gDialogBoxScale;
                sInterpolatedDialogRotationPrev = gDialogBoxOpenTimer;
                if (gDialogBoxState == DIALOG_STATE_OPENING) {
                    sInterpolatedDialogScale = gDialogBoxScale - 2.0f;
                    sInterpolatedDialogRotation = gDialogBoxOpenTimer - 7.5f;
                } else {
                    sInterpolatedDialogScale = gDialogBoxScale + 2.0f;
                    sInterpolatedDialogRotation = gDialogBoxOpenTimer + 7.5f;
                }""",
        "ingame_menu dialog rotation capture",
    )
    replace_once(
        p,
        """                sInterpolatedDialogZoomPos = gDisplayListHead;
                if (gDialogBoxState == DIALOG_STATE_OPENING) {
                    sInterpolatedDialogScale = gDialogBoxScale - 2 / 2;
                } else {
                    sInterpolatedDialogScale = gDialogBoxScale + 2 / 2;
                }""",
        """                sInterpolatedDialogZoomPos = gDisplayListHead;
                sInterpolatedDialogZoomTimer = gGlobalTimer;
                sInterpolatedDialogScalePrev = gDialogBoxScale;
                if (gDialogBoxState == DIALOG_STATE_OPENING) {
                    sInterpolatedDialogScale = gDialogBoxScale - 2.0f;
                } else {
                    sInterpolatedDialogScale = gDialogBoxScale + 2.0f;
                }""",
        "ingame_menu dialog zoom capture",
    )
    replace_once(
        p,
        """        sInterpolatedDialogOffset = gDialogScrollOffsetY + dialog->linesPerBox;
        sInterpolatedDialogOffsetPos = gDisplayListHead;""",
        """        sInterpolatedDialogOffsetPrev = (f32) gDialogScrollOffsetY;
        sInterpolatedDialogOffset = (f32) gDialogScrollOffsetY + (f32) dialog->linesPerBox * 2.0f;
        sInterpolatedDialogOffsetPos = gDisplayListHead;
        sInterpolatedDialogOffsetTimer = gGlobalTimer;""",
        "ingame_menu dialog offset capture",
    )


def patch_screen_transition_c(sm64ex_dir: Path) -> None:
    p = sm64ex_dir / "src/game/screen_transition.c"
    text = p.read_text(encoding="utf-8")
    if MARKER in text:
        return
    replace_once(
        p,
        """static Gfx *sScreenTransitionVerticesPos[2];
static Vtx *sScreenTransitionVertices;

void patch_screen_transition_interpolated(void) {
    if (sScreenTransitionVerticesPos[0] != NULL) {
        gSPVertex(sScreenTransitionVerticesPos[0], VIRTUAL_TO_PHYSICAL(sScreenTransitionVertices), 8, 0);
        gSPVertex(sScreenTransitionVerticesPos[1], VIRTUAL_TO_PHYSICAL(sScreenTransitionVertices), 4, 0);
        sScreenTransitionVerticesPos[0] = NULL;
        sScreenTransitionVerticesPos[1] = NULL;
        sScreenTransitionVertices = NULL;
    }
}""",
        f"""{MARKER}
static Gfx *sScreenTransitionVerticesPos[2];
static Vtx *sScreenTransitionVertices;
static Vtx sScreenTransPrevVerts[8];
static Vtx sScreenTransCurrVerts[8];
static Vtx sScreenTransInterpVerts[8];
static u32 sScreenTransTimer;

void patch_screen_transition_interpolated_at(f32 t) {{
    if (sScreenTransitionVerticesPos[0] != NULL && sScreenTransTimer == gGlobalTimer) {{
        s32 v, c;
        f32 omt = 1.0f - t;
        for (v = 0; v < 8; v++) {{
            sScreenTransInterpVerts[v] = sScreenTransCurrVerts[v];
            if (t < 0.999f) {{
                for (c = 0; c < 3; c++) {{
                    sScreenTransInterpVerts[v].v.ob[c] = (s16)(
                        omt * (f32)sScreenTransPrevVerts[v].v.ob[c] +
                        t   * (f32)sScreenTransCurrVerts[v].v.ob[c]
                    );
                }}
            }}
        }}
        gSPVertex(sScreenTransitionVerticesPos[0], VIRTUAL_TO_PHYSICAL(sScreenTransInterpVerts), 8, 0);
        gSPVertex(sScreenTransitionVerticesPos[1], VIRTUAL_TO_PHYSICAL(sScreenTransInterpVerts), 4, 0);
    }}
}}

void patch_screen_transition_interpolated(void) {{
    patch_screen_transition_interpolated_at(1.0f);
}}""",
        "screen_transition patch_screen_transition_interpolated",
    )
    replace_once(
        p,
        """    s16 texTransRadius = calc_tex_transition_radius(fadeTimer, 1.0f, transTime, transData);
    s16 texTransRadiusInterpolated = calc_tex_transition_radius(fadeTimer, 0.5f, transTime, transData);
    Vtx *verts = alloc_display_list(8 * sizeof(*verts));
    Vtx *vertsInterpolated = alloc_display_list(8 * sizeof(*vertsInterpolated));

    if (verts != NULL && vertsInterpolated != NULL) {
        load_tex_transition_vertex(verts, fadeTimer, transData, centerTransX, centerTransY, texTransRadius, transTexType);
        load_tex_transition_vertex(vertsInterpolated, fadeTimer, transData, centerTransX, centerTransY, texTransRadiusInterpolated, transTexType);
        sScreenTransitionVertices = verts;""",
        """    s16 texTransRadius = calc_tex_transition_radius(fadeTimer, 1.0f, transTime, transData);
    s16 texTransRadiusPrev = calc_tex_transition_radius(fadeTimer, 0.0f, transTime, transData);
    s16 texTransRadiusInterpolated = calc_tex_transition_radius(fadeTimer, 0.5f, transTime, transData);
    Vtx *verts = alloc_display_list(8 * sizeof(*verts));
    Vtx *vertsInterpolated = alloc_display_list(8 * sizeof(*vertsInterpolated));

    if (verts != NULL && vertsInterpolated != NULL) {
        load_tex_transition_vertex(verts, fadeTimer, transData, centerTransX, centerTransY, texTransRadius, transTexType);
        load_tex_transition_vertex(vertsInterpolated, fadeTimer, transData, centerTransX, centerTransY, texTransRadiusInterpolated, transTexType);
        load_tex_transition_vertex(sScreenTransPrevVerts, fadeTimer, transData, centerTransX, centerTransY, texTransRadiusPrev, transTexType);
        memcpy(sScreenTransCurrVerts, verts, 8 * sizeof(Vtx));
        sScreenTransTimer = gGlobalTimer;
        sScreenTransitionVertices = verts;""",
        "screen_transition capture prev/curr verts",
    )


def patch_intro_geo_c(sm64ex_dir: Path) -> None:
    p = sm64ex_dir / "src/menu/intro_geo.c"
    text = p.read_text(encoding="utf-8")
    if MARKER in text:
        return
    replace_once(
        p,
        """static Gfx *sIntroScalePos;
static Vec3f sIntroScale;

void patch_title_screen_scales(void) {
    if (sIntroScalePos != NULL) {
        Mtx *scaleMat = alloc_display_list(sizeof(*scaleMat));
        guScale(scaleMat, sIntroScale[0], sIntroScale[1], sIntroScale[2]);
        gSPMatrix(sIntroScalePos, scaleMat, G_MTX_MODELVIEW | G_MTX_MUL | G_MTX_PUSH);
        sIntroScalePos = NULL;
    }
}""",
        f"""{MARKER}
extern u32 gGlobalTimer;
static Gfx *sIntroScalePos;
static Vec3f sIntroScalePrev;
static Vec3f sIntroScale;
static Mtx sIntroScaleMtx;
static u32 sIntroScaleTimer;

void patch_title_screen_scales_at(f32 t) {{
    if (sIntroScalePos != NULL && sIntroScaleTimer == gGlobalTimer) {{
        f32 omt = 1.0f - t;
        f32 sx = omt * sIntroScalePrev[0] + t * sIntroScale[0];
        f32 sy = omt * sIntroScalePrev[1] + t * sIntroScale[1];
        f32 sz = omt * sIntroScalePrev[2] + t * sIntroScale[2];
        guScale(&sIntroScaleMtx, sx, sy, sz);
        gSPMatrix(sIntroScalePos, &sIntroScaleMtx, G_MTX_MODELVIEW | G_MTX_MUL | G_MTX_PUSH);
    }}
}}

void patch_title_screen_scales(void) {{
    patch_title_screen_scales_at(1.0f);
}}""",
        "intro_geo patch_title_screen_scales",
    )
    replace_once(
        p,
        """        vec3f_set(scale, scaleX, scaleY, scaleZ);
        interpolate_vectors(scaleInterpolated, sIntroScale, scale);
        vec3f_set(sIntroScale, scaleX, scaleY, scaleZ);
        guScale(scaleMat, scaleInterpolated[0], scaleInterpolated[1], scaleInterpolated[2]);
        sIntroScalePos = displayListIter;""",
        """        vec3f_set(scale, scaleX, scaleY, scaleZ);
        vec3f_copy(sIntroScalePrev, sIntroScale);
        interpolate_vectors(scaleInterpolated, sIntroScale, scale);
        vec3f_set(sIntroScale, scaleX, scaleY, scaleZ);
        guScale(scaleMat, scaleInterpolated[0], scaleInterpolated[1], scaleInterpolated[2]);
        sIntroScalePos = displayListIter;
        sIntroScaleTimer = gGlobalTimer;""",
        "intro_geo capture prev scale",
    )


def apply(sm64ex_dir: Path) -> None:
    patch_graph_node_h(sm64ex_dir)
    patch_rendering_graph_node_c(sm64ex_dir)
    patch_envfx_bubbles_c(sm64ex_dir)
    patch_envfx_snow_c(sm64ex_dir)
    patch_paintings_c(sm64ex_dir)
    patch_hud_c(sm64ex_dir)
    patch_ingame_menu_c(sm64ex_dir)
    patch_screen_transition_c(sm64ex_dir)
    patch_intro_geo_c(sm64ex_dir)
    patch_pc_main_c(sm64ex_dir)
    patch_pc_main_c_upgrade_all5(sm64ex_dir)
    patch_unity_bridge_c(sm64ex_dir)
    print("Applied arbitrary-t interpolation patch (all sites: matrices, particles, paintings, hud, dialog, transition, intro)", flush=True)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: patch_arbitrary_t.py <sm64ex_dir>")
    apply(Path(sys.argv[1]))
