/* Portable C11 CAML DOM, read-only model and invariant validator.
 * Shared by tendiesd (iOS) and the host tendies-lab CLI. */
#include "TMCaml.h"

#include <ctype.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>

#define TM_MAX_INPUT_BYTES (32u * 1024u * 1024u)
#define TM_MAX_NODES 500000
#define TM_MAX_DEPTH 96
#define TM_MAX_ATTRS 128

struct TMCamlNode {
    char *name;
    char **akeys;
    char **avals;
    int acount;
    int acap;
    char *text;
    TMCamlNode **kids;
    int kcount;
    int kcap;
};

struct TMCamlDoc {
    TMCamlNode *root;
};

/* ------------------------------------------------------------------ util */

static char *tm_strdup(const char *s) {
    size_t n = strlen(s);
    char *p = malloc(n + 1);
    if (!p) return NULL;
    memcpy(p, s, n + 1);
    return p;
}

static char *tm_strndup(const char *s, size_t n) {
    char *p = malloc(n + 1);
    if (!p) return NULL;
    memcpy(p, s, n);
    p[n] = '\0';
    return p;
}

typedef struct {
    char *p;
    size_t len;
    size_t cap;
    bool failed;
} TmBuf;

static void tm_buf_appendn(TmBuf *b, const char *s, size_t n) {
    if (b->failed) return;
    if (b->len + n + 1 > b->cap) {
        size_t cap = b->cap ? b->cap * 2 : 256;
        while (cap < b->len + n + 1) cap *= 2;
        char *np = realloc(b->p, cap);
        if (!np) { b->failed = true; return; }
        b->p = np;
        b->cap = cap;
    }
    memcpy(b->p + b->len, s, n);
    b->len += n;
    b->p[b->len] = '\0';
}

static void tm_buf_appendc(TmBuf *b, char c) {
    tm_buf_appendn(b, &c, 1);
}

static void tm_buf_append_utf8(TmBuf *b, unsigned long cp) {
    char out[4];
    size_t n = 0;
    if (cp < 0x80) { out[n++] = (char)cp; }
    else if (cp < 0x800) {
        out[n++] = (char)(0xC0 | (cp >> 6));
        out[n++] = (char)(0x80 | (cp & 0x3F));
    } else if (cp < 0x10000) {
        out[n++] = (char)(0xE0 | (cp >> 12));
        out[n++] = (char)(0x80 | ((cp >> 6) & 0x3F));
        out[n++] = (char)(0x80 | (cp & 0x3F));
    } else if (cp <= 0x10FFFF) {
        out[n++] = (char)(0xF0 | (cp >> 18));
        out[n++] = (char)(0x80 | ((cp >> 12) & 0x3F));
        out[n++] = (char)(0x80 | ((cp >> 6) & 0x3F));
        out[n++] = (char)(0x80 | (cp & 0x3F));
    }
    tm_buf_appendn(b, out, n);
}

static char *tm_decode_entities(const char *s, size_t n) {
    TmBuf b = {0};
    for (size_t i = 0; i < n;) {
        if (s[i] == '&') {
            const char *semi = memchr(s + i, ';', n - i);
            if (semi) {
                size_t elen = (size_t)(semi - (s + i));
                const char *e = s + i + 1;
                if (elen == 3 && !strncmp(e, "amp", 3)) { tm_buf_appendc(&b, '&'); i += 5; continue; }
                if (elen == 2 && !strncmp(e, "lt", 2)) { tm_buf_appendc(&b, '<'); i += 4; continue; }
                if (elen == 2 && !strncmp(e, "gt", 2)) { tm_buf_appendc(&b, '>'); i += 4; continue; }
                if (elen == 4 && !strncmp(e, "quot", 4)) { tm_buf_appendc(&b, '"'); i += 6; continue; }
                if (elen == 4 && !strncmp(e, "apos", 4)) { tm_buf_appendc(&b, '\''); i += 6; continue; }
                if (elen >= 2 && e[0] == '#') {
                    char *endp = NULL;
                    unsigned long cp = (e[1] == 'x' || e[1] == 'X')
                        ? strtoul(e + 2, &endp, 16) : strtoul(e + 1, &endp, 10);
                    if (endp && *endp == '\0' && cp > 0 && cp <= 0x10FFFF) {
                        tm_buf_append_utf8(&b, cp);
                        i = (size_t)(semi - s) + 1;
                        continue;
                    }
                }
            }
        }
        tm_buf_appendc(&b, s[i++]);
    }
    if (b.failed) { free(b.p); return NULL; }
    if (!b.p) return tm_strdup("");
    return b.p;
}

/* ------------------------------------------------------------------ nodes */

static TMCamlNode *tm_node_new(const char *name) {
    TMCamlNode *n = calloc(1, sizeof(*n));
    if (!n) return NULL;
    n->name = tm_strdup(name);
    if (!n->name) { free(n); return NULL; }
    return n;
}

static void tm_node_free(TMCamlNode *n) {
    if (!n) return;
    for (int i = 0; i < n->acount; i++) {
        free(n->akeys[i]);
        free(n->avals[i]);
    }
    free(n->akeys);
    free(n->avals);
    for (int i = 0; i < n->kcount; i++) tm_node_free(n->kids[i]);
    free(n->kids);
    free(n->name);
    free(n->text);
    free(n);
}

