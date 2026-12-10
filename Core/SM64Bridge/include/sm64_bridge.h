#ifndef SM64_BRIDGE_H
#define SM64_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

struct UnityBatch {
    uint32_t shader_id;
    int first_float, float_count, triangle_count;
    uint32_t texture0, texture1;
    int depth_test, depth_write, decal, blend;
    int viewport[4], scissor[4];
    int filter0, wraps0, wrapt0, filter1, wraps1, wrapt1;
};

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(struct UnityBatch) == 96, "UnityBatch must be 96 bytes");
#elif defined(__cplusplus) && __cplusplus >= 201103L
static_assert(sizeof(struct UnityBatch) == 96, "UnityBatch must be 96 bytes");
#endif

/* Options enum matching upstream native/fullgame/unity_options.h */
enum UnityOption {
    UNITY_OPT_REFRESH = 0,
    UNITY_OPT_RESOLUTION,
    UNITY_OPT_ANTIALIASING,
    UNITY_OPT_FOVEATION,
    UNITY_OPT_TEXTURES,
    UNITY_OPT_SHARPENING,
    UNITY_OPT_BRING_BACK,
    UNITY_OPT_DEFAULTS,
    UNITY_OPT_MASTER_VOLUME,
    UNITY_OPT_MUSIC_VOLUME,
    UNITY_OPT_SFX_VOLUME,
    UNITY_OPT_ENV_VOLUME,
    UNITY_OPT_HUD,
    UNITY_OPT_HANDS,
    UNITY_OPT_DIORAMA,
    UNITY_OPT_COUNT
};

/* Lifecycle & frame stepping (unity_bridge.c) */
int sm64unity_init(const char *save_path);
int sm64unity_tick(uint16_t pad, int8_t x, int8_t y);
int sm64unity_interpolates(void);
int sm64unity_render_at(float t);
int sm64unity_render_current(void);
int sm64unity_stage(void);
int sm64unity_error(void);
int sm64unity_batch_size(void);

/* Input / cursor / MR geometry flags (unity_bridge.c) */
void sm64unity_cursor(int enabled, float x, float y);
void sm64unity_mr_geometry(int enabled);
void sm64unity_draw_far(int enabled);
void sm64unity_hand_depth(float depth);
int sm64unity_face_joint(int id, float *out);

/* Render & audio readback (unity_bridge.c) */
const int *sm64unity_tags(void);
const float *sm64unity_camera(void);
const float *sm64unity_projections(void);
const struct UnityBatch *sm64unity_batches(int *count);
const float *sm64unity_vertices(int *count);
const uint8_t *sm64unity_texture(int id, int *w, int *h, int *version);
const int16_t *sm64unity_audio(int *count);
void sm64unity_audio_buffered(int frames);

/* Options, sky, billboards, carry & Mario state (unity_mr.c) */
unsigned int *sm64unity_options(void);
int sm64unity_option_count(void);
void sm64unity_billboards(int on, float x, float y, float z, float ux, float uy, float uz);
const char *sm64unity_sky_tile(int background, int index);
int sm64unity_sky(int *color);
void sm64unity_hold_camera(int hold);
int sm64unity_carry_mode(void);
/* Vision Pro host query (tools/patch_visionos_bridge.py): 1 while a pause/course menu, dialog or options menu is open. */
int sm64unity_menu_active(void);
/* One of the game's own sound effects (tools/patch_visionos_bridge.py); numbers: SM64Effect in SM64Bridge.swift. */
void sm64unity_play_effect(int effect);
int sm64unity_mario(float *state);
int sm64unity_carry(int mode, float x, float y, float z, float vx, float vy, float vz);
float sm64unity_room_floor(float x, float y, float z);

/* Room & hand collision meshes (unity_room.inc.h) */
int sm64unity_room_hands(const int16_t *triangles, int count);
int sm64unity_game_hands(const int16_t *triangles, int count);
int sm64unity_mario_on_hand(void);
void sm64unity_displace(float dx, float dy, float dz);
int sm64unity_room_mesh(const int16_t *triangles, int count);

#ifdef __cplusplus
}
#endif

#endif /* SM64_BRIDGE_H */
