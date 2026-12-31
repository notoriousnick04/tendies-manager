/* Host driver for the shared TMCaml core. Mirrors the geometry and
 * invariants tendiesd enforces at install time so fixtures can be
 * exercised without a device. */
#include "TMCaml.h"

#include <png.h>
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

static void print_result(const TMCamlResult *r) {
    printf("ok=%d", r->ok ? 1 : 0);
    if (r->error[0]) printf(" error=%s", r->error);
    printf(" steps=");
    for (int i = 0; i < r->step_count; i++) printf("%s%s", i ? "," : "", r->steps[i].name);
    printf("\n  before: ");
    print_stats(&r->before);
    printf("  after:  ");
    print_stats(&r->after);
}

static bool png_opaque(void *ctx, const char *layer_id, const char *src, const char *bg) {
    (void)layer_id;
    const char *ca_dir = ctx;
    if (!src) {
        if (!bg) return false;
        double r = 0, g = 0, b = 0, a = 1;
        int n = sscanf(bg, "%lf %lf %lf %lf", &r, &g, &b, &a);
        return n >= 3 && (n < 4 || a >= 0.9);
    }
    if (!ca_dir) return false;
    size_t n = strlen(ca_dir) + strlen(src) + 2;
    char *path = malloc(n);
    if (!path) return false;
    snprintf(path, n, "%s/%s", ca_dir, src);
    FILE *f = fopen(path, "rb");
    free(path);
    if (!f) return false;
    png_structp png = png_create_read_struct(PNG_LIBPNG_VER_STRING, NULL, NULL, NULL);
    png_infop info = png ? png_create_info_struct(png) : NULL;
    if (!png || !info) { png_destroy_read_struct(&png, info ? &info : NULL, NULL); fclose(f); return false; }
    if (setjmp(png_jmpbuf(png))) { png_destroy_read_struct(&png, &info, NULL); fclose(f); return false; }
    png_init_io(png, f);
    png_read_info(png, info);
    png_uint_32 w = png_get_image_width(png, info), h = png_get_image_height(png, info);
    int ct = png_get_color_type(png, info), bd = png_get_bit_depth(png, info);
    if (w == 0 || h == 0 || w > 8192 || h > 8192) { fclose(f); return false; }
    if (ct == PNG_COLOR_TYPE_PALETTE) png_set_palette_to_rgb(png);
    if (ct == PNG_COLOR_TYPE_GRAY && bd < 8) png_set_expand_gray_1_2_4_to_8(png);
    if (png_get_valid(png, info, PNG_INFO_tRNS)) png_set_tRNS_to_alpha(png);
    png_set_strip_16(png);
    if (ct == PNG_COLOR_TYPE_RGB || ct == PNG_COLOR_TYPE_GRAY || ct == PNG_COLOR_TYPE_PALETTE) png_set_filler(png, 0xFF, PNG_FILLER_AFTER);
    if (ct == PNG_COLOR_TYPE_GRAY || ct == PNG_COLOR_TYPE_GRAY_ALPHA) png_set_gray_to_rgb(png);
    png_read_update_info(png, info);
    size_t rowbytes = png_get_rowbytes(png, info);
    if (rowbytes != (size_t)w * 4) { png_destroy_read_struct(&png, &info, NULL); fclose(f); return false; }
    png_bytep row = malloc(rowbytes);
    if (!row) { png_destroy_read_struct(&png, &info, NULL); fclose(f); return false; }
    bool opaque = true;
    for (png_uint_32 y = 0; y < h && opaque; y++) {
        png_read_row(png, row, NULL);
        for (png_uint_32 x = 0; x < w; x++) {
            if (row[x * 4 + 3] < 250) { opaque = false; break; }
        }
    }
    free(row);
    png_destroy_read_struct(&png, &info, NULL);
    fclose(f);
    return opaque;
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

static int cmd_backport(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: backport <background.caml> <floating.caml> [asset_src_dir]\n"); return 2; }
    TMCamlResult r;
    bool ok = TMCamlBackportParameterized(argv[0], argv[1], argc > 2 ? argv[2] : NULL, &r);
    print_result(&r);
    return ok ? 0 : 1;
}

static int cmd_normalize(int argc, char **argv) {
    if (argc < 1) { fprintf(stderr, "usage: normalize <main.caml>\n"); return 2; }
    TMCamlResult r;
    bool ok = TMCamlNormalizeClassic(argv[0], &r);
    print_result(&r);
    return ok ? 0 : 1;
}

static int cmd_relocate(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: relocate <floating.caml> <background.caml>\n"); return 2; }
    char *slash = strrchr(argv[0], '/');
    char *dir = slash ? strndup(argv[0], (size_t)(slash - argv[0])) : strdup(".");
    TMCamlResult r;
    bool ok = TMCamlRelocateOpaqueFloating(argv[0], argv[1], png_opaque, dir, &r);
    free(dir);
    print_result(&r);
    return ok ? 0 : 1;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: tmcamltool <classify|validate|backport|normalize|relocate> ...\n");
        return 2;
    }
    if (!strcmp(argv[1], "classify")) return cmd_classify(argc - 2, argv + 2);
    if (!strcmp(argv[1], "validate")) return cmd_validate(argc - 2, argv + 2);
    if (!strcmp(argv[1], "backport")) return cmd_backport(argc - 2, argv + 2);
    if (!strcmp(argv[1], "normalize")) return cmd_normalize(argc - 2, argv + 2);
    if (!strcmp(argv[1], "relocate")) return cmd_relocate(argc - 2, argv + 2);
    fprintf(stderr, "unknown command: %s\n", argv[1]);
    return 2;
}