static bool tm_node_add_child(TMCamlNode *parent, TMCamlNode *child) {
    if (parent->kcount >= TM_MAX_NODES) return false;
    if (parent->kcount == parent->kcap) {
        int cap = parent->kcap ? parent->kcap * 2 : 8;
        TMCamlNode **nk = realloc(parent->kids, (size_t)cap * sizeof(*nk));
        if (!nk) return false;
        parent->kids = nk;
        parent->kcap = cap;
    }
    parent->kids[parent->kcount++] = child;
    return true;
}

static const char *tm_attr(const TMCamlNode *n, const char *key) {
    if (!n) return NULL;
    for (int i = 0; i < n->acount; i++) {
        if (!strcmp(n->akeys[i], key)) return n->avals[i];
    }
    return NULL;
}

static bool tm_attr_set(TMCamlNode *n, const char *key, const char *val) {
    for (int i = 0; i < n->acount; i++) {
        if (!strcmp(n->akeys[i], key)) {
            char *nv = tm_strdup(val);
            if (!nv) return false;
            free(n->avals[i]);
            n->avals[i] = nv;
            return true;
        }
    }
    if (n->acount >= TM_MAX_ATTRS) return false;
    if (n->acount == n->acap) {
        int cap = n->acap ? n->acap * 2 : 8;
        char **nk = realloc(n->akeys, (size_t)cap * sizeof(*nk));
        if (!nk) return false;
        n->akeys = nk;
        char **nv = realloc(n->avals, (size_t)cap * sizeof(*nv));
        if (!nv) return false;
        n->avals = nv;
        n->acap = cap;
    }
    char *k = tm_strdup(key);
    char *v = tm_strdup(val);
    if (!k || !v) { free(k); free(v); return false; }
    n->akeys[n->acount] = k;
    n->avals[n->acount] = v;
    n->acount++;
    return true;
}

static TMCamlNode *tm_find_child(const TMCamlNode *parent, const char *name) {
    if (!parent) return NULL;
    for (int i = 0; i < parent->kcount; i++) {
        if (!strcmp(parent->kids[i]->name, name)) return parent->kids[i];
    }
    return NULL;
}

static void tm_append_text(TMCamlNode *n, const char *text, size_t len) {
    if (!n || !text || len == 0) return;
    size_t old = n->text ? strlen(n->text) : 0;
    char *nt = realloc(n->text, old + len + 1);
    if (!nt) return;
    memcpy(nt + old, text, len);
    nt[old + len] = '\0';
    n->text = nt;
}

/* ------------------------------------------------------------------ parser */

typedef struct {
    const char *s;
    size_t n;
    size_t pos;
    int nodes;
} TmParser;

static void tm_skip_ws(TmParser *p) {
    while (p->pos < p->n && isspace((unsigned char)p->s[p->pos])) p->pos++;
}

static const char *tm_find_lit(const char *hay, size_t hlen, const char *needle) {
    size_t nl = strlen(needle);
    if (!hay || nl == 0 || hlen < nl) return NULL;
    for (size_t i = 0; i + nl <= hlen; i++) {
        if (hay[i] == needle[0] && !memcmp(hay + i, needle, nl)) return hay + i;
    }
    return NULL;
}

static bool tm_starts(const TmParser *p, const char *lit) {
    size_t l = strlen(lit);
    return p->pos + l <= p->n && !memcmp(p->s + p->pos, lit, l);
}

static bool tm_skip_misc(TmParser *p) {
    for (;;) {
        tm_skip_ws(p);
        if (tm_starts(p, "<!--")) {
            const char *end = tm_find_lit(p->s + p->pos + 4, p->n - p->pos - 4, "-->");
            if (!end) return false;
            p->pos = (size_t)(end - p->s) + 3;
        } else if (tm_starts(p, "<?")) {
            const char *end = tm_find_lit(p->s + p->pos + 2, p->n - p->pos - 2, "?>");
            if (!end) return false;
            p->pos = (size_t)(end - p->s) + 2;
        } else if (tm_starts(p, "<!DOCTYPE") || tm_starts(p, "<!doctype")) {
            const char *end = memchr(p->s + p->pos, '>', p->n - p->pos);
            if (!end) return false;
            p->pos = (size_t)(end - p->s) + 1;
        } else {
            return true;
        }
    }
}

static bool tm_is_name_start(unsigned char c) {
    return isalpha(c) || c == '_' || c == ':';
}

static bool tm_is_name_char(unsigned char c) {
    return isalnum(c) || c == '_' || c == ':' || c == '-' || c == '.';
}

