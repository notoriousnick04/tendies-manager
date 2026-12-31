/* Host driver for the shared TMCaml core. Mirrors the read-only
 * classification and validation tendiesd performs so fixtures can be
 * exercised without a device. */
#include "TMCaml.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static char *read_all(const char *path, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return NULL; }
    long sz = ftell(f);
    if (sz <= 0 || sz > 32 * 1024 * 1024) { fclose(f); return NULL; }
    rewind(f);
    char *buf = malloc((size_t)sz + 1);
    if (!buf) { fclose(f); return NULL; }
    size_t got = fread(buf, 1, (size_t)sz, f);
    fclose(f);
    if (got != (size_t)sz) { free(buf); return NULL; }
    buf[sz] = '\0';
    if (out_len) *out_len = (size_t)sz;
    return buf;
}

static void print_stats(const TMCamlStats *s) {
    printf("family=%s layers=%d states=%d/%d/%d transitions=%d setters=%d anims=%d p=%d style=%d/%d/%d glass=%d/%d sepia_oob=%d disp_anim=%d content_anim=%d refs=%d missing=%d bounds=%.1fx%.1f\n",
           TMCamlFamilyName(s->family), s->layers,
           s->has_locked, s->has_unlock, s->has_sleep, s->transitions, s->state_setters,
           s->animations, s->p_tags, s->style_blocks, s->prop_groups, s->parallax_groups,
           s->backdrop_nodes, s->sdf_nodes, s->sepia_out_of_range,
           s->displacement_animations, s->content_animations, s->asset_refs, s->missing_assets,
           s->root_w, s->root_h);
}

static int cmd_classify(int argc, char **argv) {
    if (argc < 1) { fprintf(stderr, "usage: classify <main.caml> [ca_dir]\n"); return 2; }
    size_t len = 0;
    char *xml = read_all(argv[0], &len);
    if (!xml) { fprintf(stderr, "read failed: %s\n", argv[0]); return 1; }
    TMCamlDoc *doc = TMCamlParse(xml, len);
    free(xml);
    if (!doc) { fprintf(stderr, "parse failed: %s\n", argv[0]); return 1; }
    TMCamlStats st;
    TMCamlAnalyze(doc, argc > 1 ? argv[1] : NULL, &st);
    print_stats(&st);
    TMCamlFree(doc);
    return 0;
}

static int cmd_validate(int argc, char **argv) {
    if (argc < 1) { fprintf(stderr, "usage: validate <main.caml> [ca_dir] [w h]\n"); return 2; }
    double w = argc > 2 ? atof(argv[2]) : 0, h = argc > 3 ? atof(argv[3]) : 0;
    char err[256] = {0};
    bool ok = TMCamlValidatePath(argv[0], argc > 1 ? argv[1] : NULL, w, h, err, sizeof(err));
    printf("%s%s%s\n", ok ? "valid" : "INVALID", err[0] ? ": " : "", err);
    return ok ? 0 : 1;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: tmcamltool <classify|validate> ...\n");
        return 2;
    }
    if (!strcmp(argv[1], "classify")) return cmd_classify(argc - 2, argv + 2);
    if (!strcmp(argv[1], "validate")) return cmd_validate(argc - 2, argv + 2);
    fprintf(stderr, "unknown command: %s\n", argv[1]);
    return 2;
}
