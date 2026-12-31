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

/* Parse model. Caller frees with TMCamlFree. */
TMCamlDoc *TMCamlParse(const char *xml, size_t len);
void TMCamlFree(TMCamlDoc *doc);

/* Read-only classification. ca_dir may be NULL to skip asset existence checks. */
void TMCamlAnalyze(const TMCamlDoc *doc, const char *ca_dir, TMCamlStats *out);
const char *TMCamlFamilyName(TMCamlFamily family);

/* Read-only invariant check. expected_w/h <= 0 skips the screen-class dimension check. */
bool TMCamlValidatePath(const char *caml_path, const char *ca_dir,
                        double expected_w, double expected_h,
                        char *error, size_t error_size);

bool TMCamlValidateDoc(const TMCamlDoc *doc, const char *ca_dir,
                       double expected_w, double expected_h,
                       char *error, size_t error_size);

/* Structural check without the standard Locked/Unlock/Sleep state requirement.
 * Used for round-tripping older classic CAML packs that never shipped states. */
bool TMCamlValidateStructure(const TMCamlDoc *doc, const char *ca_dir,
                             double expected_w, double expected_h,
                             char *error, size_t error_size);

/* Rebuilds the document from every extracted layer: serializes the full layer
 * tree, reparses it, verifies every layer's coordinates and geometry match the
 * source exactly, and re-validates the result. Caller frees the returned XML. */
char *TMCamlRecomposeXML(const TMCamlDoc *doc, const char *ca_dir,
                         double expected_w, double expected_h,
                         size_t *out_len, int *layers_out,
                         char *error, size_t error_size);

#ifdef __cplusplus
}
#endif

#endif