static TMCamlNode *tm_parse_element(TmParser *p, int depth) {
    if (depth > TM_MAX_DEPTH) return NULL;
    if (p->pos >= p->n || p->s[p->pos] != '<') return NULL;
    p->pos++;
    size_t nstart = p->pos;
    if (p->pos >= p->n || !tm_is_name_start((unsigned char)p->s[p->pos])) return NULL;
    while (p->pos < p->n && tm_is_name_char((unsigned char)p->s[p->pos])) p->pos++;
    char *name = tm_strndup(p->s + nstart, p->pos - nstart);
    if (!name) return NULL;
    TMCamlNode *node = tm_node_new(name);
    free(name);
    if (!node) return NULL;
    if (++p->nodes > TM_MAX_NODES) { tm_node_free(node); return NULL; }

    bool self_close = false;
    for (;;) {
        tm_skip_ws(p);
        if (p->pos >= p->n) { tm_node_free(node); return NULL; }
        if (p->s[p->pos] == '>') { p->pos++; break; }
        if (p->s[p->pos] == '/' && p->pos + 1 < p->n && p->s[p->pos + 1] == '>') {
            self_close = true;
            p->pos += 2;
            break;
        }
        size_t astart = p->pos;
        if (!tm_is_name_start((unsigned char)p->s[p->pos])) { tm_node_free(node); return NULL; }
        while (p->pos < p->n && tm_is_name_char((unsigned char)p->s[p->pos])) p->pos++;
        char *aname = tm_strndup(p->s + astart, p->pos - astart);
        if (!aname) { tm_node_free(node); return NULL; }
        tm_skip_ws(p);
        if (p->pos >= p->n || p->s[p->pos] != '=') { free(aname); tm_node_free(node); return NULL; }
        p->pos++;
        tm_skip_ws(p);
        if (p->pos >= p->n || (p->s[p->pos] != '"' && p->s[p->pos] != '\'')) {
            free(aname); tm_node_free(node); return NULL;
        }
        char q = p->s[p->pos++];
        size_t vstart = p->pos;
        while (p->pos < p->n && p->s[p->pos] != q) p->pos++;
        if (p->pos >= p->n) { free(aname); tm_node_free(node); return NULL; }
        char *aval = tm_decode_entities(p->s + vstart, p->pos - vstart);
        p->pos++;
        if (!aval || node->acount >= TM_MAX_ATTRS || !tm_attr_set(node, aname, aval)) {
            free(aname); free(aval); tm_node_free(node); return NULL;
        }
        free(aname);
        free(aval);
    }
    if (self_close) return node;

    for (;;) {
        if (!tm_skip_misc(p)) { tm_node_free(node); return NULL; }
        if (p->pos >= p->n) { tm_node_free(node); return NULL; }
        if (tm_starts(p, "<![CDATA[")) {
            p->pos += 9;
            const char *end = tm_find_lit(p->s + p->pos, p->n - p->pos, "]]>");
            if (!end) { tm_node_free(node); return NULL; }
            tm_append_text(node, p->s + p->pos, (size_t)(end - (p->s + p->pos)));
            p->pos = (size_t)(end - p->s) + 3;
            continue;
        }
        if (p->s[p->pos] == '<') {
            if (p->pos + 1 < p->n && p->s[p->pos + 1] == '/') {
                p->pos += 2;
                size_t cstart = p->pos;
                while (p->pos < p->n && tm_is_name_char((unsigned char)p->s[p->pos])) p->pos++;
                if (p->pos - cstart != strlen(node->name) ||
                    strncmp(p->s + cstart, node->name, p->pos - cstart) != 0) {
                    tm_node_free(node);
                    return NULL;
                }
                tm_skip_ws(p);
                if (p->pos >= p->n || p->s[p->pos] != '>') { tm_node_free(node); return NULL; }
                p->pos++;
                return node;
            }
            TMCamlNode *child = tm_parse_element(p, depth + 1);
            if (!child || !tm_node_add_child(node, child)) {
                tm_node_free(child);
                tm_node_free(node);
                return NULL;
            }
        } else {
            size_t tstart = p->pos;
            while (p->pos < p->n && p->s[p->pos] != '<') p->pos++;
            if (p->pos > tstart) {
                char *text = tm_decode_entities(p->s + tstart, p->pos - tstart);
                if (!text) { tm_node_free(node); return NULL; }
                tm_append_text(node, text, strlen(text));
                free(text);
            }
        }
    }
}

TMCamlDoc *TMCamlParse(const char *xml, size_t len) {
    if (!xml || len == 0 || len > TM_MAX_INPUT_BYTES) return NULL;
    TmParser p = { xml, len, 0, 0 };
    if (!tm_skip_misc(&p)) return NULL;
    TMCamlNode *root = tm_parse_element(&p, 0);
    if (!root) return NULL;
    if (!tm_skip_misc(&p)) { tm_node_free(root); return NULL; }
    if (p.pos != p.n) { tm_node_free(root); return NULL; }
    TMCamlDoc *doc = calloc(1, sizeof(*doc));
    if (!doc) { tm_node_free(root); return NULL; }
    doc->root = root;
    return doc;
}

void TMCamlFree(TMCamlDoc *doc) {
    if (!doc) return;
    tm_node_free(doc->root);
    free(doc);
}

/* ------------------------------------------------------------------ model */

static bool tm_is_layer_name(const char *name) {
    static const char *const kLayers[] = {
        "CALayer", "CATransformLayer", "CAGradientLayer", "CATextLayer",
        "CAShapeLayer", "CAReplicatorLayer", "CAEmitterLayer",
        "CAEAGLLayer", "CAMetalLayer"
    };
    for (size_t i = 0; i < sizeof(kLayers) / sizeof(kLayers[0]); i++) {
        if (!strcmp(name, kLayers[i])) return true;
    }
    return false;
}

