#ifndef TMCAML_H
#define TMCAML_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TMCamlDoc TMCamlDoc;
typedef struct TMCamlNode TMCamlNode;

typedef enum {
    TMCamlFamilyUnknown = 0,
    TMCamlFamilyClassic = 1,
    TMCamlFamilyParameterized = 2,
    TMCamlFamilyLiquidGlass = 3
} TMCamlFamily;

typedef struct {
    int layers;
    int state_setters;
    int transitions;
    int animations;
    int p_tags;
    int prop_groups;
    int parallax_groups;
    int style_blocks;
    int modules;
    int backdrop_nodes;
    int sdf_nodes;
    int displacement_markers;
    int sepia_out_of_range;
    int displacement_animations;
    int content_animations;
    int asset_refs;
    int missing_assets;
    bool has_style;
    bool has_floating;
    bool has_states;
    bool has_locked;
    bool has_unlock;
    bool has_sleep;
    bool has_transitions;
    double root_w;
    double root_h;
    TMCamlFamily family;
} TMCamlStats;

typedef struct {
    char name[48];
    bool changed;
} TMCamlStep;

typedef struct {
    bool ok;
    char error[256];
    int step_count;
    TMCamlStep steps[16];
    TMCamlStats before;
    TMCamlStats after;
} TMCamlResult;

/* Parse/serialize. Caller frees with TMCamlFree. */
TMCamlDoc *TMCamlParse(const char *xml, size_t len);
void TMCamlFree(TMCamlDoc *doc);
char *TMCamlSerialize(const TMCamlDoc *doc, size_t *out_len);

/* Model + family. ca_dir may be NULL to skip asset existence checks. */
void TMCamlAnalyze(const TMCamlDoc *doc, const char *ca_dir, TMCamlStats *out);

/* Named adapters; each returns true when the document was modified. */
bool TMCamlStripLiquidGlass(TMCamlDoc *doc);
bool TMCamlRenamePTags(TMCamlDoc *doc);
bool TMCamlClampSepia(TMCamlDoc *doc);
bool TMCamlStripDisplacementAnimations(TMCamlDoc *doc);
bool TMCamlEnsureStandardStates(TMCamlDoc *doc);

/* Full ParameterizedCA -> LayeredAnimation conversion of a background CAML.
 * If floating_path is non-NULL and the floating doc is synthesized
 * (contains _FLOATING and _CENTER_FLOATING, no CGImage/style), the
 * <CALayer id="floating"> subtree is split into floating_path and its
 * referenced assets are copied from the background CA dir.
 * If src_extra_dir is non-NULL, assets referenced by the split subtree are
 * looked up there first (defaults to background dir). */
bool TMCamlBackportParameterized(const char *background_path,
                                 const char *floating_path,
                                 const char *asset_src_dir,
                                 TMCamlResult *result);

/* Classic plane normalization: strip glass, ensure standard states. */
bool TMCamlNormalizeClassic(const char *caml_path, TMCamlResult *result);

/* Opaque Floating -> Background relocation. Callback decides opacity for a
 * leaf layer: src may be NULL for solid-color layers. */
typedef bool (*TMCamlOpaqueLayerFn)(void *ctx, const char *layer_id,
                                    const char *src, const char *background_color);
bool TMCamlRelocateOpaqueFloating(const char *floating_path,
                                  const char *background_path,
                                  TMCamlOpaqueLayerFn opaque_fn, void *ctx,
                                  TMCamlResult *result);

/* Invariant check. expected_w/h <= 0 skips the screen-class dimension check. */
bool TMCamlValidatePath(const char *caml_path, const char *ca_dir,
                        double expected_w, double expected_h,
                        char *error, size_t error_size);

bool TMCamlValidateDoc(const TMCamlDoc *doc, const char *ca_dir,
                       double expected_w, double expected_h,
                       char *error, size_t error_size);

const char *TMCamlFamilyName(TMCamlFamily family);

#ifdef __cplusplus
}
#endif

#endif