typedef struct {
    TMCamlNode **v;
    int n;
    int cap;
} TmNodeVec;

static bool tm_vec_push(TmNodeVec *vec, TMCamlNode *n) {
    if (vec->n == vec->cap) {
        int cap = vec->cap ? vec->cap * 2 : 16;
        TMCamlNode **nv = realloc(vec->v, (size_t)cap * sizeof(*nv));
        if (!nv) return false;
        vec->v = nv;
        vec->cap = cap;
    }
    vec->v[vec->n++] = n;
    return true;
}

typedef struct {
    char **v;
    int n;
    int cap;
} TmStrVec;

static bool tm_strvec_contains(const TmStrVec *vec, const char *s) {
    for (int i = 0; i < vec->n; i++) {
        if (!strcmp(vec->v[i], s)) return true;
    }
    return false;
}

static bool tm_strvec_add(TmStrVec *vec, const char *s) {
    if (tm_strvec_contains(vec, s)) return true;
    if (vec->n == vec->cap) {
        int cap = vec->cap ? vec->cap * 2 : 16;
        char **nv = realloc(vec->v, (size_t)cap * sizeof(*nv));
        if (!nv) return false;
        vec->v = nv;
        vec->cap = cap;
    }
    char *copy = tm_strdup(s);
    if (!copy) return false;
    vec->v[vec->n++] = copy;
    return true;
}

static void tm_strvec_free(TmStrVec *vec) {
    for (int i = 0; i < vec->n; i++) free(vec->v[i]);
    free(vec->v);
    vec->v = NULL;
    vec->n = vec->cap = 0;
}

static void tm_collect_layers(TMCamlNode *n, TmNodeVec *out) {
    if (!n) return;
    if (tm_is_layer_name(n->name) && tm_attr(n, "id")) tm_vec_push(out, n);
    for (int i = 0; i < n->kcount; i++) tm_collect_layers(n->kids[i], out);
}

static void tm_parse_double_list(const char *s, double *out, int max, int *count) {
    *count = 0;
    if (!s) return;
    const char *p = s;
    while (*p && *count < max) {
        while (*p && isspace((unsigned char)*p)) p++;
        if (!*p) break;
        char *end = NULL;
        double v = strtod(p, &end);
        if (end == p) break;
        out[(*count)++] = v;
        p = end;
    }
}

static bool tm_valid_number_string(const char *s) {
    if (!s || !*s) return false;
    const char *p = s;
    while (*p) {
        while (*p && isspace((unsigned char)*p)) p++;
        if (!*p) break;
        char *end = NULL;
        double v = strtod(p, &end);
        if (end == p || !isfinite(v)) return false;
        p = end;
    }
    return true;
}

static TMCamlNode *tm_root_layer(TMCamlDoc *doc) {
    if (!doc || !doc->root) return NULL;
    return tm_find_child(doc->root, "CALayer");
}

static bool tm_file_regular(const char *path) {
    struct stat st;
    return path && stat(path, &st) == 0 && S_ISREG(st.st_mode);
}

static bool tm_safe_rel_path(const char *src) {
    if (!src || !*src) return false;
    if (src[0] == '/' || strstr(src, "..") || strchr(src, '\\')) return false;
    return true;
}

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
    TmNodeVec layers_vec;
    TmStrVec asset_srcs;
} TmAnalysis;

static void tm_analysis_walk(TmAnalysis *a, TMCamlNode *n, bool in_lock_state, const char *ca_dir) {
    if (!n) return;
    const char *nm = n->name;
    if (!strcmp(nm, "LKStateSetValue")) {
        a->state_setters++;
        if (in_lock_state) {
            const char *kp = tm_attr(n, "keyPath");
            if (kp && !strcmp(kp, "opacity")) {
                TMCamlNode *val = tm_find_child(n, "value");
                const char *vs = tm_attr(val, "value");
                if (vs) {
                    char *end = NULL;
                    double v = strtod(vs, &end);
                    if (end != vs && v < 0.5) { /* lock-state hidden marker */ }
                }
            }
        }
    } else if (tm_is_layer_name(nm)) {
        tm_vec_push(&a->layers_vec, n);
        const char *id = tm_attr(n, "id");
        const char *name = tm_attr(n, "name");
        if ((id && !strcmp(id, "floating")) || (name && !strcmp(name, "FLOATING"))) a->has_floating = true;
    } else if (!strcmp(nm, "CGImage")) {
        const char *src = tm_attr(n, "src");
        if (src && tm_strvec_add(&a->asset_srcs, src)) a->asset_refs++;
    } else if (!strcmp(nm, "style")) {
        a->style_blocks++;
    } else if (!strcmp(nm, "wallpaperPropertyGroups")) {
        a->prop_groups++;
    } else if (!strcmp(nm, "wallpaperParallaxGroups")) {
        a->parallax_groups++;
    } else if (!strcmp(nm, "modules")) {
        a->modules++;
    } else if (!strcmp(nm, "CABackdropLayer")) {
        a->backdrop_nodes++;
    } else if (!strcmp(nm, "CASDFLayer") || !strcmp(nm, "CASDFElementLayer")) {
        a->sdf_nodes++;
    } else if (!strcmp(nm, "CAFilter") && tm_attr(n, "filter") &&
               !strcmp(tm_attr(n, "filter"), "displacementMap")) {
        a->displacement_markers++;
    } else if (!strcmp(nm, "effect") && tm_attr(n, "type") &&
               !strcmp(tm_attr(n, "type"), "CASDFGlassDisplacementEffect")) {
        a->displacement_markers++;
    } else if (!strcmp(nm, "CIFilter") && tm_attr(n, "filter") &&
               !strcmp(tm_attr(n, "filter"), "CISepiaTone")) {
        TMCamlNode *ii = tm_find_child(n, "inputIntensity");
        const char *vs = tm_attr(ii, "value");
        if (vs) {
            char *end = NULL;
            double v = strtod(vs, &end);
            if (end != vs && (!isfinite(v) || v < 0.0 || v > 1.0)) a->sepia_out_of_range++;
        }
    } else if (!strcmp(nm, "animation") || !strcmp(nm, "p")) {
        a->animations++;
        if (!strcmp(nm, "p")) a->p_tags++;
        const char *kp = tm_attr(n, "keyPath");
        if (kp) {
            if (!strncmp(kp, "position.", 9)) a->displacement_animations++;
            if (!strcmp(kp, "contents")) a->content_animations++;
        }
    } else if (!strcmp(nm, "LKState")) {
        const char *sn = tm_attr(n, "name");
        if (sn) {
            if (!strcmp(sn, "Locked")) { a->has_locked = true; a->has_states = true; }
            else if (!strcmp(sn, "Unlock")) { a->has_unlock = true; a->has_states = true; }
            else if (!strcmp(sn, "Sleep")) { a->has_sleep = true; a->has_states = true; }
        }
    } else if (!strcmp(nm, "LKStateTransition")) {
        a->transitions++;
        a->has_transitions = true;
    }
    bool lock_ctx = !strcmp(nm, "LKState") && tm_attr(n, "name") &&
        (!strcmp(tm_attr(n, "name"), "Locked") || !strcmp(tm_attr(n, "name"), "Sleep"));
    for (int i = 0; i < n->kcount; i++) tm_analysis_walk(a, n->kids[i], lock_ctx || in_lock_state, ca_dir);
}

static void tm_analyze_internal(const TMCamlDoc *doc, const char *ca_dir, TMCamlStats *out, TmAnalysis *a) {
    memset(a, 0, sizeof(*a));
    if (doc && doc->root) {
        tm_analysis_walk(a, doc->root, false, ca_dir);
        TMCamlNode *rl = tm_root_layer((TMCamlDoc *)doc);
        if (rl) {
            double b[4];
            int c = 0;
            tm_parse_double_list(tm_attr(rl, "bounds"), b, 4, &c);
            if (c >= 4 && isfinite(b[2]) && isfinite(b[3])) {
                a->root_w = b[2];
                a->root_h = b[3];
            }
        }
        a->layers = a->layers_vec.n;
        for (int i = 0; i < a->asset_srcs.n; i++) {
            const char *src = a->asset_srcs.v[i];
            if (!tm_safe_rel_path(src)) { a->missing_assets++; continue; }
            if (ca_dir) {
                size_t need = strlen(ca_dir) + strlen(src) + 2;
                char *path = malloc(need);
                if (!path) { a->missing_assets++; continue; }
                snprintf(path, need, "%s/%s", ca_dir, src);
                if (!tm_file_regular(path)) a->missing_assets++;
                free(path);
            }
        }
    }
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->layers = a->layers;
    out->state_setters = a->state_setters;
    out->transitions = a->transitions;
    out->animations = a->animations;
    out->p_tags = a->p_tags;
    out->prop_groups = a->prop_groups;
    out->parallax_groups = a->parallax_groups;
    out->style_blocks = a->style_blocks;
    out->modules = a->modules;
    out->backdrop_nodes = a->backdrop_nodes;
    out->sdf_nodes = a->sdf_nodes;
    out->displacement_markers = a->displacement_markers;
    out->sepia_out_of_range = a->sepia_out_of_range;
    out->displacement_animations = a->displacement_animations;
    out->content_animations = a->content_animations;
    out->asset_refs = a->asset_refs;
    out->missing_assets = a->missing_assets;
    out->has_style = a->style_blocks > 0 || a->prop_groups > 0 || a->parallax_groups > 0;
    out->has_floating = a->has_floating;
    out->has_states = a->has_states;
    out->has_locked = a->has_locked;
    out->has_unlock = a->has_unlock;
    out->has_sleep = a->has_sleep;
    out->has_transitions = a->has_transitions;
    out->root_w = a->root_w;
    out->root_h = a->root_h;
    if (out->has_style) out->family = TMCamlFamilyParameterized;
    else if (out->backdrop_nodes || out->sdf_nodes || out->displacement_markers) out->family = TMCamlFamilyLiquidGlass;
    else if (out->layers > 0) out->family = TMCamlFamilyClassic;
    else if (out->has_states || out->animations > 0) out->family = TMCamlFamilyClassic;
    else out->family = TMCamlFamilyUnknown;
}

static void tm_analysis_free(TmAnalysis *a) {
    free(a->layers_vec.v);
    tm_strvec_free(&a->asset_srcs);
}

void TMCamlAnalyze(const TMCamlDoc *doc, const char *ca_dir, TMCamlStats *out) {
    TmAnalysis a;
    tm_analyze_internal(doc, ca_dir, out, &a);
    tm_analysis_free(&a);
}

const char *TMCamlFamilyName(TMCamlFamily family) {
    switch (family) {
        case TMCamlFamilyClassic: return "classic";
        case TMCamlFamilyParameterized: return "parameterized-ca";
        case TMCamlFamilyLiquidGlass: return "liquid-glass";
        default: return "unknown";
    }
}

/* ------------------------------------------------------------------ file io */

static char *tm_read_file(const char *path, size_t max_bytes, size_t *out_len) {
    if (!path) return NULL;
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode)) return NULL;
    if (st.st_size <= 0 || (unsigned long long)st.st_size > max_bytes) return NULL;
    size_t len = (size_t)st.st_size;
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    char *buf = malloc(len + 1);
    if (!buf) { fclose(f); return NULL; }
    size_t got = fread(buf, 1, len, f);
    fclose(f);
    if (got != len) { free(buf); return NULL; }
    buf[len] = '\0';
    if (out_len) *out_len = len;
    return buf;
}

/* ------------------------------------------------------------------ validation */

static bool tm_err(char *error, size_t n, const char *fmt, const char *a) {
    if (error && n) snprintf(error, n, fmt, a ? a : "?");
    return false;
}

static bool tm_validate_doc(const TMCamlDoc *doc, const char *ca_dir,
                            double expected_w, double expected_h,
                            bool require_states,
                            char *error, size_t error_size) {
    if (error && error_size) error[0] = '\0';
    if (!doc || !doc->root) return tm_err(error, error_size, "invalid CAML document%s", "");
    if (strcmp(doc->root->name, "caml") != 0) return tm_err(error, error_size, "root element is %s, expected caml", doc->root->name);
    TMCamlNode *rl = tm_root_layer((TMCamlDoc *)doc);
    if (!rl) return tm_err(error, error_size, "missing root CALayer%s", "");

    TmNodeVec layers = {0};
    tm_collect_layers(doc->root, &layers);
    TmStrVec ids = {0};
    for (int i = 0; i < layers.n; i++) {
        const char *id = tm_attr(layers.v[i], "id");
        if (id && *id) tm_strvec_add(&ids, id);
    }
    bool ok = true;
    const TMCamlNode **stack = malloc(1024 * sizeof(*stack));
    if (!stack) { free(layers.v); tm_strvec_free(&ids); return tm_err(error, error_size, "out of memory%s", ""); }
    int sn = 0, scap = 1024;
    stack[sn++] = doc->root;
    bool has_locked = false, has_unlock = false, has_sleep = false;
    bool has_trans = false;
    while (sn > 0 && ok) {
        const TMCamlNode *n = stack[--sn];
        const char *nm = n->name;
        if ((!strcmp(nm, "LKStateSetValue") || !strcmp(nm, "LKStateTransitionElement"))) {
            const char *tid = tm_attr(n, "targetId");
            if (!tid || !tm_strvec_contains(&ids, tid)) {
                ok = tm_err(error, error_size, "dangling state reference to layer %s", tid);
                break;
            }
        }
        if (!strcmp(nm, "LKState") && tm_attr(n, "name")) {
            const char *sn2 = tm_attr(n, "name");
            if (!strcmp(sn2, "Locked")) has_locked = true;
            else if (!strcmp(sn2, "Unlock")) has_unlock = true;
            else if (!strcmp(sn2, "Sleep")) has_sleep = true;
        }
        if (!strcmp(nm, "LKStateTransition")) has_trans = true;
        if (tm_is_layer_name(nm)) {
            const char *b = tm_attr(n, "bounds");
            const char *pos = tm_attr(n, "position");
            if (b && !tm_valid_number_string(b)) { ok = tm_err(error, error_size, "non-finite bounds on layer%s", ""); break; }
            if (pos && !tm_valid_number_string(pos)) { ok = tm_err(error, error_size, "non-finite position on layer%s", ""); break; }
            if (b) {
                double bv[4]; int bc = 0;
                tm_parse_double_list(b, bv, 4, &bc);
                if (bc < 4 || bv[2] < 0 || bv[3] < 0) { ok = tm_err(error, error_size, "invalid layer bounds%s", ""); break; }
            }
        }
        if (!strcmp(nm, "CGImage")) {
            const char *src = tm_attr(n, "src");
            if (!src || !tm_safe_rel_path(src)) { ok = tm_err(error, error_size, "unsafe CGImage src %s", src); break; }
            if (ca_dir) {
                size_t need = strlen(ca_dir) + strlen(src) + 2;
                char *path = malloc(need);
                if (!path) { ok = tm_err(error, error_size, "out of memory%s", ""); break; }
                snprintf(path, need, "%s/%s", ca_dir, src);
                if (!tm_file_regular(path)) {
                    ok = tm_err(error, error_size, "missing referenced asset %s", src);
                    free(path);
                    break;
                }
                free(path);
            }
        }
        for (int i = 0; i < n->kcount; i++) {
            if (sn == scap) {
                int ncap = scap * 2;
                const TMCamlNode **ns = realloc((void *)stack, (size_t)ncap * sizeof(*ns));
                if (!ns) { ok = tm_err(error, error_size, "out of memory%s", ""); break; }
                stack = ns; scap = ncap;
            }
            stack[sn++] = n->kids[i];
        }
    }
    free((void *)stack);
    if (ok && require_states) {
        if (!has_locked || !has_unlock || !has_sleep)
            ok = tm_err(error, error_size, "missing standard Locked/Unlock/Sleep state%s", "");
        else if (!has_trans)
            ok = tm_err(error, error_size, "missing stateTransitions%s", "");
    }
    if (ok) {
        double bv[4]; int bc = 0;
        tm_parse_double_list(tm_attr(rl, "bounds"), bv, 4, &bc);
        if (bc < 4 || !(bv[2] > 0) || !(bv[3] > 0)) ok = tm_err(error, error_size, "invalid root bounds%s", "");
        else if (expected_w > 0 && expected_h > 0 &&
                 (fabs(bv[2] - expected_w) > 0.51 || fabs(bv[3] - expected_h) > 0.51))
            ok = tm_err(error, error_size, "root bounds do not match target screen class%s", "");
    }
    free(layers.v);
    tm_strvec_free(&ids);
    return ok;
}

bool TMCamlValidateDoc(const TMCamlDoc *doc, const char *ca_dir,
                       double expected_w, double expected_h,
                       char *error, size_t error_size) {
    return tm_validate_doc(doc, ca_dir, expected_w, expected_h, true, error, error_size);
}

bool TMCamlValidateStructure(const TMCamlDoc *doc, const char *ca_dir,
                             double expected_w, double expected_h,
                             char *error, size_t error_size) {
    return tm_validate_doc(doc, ca_dir, expected_w, expected_h, false, error, error_size);
}

bool TMCamlValidatePath(const char *caml_path, const char *ca_dir,
                        double expected_w, double expected_h,
                        char *error, size_t error_size) {
    size_t len = 0;
    char *xml = tm_read_file(caml_path, TM_MAX_INPUT_BYTES, &len);
    if (!xml) return tm_err(error, error_size, "could not read %s", caml_path);
    TMCamlDoc *doc = TMCamlParse(xml, len);
    free(xml);
    if (!doc) return tm_err(error, error_size, "could not parse %s", caml_path);
    bool ok = TMCamlValidateDoc(doc, ca_dir, expected_w, expected_h, error, error_size);
    TMCamlFree(doc);
    return ok;
}

/* ------------------------------------------------------------------ recompose */

typedef struct {
    const char *node_name;
    char *vals[15];
} TmLayerSnap;

typedef struct {
    TmLayerSnap *v;
    int n;
    int cap;
} TmLayerVec;

static const char *const kTmLayerCoordKeys[15] = {
    "id", "bounds", "position", "zPosition", "transform",
    "anchorPoint", "geometryFlipped", "opacity", "hidden",
    "masksToBounds", "cornerRadius", "transform.rotation.x",
    "transform.rotation.y", "transform.rotation.z", "transform.scale"
};

static void tm_layer_snap_free(TmLayerSnap *s) {
    for (int i = 0; i < 15; i++) free(s->vals[i]);
    memset(s, 0, sizeof(*s));
}

static void tm_layer_vec_free(TmLayerVec *vec) {
    for (int i = 0; i < vec->n; i++) tm_layer_snap_free(&vec->v[i]);
    free(vec->v);
    vec->v = NULL;
    vec->n = vec->cap = 0;
}

static bool tm_layer_vec_push(TmLayerVec *vec, const TMCamlNode *n) {
    if (vec->n == vec->cap) {
        int cap = vec->cap ? vec->cap * 2 : 32;
        TmLayerSnap *nv = realloc(vec->v, (size_t)cap * sizeof(*nv));
        if (!nv) return false;
        vec->v = nv;
        vec->cap = cap;
    }
    TmLayerSnap *s = &vec->v[vec->n];
    memset(s, 0, sizeof(*s));
    s->node_name = n->name;
    for (int i = 0; i < 15; i++) {
        const char *v = tm_attr(n, kTmLayerCoordKeys[i]);
        if (v) {
            s->vals[i] = tm_strdup(v);
            if (!s->vals[i]) {
                tm_layer_snap_free(s);
                return false;
            }
        }
    }
    vec->n++;
    return true;
}

static bool tm_collect_layer_snaps(const TMCamlNode *n, TmLayerVec *out) {
    if (!n) return true;
    if (tm_is_layer_name(n->name)) {
        if (!tm_layer_vec_push(out, n)) return false;
    }
    for (int i = 0; i < n->kcount; i++) {
        if (!tm_collect_layer_snaps(n->kids[i], out)) return false;
    }
    return true;
}

static bool tm_layer_vecs_equal(const TmLayerVec *a, const TmLayerVec *b) {
    if (a->n != b->n) return false;
    for (int i = 0; i < a->n; i++) {
        if (strcmp(a->v[i].node_name, b->v[i].node_name) != 0) return false;
        for (int k = 0; k < 15; k++) {
            const char *x = a->v[i].vals[k];
            const char *y = b->v[i].vals[k];
            if (!x && !y) continue;
            if (!x || !y || strcmp(x, y) != 0) return false;
        }
    }
    return true;
}

static void tm_buf_escape(TmBuf *b, const char *s, bool attr) {
    if (!s) return;
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        switch (*p) {
            case '&': tm_buf_appendn(b, "&amp;", 5); break;
            case '<': tm_buf_appendn(b, "&lt;", 4); break;
            case '>': tm_buf_appendn(b, "&gt;", 4); break;
            case '"':
                if (attr) tm_buf_appendn(b, "&quot;", 6);
                else tm_buf_appendc(b, '"');
                break;
            case '\r': tm_buf_appendn(b, "&#13;", 5); break;
            case '\n':
                if (attr) tm_buf_appendn(b, "&#10;", 5);
                else tm_buf_appendc(b, '\n');
                break;
            case '\t':
                if (attr) tm_buf_appendn(b, "&#9;", 4);
                else tm_buf_appendc(b, '\t');
                break;
            default:
                if (*p < 0x20) {
                    char ref[8];
                    snprintf(ref, sizeof(ref), "&#%u;", (unsigned)*p);
                    tm_buf_appendn(b, ref, strlen(ref));
                } else {
                    tm_buf_appendc(b, (char)*p);
                }
                break;
        }
    }
}

static void tm_serialize_node(TmBuf *b, const TMCamlNode *n, int depth) {
    if (b->failed || !n) return;
    if (depth > TM_MAX_DEPTH) { b->failed = true; return; }
    for (int i = 0; i < depth; i++) tm_buf_appendn(b, "  ", 2);
    tm_buf_appendc(b, '<');
    tm_buf_appendn(b, n->name, strlen(n->name));
    for (int i = 0; i < n->acount; i++) {
        tm_buf_appendc(b, ' ');
        tm_buf_appendn(b, n->akeys[i], strlen(n->akeys[i]));
        tm_buf_appendn(b, "=\"", 2);
        tm_buf_escape(b, n->avals[i], true);
        tm_buf_appendc(b, '"');
    }
    bool has_text = n->text && n->text[0];
    if (n->kcount == 0 && !has_text) {
        tm_buf_appendn(b, "/>\n", 3);
        return;
    }
    tm_buf_appendc(b, '>');
    if (n->kcount == 0) {
        tm_buf_escape(b, n->text, false);
        tm_buf_appendn(b, "</", 2);
        tm_buf_appendn(b, n->name, strlen(n->name));
        tm_buf_appendn(b, ">\n", 2);
        return;
    }
    if (has_text) tm_buf_escape(b, n->text, false);
    tm_buf_appendc(b, '\n');
    for (int i = 0; i < n->kcount; i++) tm_serialize_node(b, n->kids[i], depth + 1);
    for (int i = 0; i < depth; i++) tm_buf_appendn(b, "  ", 2);
    tm_buf_appendn(b, "</", 2);
    tm_buf_appendn(b, n->name, strlen(n->name));
    tm_buf_appendn(b, ">\n", 2);
}

char *TMCamlRecomposeXML(const TMCamlDoc *doc, const char *ca_dir,
                         double expected_w, double expected_h,
                         size_t *out_len, int *layers_out,
                         char *error, size_t error_size) {
    if (error && error_size) error[0] = '\0';
    if (out_len) *out_len = 0;
    if (layers_out) *layers_out = 0;
    if (!doc || !doc->root) {
        tm_err(error, error_size, "invalid CAML document%s", "");
        return NULL;
    }

    TmLayerVec original = {0};
    if (!tm_collect_layer_snaps(doc->root, &original)) {
        tm_layer_vec_free(&original);
        tm_err(error, error_size, "could not extract CAML layers%s", "");
        return NULL;
    }
    if (original.n <= 0) {
        tm_layer_vec_free(&original);
        tm_err(error, error_size, "CAML document has no layers%s", "");
        return NULL;
    }

    TmBuf b = {0};
    tm_buf_appendn(&b, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n", 39);
    tm_serialize_node(&b, doc->root, 0);
    if (b.failed || !b.p) {
        free(b.p);
        tm_layer_vec_free(&original);
        tm_err(error, error_size, "out of memory while recomposing CAML%s", "");
        return NULL;
    }

    TMCamlDoc *rebuilt = TMCamlParse(b.p, b.len);
    if (!rebuilt) {
        free(b.p);
        tm_layer_vec_free(&original);
        tm_err(error, error_size, "recomposed CAML failed to parse%s", "");
        return NULL;
    }
    TmLayerVec recomposed = {0};
    bool collected = tm_collect_layer_snaps(rebuilt->root, &recomposed);
    bool equal = collected && tm_layer_vecs_equal(&original, &recomposed);
    tm_layer_vec_free(&recomposed);
    if (!equal) {
        TMCamlFree(rebuilt);
        free(b.p);
        tm_layer_vec_free(&original);
        tm_err(error, error_size, "recomposed CAML layers changed coordinates or geometry%s", "");
        return NULL;
    }
    if (!TMCamlValidateStructure(rebuilt, ca_dir, expected_w, expected_h, error, error_size)) {
        TMCamlFree(rebuilt);
        free(b.p);
        tm_layer_vec_free(&original);
        return NULL;
    }
    TMCamlFree(rebuilt);
    if (layers_out) *layers_out = original.n;
    if (out_len) *out_len = b.len;
    tm_layer_vec_free(&original);
    return b.p;
}
