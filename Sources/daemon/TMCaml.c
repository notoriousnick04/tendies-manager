/* Portable C11 CAML DOM, model, adapters and invariant validator.
 * Shared by tendiesd (iOS) and the host tendies-lab CLI. */
#include "TMCaml.h"

#include <ctype.h>
#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#define TM_MAX_INPUT_BYTES (32u * 1024u * 1024u)
#define TM_MAX_FLOATING_BYTES (8u * 1024u * 1024u)
#define TM_MAX_ASSET_BYTES (64u * 1024u * 1024u)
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

static void tm_buf_append(TmBuf *b, const char *s) {
    tm_buf_appendn(b, s, strlen(s));
}

static void tm_buf_appendc(TmBuf *b, char c) {
    tm_buf_appendn(b, &c, 1);
}

static void tm_buf_append_escaped(TmBuf *b, const char *s, bool attr) {
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        switch (*p) {
            case '&': tm_buf_append(b, "&amp;"); break;
            case '<': tm_buf_append(b, "&lt;"); break;
            case '>': tm_buf_append(b, "&gt;"); break;
            case '"': if (attr) tm_buf_append(b, "&quot;"); else tm_buf_appendc(b, '"'); break;
            default: tm_buf_appendc(b, (char)*p); break;
        }
    }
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

static void tm_remove_child_at(TMCamlNode *parent, int idx) {
    if (!parent || idx < 0 || idx >= parent->kcount) return;
    tm_node_free(parent->kids[idx]);
    memmove(&parent->kids[idx], &parent->kids[idx + 1],
            (size_t)(parent->kcount - idx - 1) * sizeof(*parent->kids));
    parent->kcount--;
}

static void tm_remove_named_children(TMCamlNode *parent, const char *name) {
    if (!parent) return;
    for (int i = parent->kcount - 1; i >= 0; i--) {
        if (!strcmp(parent->kids[i]->name, name)) tm_remove_child_at(parent, i);
    }
}

static bool tm_find_node(TMCamlNode *root, const TMCamlNode *target,
                         TMCamlNode **out_parent, int *out_index) {
    if (!root) return false;
    for (int i = 0; i < root->kcount; i++) {
        if (root->kids[i] == target) {
            if (out_parent) *out_parent = root;
            if (out_index) *out_index = i;
            return true;
        }
        if (tm_find_node(root->kids[i], target, out_parent, out_index)) return true;
    }
    return false;
}

static TMCamlNode *tm_detach(TMCamlNode *root, TMCamlNode *target) {
    TMCamlNode *parent = NULL;
    int idx = -1;
    if (!tm_find_node(root, target, &parent, &idx)) return NULL;
    memmove(&parent->kids[idx], &parent->kids[idx + 1],
            (size_t)(parent->kcount - idx - 1) * sizeof(*parent->kids));
    parent->kcount--;
    return target;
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

/* ------------------------------------------------------------------ serializer */

static void tm_serialize_into(const TMCamlNode *n, int depth, TmBuf *b) {
    for (int i = 0; i < depth; i++) tm_buf_append(b, "  ");
    tm_buf_appendc(b, '<');
    tm_buf_append(b, n->name);
    for (int i = 0; i < n->acount; i++) {
        tm_buf_appendc(b, ' ');
        tm_buf_append(b, n->akeys[i]);
        tm_buf_append(b, "=\"");
        tm_buf_append_escaped(b, n->avals[i], true);
        tm_buf_appendc(b, '"');
    }
    bool has_text = n->text && n->text[0];
    if (n->kcount == 0 && !has_text) {
        tm_buf_append(b, "/>");
        return;
    }
    tm_buf_appendc(b, '>');
    if (n->kcount == 0) {
        tm_buf_append_escaped(b, n->text, false);
        tm_buf_append(b, "</");
        tm_buf_append(b, n->name);
        tm_buf_appendc(b, '>');
        return;
    }
    tm_buf_appendc(b, '\n');
    for (int i = 0; i < n->kcount; i++) {
        tm_serialize_into(n->kids[i], depth + 1, b);
        if (i + 1 < n->kcount) tm_buf_appendc(b, '\n');
    }
    tm_buf_appendc(b, '\n');
    for (int i = 0; i < depth; i++) tm_buf_append(b, "  ");
    tm_buf_append(b, "</");
    tm_buf_append(b, n->name);
    tm_buf_appendc(b, '>');
}

char *TMCamlSerialize(const TMCamlDoc *doc, size_t *out_len) {
    if (!doc || !doc->root) return NULL;
    TmBuf b = {0};
    tm_buf_append(&b, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    tm_serialize_into(doc->root, 0, &b);
    tm_buf_appendc(&b, '\n');
    if (b.failed) { free(b.p); return NULL; }
    if (out_len) *out_len = b.len;
    return b.p;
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

typedef struct {
    char *name;
    char *id;
    bool duplicate;
} TmNameID;

typedef struct {
    TmNameID *v;
    int n;
    int cap;
} TmNameMap;

static void tm_namemap_add(TmNameMap *map, const char *name, const char *id) {
    for (int i = 0; i < map->n; i++) {
        if (!strcmp(map->v[i].name, name)) {
            if (strcmp(map->v[i].id, id) != 0) map->v[i].duplicate = true;
            return;
        }
    }
    if (map->n == map->cap) {
        int cap = map->cap ? map->cap * 2 : 16;
        TmNameID *nv = realloc(map->v, (size_t)cap * sizeof(*nv));
        if (!nv) return;
        map->v = nv;
        map->cap = cap;
    }
    map->v[map->n].name = tm_strdup(name);
    map->v[map->n].id = tm_strdup(id);
    map->v[map->n].duplicate = false;
    if (map->v[map->n].name && map->v[map->n].id) map->n++;
    else { free(map->v[map->n].name); free(map->v[map->n].id); }
}

static const char *tm_namemap_lookup(const TmNameMap *map, const char *name) {
    for (int i = 0; i < map->n; i++) {
        if (!map->v[i].duplicate && !strcmp(map->v[i].name, name)) return map->v[i].id;
    }
    return NULL;
}

static void tm_namemap_free(TmNameMap *map) {
    for (int i = 0; i < map->n; i++) { free(map->v[i].name); free(map->v[i].id); }
    free(map->v);
    map->v = NULL;
    map->n = map->cap = 0;
}

static bool tm_is_floating_root(const TMCamlNode *n) {
    if (!n || !tm_is_layer_name(n->name)) return false;
    const char *id = tm_attr(n, "id");
    const char *name = tm_attr(n, "name");
    return (id && !strcmp(id, "floating")) || (name && !strcmp(name, "FLOATING"));
}

static TMCamlNode *tm_find_floating_node(TMCamlNode *n) {
    if (!n) return NULL;
    if (tm_is_floating_root(n)) return n;
    for (int i = 0; i < n->kcount; i++) {
        TMCamlNode *r = tm_find_floating_node(n->kids[i]);
        if (r) return r;
    }
    return NULL;
}

static void tm_collect_namemap(TMCamlNode *n, TmNameMap *map, bool skip_floating) {
    if (!n) return;
    if (skip_floating && tm_is_floating_root(n)) return;
    if (tm_is_layer_name(n->name)) {
        const char *id = tm_attr(n, "id");
        const char *name = tm_attr(n, "name");
        if (id && name) tm_namemap_add(map, name, id);
    }
    for (int i = 0; i < n->kcount; i++) tm_collect_namemap(n->kids[i], map, skip_floating);
}

static void tm_collect_floating_namemap(TMCamlNode *n, TmNameMap *map) {
    if (!n) return;
    if (tm_is_layer_name(n->name)) {
        const char *id = tm_attr(n, "id");
        const char *name = tm_attr(n, "name");
        if (id && name) tm_namemap_add(map, name, id);
    }
    for (int i = 0; i < n->kcount; i++) tm_collect_floating_namemap(n->kids[i], map);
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

static bool tm_dir_exists(const char *path) {
    struct stat st;
    return path && stat(path, &st) == 0 && S_ISDIR(st.st_mode);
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
    TmStrVec layer_ids;
    TmStrVec asset_srcs;
    TmNameMap name_map;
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
    } else if (!strcmp(nm, "CALayer") || tm_is_layer_name(nm)) {
        tm_vec_push(&a->layers_vec, n);
        const char *id = tm_attr(n, "id");
        if (id) tm_strvec_add(&a->layer_ids, id);
        const char *name = tm_attr(n, "name");
        if (id && name) tm_namemap_add(&a->name_map, name, id);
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
    tm_strvec_free(&a->layer_ids);
    tm_strvec_free(&a->asset_srcs);
    tm_namemap_free(&a->name_map);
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

static bool tm_mkdir_parents(const char *file_path) {
    if (!file_path) return false;
    char *copy = tm_strdup(file_path);
    if (!copy) return false;
    char *slash = strrchr(copy, '/');
    if (!slash) { free(copy); return true; }
    *slash = '\0';
    for (char *p = copy + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            if (!tm_dir_exists(copy)) { if (mkdir(copy, 0755) != 0 && errno != EEXIST) { free(copy); return false; } }
            *p = '/';
        }
    }
    if (!tm_dir_exists(copy) && mkdir(copy, 0755) != 0 && errno != EEXIST) { free(copy); return false; }
    free(copy);
    return true;
}

static bool tm_write_file_atomic(const char *path, const char *data, size_t len) {
    if (!path || !data) return false;
    if (!tm_mkdir_parents(path)) return false;
    struct stat old;
    mode_t mode = 0644;
    bool have_old = stat(path, &old) == 0;
    if (have_old) mode = old.st_mode & 07777;
    size_t tlen = strlen(path) + 32;
    char *tmp = malloc(tlen);
    if (!tmp) return false;
    snprintf(tmp, tlen, "%s.tmcaml.tmp", path);
    FILE *f = fopen(tmp, "wb");
    if (!f) { free(tmp); return false; }
    size_t wrote = fwrite(data, 1, len, f);
    int cerr = fclose(f);
    if (wrote != len || cerr != 0) { remove(tmp); free(tmp); return false; }
    chmod(tmp, mode);
    if (have_old && chown(tmp, old.st_uid, old.st_gid) != 0) { /* best effort */ }
    if (rename(tmp, path) != 0) { remove(tmp); free(tmp); return false; }
    free(tmp);
    return true;
}

static bool tm_copy_file(const char *src, const char *dst) {
    if (!tm_file_regular(src)) return false;
    if (!tm_mkdir_parents(dst)) return false;
    struct stat st;
    if (stat(src, &st) != 0) return false;
    if (st.st_size <= 0 || (unsigned long long)st.st_size > TM_MAX_ASSET_BYTES) return false;
    FILE *in = fopen(src, "rb");
    if (!in) return false;
    FILE *out = fopen(dst, "wb");
    if (!out) { fclose(in); return false; }
    char buf[65536];
    bool ok = true;
    for (;;) {
        size_t n = fread(buf, 1, sizeof(buf), in);
        if (n > 0 && fwrite(buf, 1, n, out) != n) { ok = false; break; }
        if (n < sizeof(buf)) { if (ferror(in)) ok = false; break; }
    }
    if (fclose(out) != 0) ok = false;
    fclose(in);
    if (!ok) remove(dst);
    else {
        chmod(dst, st.st_mode & 07777);
        if (chown(dst, st.st_uid, st.st_gid) != 0) { /* best effort */ }
    }
    return ok;
}

static bool tm_copy_referenced_assets(const TMCamlNode *subtree, const char *src_dir,
                                      const char *dst_dir) {
    TmStrVec srcs = {0};
    bool ok = true;
    /* iterative stack to stay clear of deep recursion on large layers */
    const TMCamlNode **stack = NULL;
    int sn = 0, scap = 0;
    if (subtree) {
        stack = malloc(1024 * sizeof(*stack));
        if (!stack) return false;
        scap = 1024;
        stack[sn++] = subtree;
        while (sn > 0 && ok) {
            const TMCamlNode *n = stack[--sn];
            if (!strcmp(n->name, "CGImage")) {
                const char *src = tm_attr(n, "src");
                if (src && tm_safe_rel_path(src) && tm_strvec_add(&srcs, src)) {
                    size_t sl = strlen(src_dir) + strlen(src) + 2;
                    size_t dl = strlen(dst_dir) + strlen(src) + 2;
                    char *sp = malloc(sl), *dp = malloc(dl);
                    if (!sp || !dp) { free(sp); free(dp); ok = false; break; }
                    snprintf(sp, sl, "%s/%s", src_dir, src);
                    snprintf(dp, dl, "%s/%s", dst_dir, src);
                    if (!tm_file_regular(dp)) {
                        if (!tm_file_regular(sp) || !tm_copy_file(sp, dp)) ok = false;
                    }
                    free(sp);
                    free(dp);
                }
            }
            for (int i = 0; i < n->kcount; i++) {
                if (sn == scap) {
                    int ncap = scap * 2;
                    const TMCamlNode **ns = realloc((void *)stack, (size_t)ncap * sizeof(*ns));
                    if (!ns) { ok = false; break; }
                    stack = ns;
                    scap = ncap;
                }
                stack[sn++] = n->kids[i];
            }
        }
    }
    free((void *)stack);
    tm_strvec_free(&srcs);
    return ok;
}

static char *tm_dirname(const char *path) {
    const char *slash = strrchr(path, '/');
    if (!slash) return tm_strdup(".");
    if (slash == path) return tm_strdup("/");
    return tm_strndup(path, (size_t)(slash - path));
}

/* ------------------------------------------------------------------ adapters */

static void tm_remove_node_keep_ref(TMCamlNode *root, TMCamlNode *target);

static void tm_strip_glass_walk(TMCamlNode *n, TmStrVec *removed_ids, bool *changed) {
    if (!n) return;
    if (!strcmp(n->name, "CABackdropLayer") || !strcmp(n->name, "CASDFLayer") ||
        !strcmp(n->name, "CASDFElementLayer")) {
        /* collect ids in this subtree before the caller removes n */
    }
    for (int i = n->kcount - 1; i >= 0; i--) {
        TMCamlNode *c = n->kids[i];
        bool drop = !strcmp(c->name, "CABackdropLayer") || !strcmp(c->name, "CASDFLayer") ||
                    !strcmp(c->name, "CASDFElementLayer") ||
                    (!strcmp(c->name, "CAFilter") && tm_attr(c, "filter") &&
                     !strcmp(tm_attr(c, "filter"), "displacementMap")) ||
                    (!strcmp(c->name, "effect") && tm_attr(c, "type") &&
                     !strcmp(tm_attr(c, "type"), "CASDFGlassDisplacementEffect"));
        if (drop) {
            /* collect layer ids in subtree for state cleanup */
            TmNodeVec layers = {0};
            tm_collect_layers(c, &layers);
            for (int j = 0; j < layers.n; j++) {
                const char *id = tm_attr(layers.v[j], "id");
                if (id) tm_strvec_add(removed_ids, id);
            }
            if (!strcmp(c->name, "CASDFElementLayer")) {
                const char *id = tm_attr(c, "id");
                if (id) tm_strvec_add(removed_ids, id);
            }
            free(layers.v);
            tm_remove_child_at(n, i);
            *changed = true;
        } else {
            tm_strip_glass_walk(c, removed_ids, changed);
        }
    }
}

static void tm_prune_dangling_refs(TMCamlNode *n, const TmStrVec *valid_ids, bool *changed) {
    if (!n) return;
    for (int i = n->kcount - 1; i >= 0; i--) {
        TMCamlNode *c = n->kids[i];
        bool is_ref = !strcmp(c->name, "LKStateSetValue") || !strcmp(c->name, "LKStateTransitionElement");
        const char *tid = tm_attr(c, "targetId");
        if (is_ref && tid && !tm_strvec_contains(valid_ids, tid)) {
            tm_remove_child_at(n, i);
            *changed = true;
            continue;
        }
        tm_prune_dangling_refs(c, valid_ids, changed);
    }
}

static bool tm_strip_modules(TMCamlNode *n) {
    bool changed = false;
    if (!n) return false;
    TMCamlNode *mod = tm_find_child(n, "modules");
    if (mod) { tm_remove_node_keep_ref(n, mod); changed = true; }
    for (int i = 0; i < n->kcount; i++) {
        if (tm_strip_modules(n->kids[i])) changed = true;
    }
    return changed;
}

bool TMCamlStripLiquidGlass(TMCamlDoc *doc) {
    if (!doc || !doc->root) return false;
    bool changed = false;
    TmStrVec removed = {0};
    tm_strip_glass_walk(doc->root, &removed, &changed);
    tm_strvec_free(&removed);
    TmNodeVec layers = {0};
    tm_collect_layers(doc->root, &layers);
    TmStrVec valid = {0};
    for (int i = 0; i < layers.n; i++) {
        const char *id = tm_attr(layers.v[i], "id");
        if (id) tm_strvec_add(&valid, id);
    }
    free(layers.v);
    tm_prune_dangling_refs(doc->root, &valid, &changed);
    tm_strvec_free(&valid);
    if (tm_strip_modules(doc->root)) changed = true;
    return changed;
}

static void tm_rename_p_walk(TMCamlNode *n, bool *changed) {
    if (!n) return;
    if (!strcmp(n->name, "p")) {
        free(n->name);
        n->name = tm_strdup("animation");
        *changed = true;
    }
    for (int i = 0; i < n->kcount; i++) tm_rename_p_walk(n->kids[i], changed);
}

bool TMCamlRenamePTags(TMCamlDoc *doc) {
    if (!doc || !doc->root) return false;
    bool changed = false;
    tm_rename_p_walk(doc->root, &changed);
    return changed;
}

static void tm_clamp_sepia_walk(TMCamlNode *n, bool *changed) {
    if (!n) return;
    if (!strcmp(n->name, "CIFilter") && tm_attr(n, "filter") &&
        !strcmp(tm_attr(n, "filter"), "CISepiaTone")) {
        TMCamlNode *ii = tm_find_child(n, "inputIntensity");
        const char *vs = tm_attr(ii, "value");
        if (vs) {
            char *end = NULL;
            double v = strtod(vs, &end);
            if (end != vs && isfinite(v) && (v < 0.0 || v > 1.0)) {
                double c = v < 0.0 ? 0.0 : 1.0;
                char buf[32];
                if (c == 0.0) snprintf(buf, sizeof(buf), "0");
                else snprintf(buf, sizeof(buf), "1");
                if (tm_attr_set(ii, "value", buf)) *changed = true;
            }
        }
    }
    for (int i = 0; i < n->kcount; i++) tm_clamp_sepia_walk(n->kids[i], changed);
}

bool TMCamlClampSepia(TMCamlDoc *doc) {
    if (!doc || !doc->root) return false;
    bool changed = false;
    tm_clamp_sepia_walk(doc->root, &changed);
    return changed;
}

static void tm_strip_displacement_walk(TMCamlNode *n, bool *changed) {
    if (!n) return;
    for (int i = n->kcount - 1; i >= 0; i--) {
        TMCamlNode *c = n->kids[i];
        if (!strcmp(c->name, "animations")) {
            for (int j = c->kcount - 1; j >= 0; j--) {
                TMCamlNode *a = c->kids[j];
                if (strcmp(a->name, "animation") && strcmp(a->name, "p")) continue;
                const char *kp = tm_attr(a, "keyPath");
                /* Only displacement keyframes are stripped; contents/opacity
                 * animations (Caesar webp loop, Checkr1n springs) stay. */
                if (kp && !strncmp(kp, "position.", 9)) {
                    tm_remove_child_at(c, j);
                    *changed = true;
                }
            }
            if (c->kcount == 0) {
                tm_remove_child_at(n, i);
                *changed = true;
            }
            continue;
        }
        tm_strip_displacement_walk(c, changed);
    }
}

bool TMCamlStripDisplacementAnimations(TMCamlDoc *doc) {
    if (!doc || !doc->root) return false;
    bool changed = false;
    tm_strip_displacement_walk(doc->root, &changed);
    return changed;
}

/* ---- standard states/transitions ---- */

static TMCamlNode *tm_new_el(const char *name) {
    return tm_node_new(name);
}

static TMCamlNode *tm_new_empty_elements(void) {
    return tm_node_new("elements");
}

static TMCamlNode *tm_build_standard_states(void) {
    TMCamlNode *states = tm_new_el("states");
    if (!states) return NULL;
    const char *names[3] = { "Locked", "Unlock", "Sleep" };
    for (int i = 0; i < 3; i++) {
        TMCamlNode *st = tm_new_el("LKState");
        tm_attr_set(st, "name", names[i]);
        tm_node_add_child(st, tm_new_empty_elements());
        tm_node_add_child(states, st);
    }
    return states;
}

static TMCamlNode *tm_build_standard_transitions(void) {
    TMCamlNode *trans = tm_new_el("stateTransitions");
    if (!trans) return NULL;
    const char *froms[6] = { "*", "Unlock", "*", "Locked", "*", "Sleep" };
    const char *tos[6] = { "Unlock", "*", "Locked", "*", "Sleep", "*" };
    for (int i = 0; i < 6; i++) {
        TMCamlNode *t = tm_new_el("LKStateTransition");
        tm_attr_set(t, "fromState", froms[i]);
        tm_attr_set(t, "toState", tos[i]);
        tm_node_add_child(t, tm_new_empty_elements());
        tm_node_add_child(trans, t);
    }
    return trans;
}

static TMCamlNode *tm_build_setter(const char *id, const char *key_path, double value) {
    TMCamlNode *sv = tm_new_el("LKStateSetValue");
    if (!sv) return NULL;
    tm_attr_set(sv, "targetId", id);
    tm_attr_set(sv, "keyPath", key_path);
    TMCamlNode *val = tm_new_el("value");
    tm_attr_set(val, "type", "real");
    char buf[48];
    snprintf(buf, sizeof(buf), "%.6f", value);
    size_t l = strlen(buf);
    while (l > 1 && buf[l - 1] == '0') buf[--l] = '\0';
    if (l > 1 && buf[l - 1] == '.') buf[--l] = '\0';
    if (!buf[0] || !strcmp(buf, "-0")) strcpy(buf, "0");
    tm_attr_set(val, "value", buf);
    tm_node_add_child(sv, val);
    return sv;
}

bool TMCamlEnsureStandardStates(TMCamlDoc *doc) {
    if (!doc || !doc->root) return false;
    TMCamlNode *rl = tm_root_layer(doc);
    if (!rl) return false;
    bool changed = false;
    TMCamlNode *states = tm_find_child(rl, "states");
    if (!states) {
        states = tm_build_standard_states();
        if (!states) return false;
        tm_node_add_child(rl, states);
        changed = true;
    } else {
        const char *names[3] = { "Locked", "Unlock", "Sleep" };
        for (int i = 0; i < 3; i++) {
            bool found = false;
            for (int j = 0; j < states->kcount; j++) {
                if (!strcmp(states->kids[j]->name, "LKState") && tm_attr(states->kids[j], "name") &&
                    !strcmp(tm_attr(states->kids[j], "name"), names[i])) { found = true; break; }
            }
            if (!found) {
                TMCamlNode *st = tm_new_el("LKState");
                tm_attr_set(st, "name", names[i]);
                tm_node_add_child(st, tm_new_empty_elements());
                tm_node_add_child(states, st);
                changed = true;
            }
        }
    }
    if (!tm_find_child(rl, "stateTransitions")) {
        TMCamlNode *t = tm_build_standard_transitions();
        if (!t) return false;
        tm_node_add_child(rl, t);
        changed = true;
    }
    return changed;
}

/* ---- style records ---- */

typedef struct {
    char *id;
    char *keyPath;
    bool has[3];
    double val[3];
} TmPropRec;

typedef struct {
    char *id;
    char *keyPath;
    double mid;
} TmParRec;

typedef struct {
    TmPropRec *v;
    int n;
    int cap;
} TmPropVec;

typedef struct {
    TmParRec *v;
    int n;
    int cap;
} TmParVec;

static void tm_propvec_free(TmPropVec *v) {
    for (int i = 0; i < v->n; i++) { free(v->v[i].id); free(v->v[i].keyPath); }
    free(v->v);
    v->v = NULL;
    v->n = v->cap = 0;
}

static void tm_parvec_free(TmParVec *v) {
    for (int i = 0; i < v->n; i++) { free(v->v[i].id); free(v->v[i].keyPath); }
    free(v->v);
    v->v = NULL;
    v->n = v->cap = 0;
}

static bool tm_propvec_add(TmPropVec *vec, const char *id, const char *kp) {
    if (vec->n == vec->cap) {
        int cap = vec->cap ? vec->cap * 2 : 16;
        TmPropRec *nv = realloc(vec->v, (size_t)cap * sizeof(*nv));
        if (!nv) return false;
        vec->v = nv;
        vec->cap = cap;
    }
    TmPropRec *r = &vec->v[vec->n];
    memset(r, 0, sizeof(*r));
    r->id = tm_strdup(id);
    r->keyPath = tm_strdup(kp);
    if (!r->id || !r->keyPath) { free(r->id); free(r->keyPath); return false; }
    vec->n++;
    return true;
}

static bool tm_parvec_add(TmParVec *vec, const char *id, const char *kp, double mid) {
    if (vec->n == vec->cap) {
        int cap = vec->cap ? vec->cap * 2 : 16;
        TmParRec *nv = realloc(vec->v, (size_t)cap * sizeof(*nv));
        if (!nv) return false;
        vec->v = nv;
        vec->cap = cap;
    }
    TmParRec *r = &vec->v[vec->n];
    r->id = tm_strdup(id);
    r->keyPath = tm_strdup(kp);
    r->mid = mid;
    if (!r->id || !r->keyPath) { free(r->id); free(r->keyPath); return false; }
    vec->n++;
    return true;
}

static void tm_parse_style(const TMCamlNode *root, const TmNameMap *names,
                           const TmNameMap *float_names,
                           TmPropVec *props, TmParVec *pars) {
    if (!root) return;
    /* find style descendants (iterative) */
    const TMCamlNode **stack = NULL;
    int sn = 0, scap = 0;
    stack = malloc(256 * sizeof(*stack));
    if (!stack) return;
    scap = 256;
    stack[sn++] = root;
    while (sn > 0) {
        const TMCamlNode *n = stack[--sn];
        if (!strcmp(n->name, "style")) {
            for (int si = 0; si < n->kcount; si++) {
                const TMCamlNode *sec = n->kids[si];
                bool is_prop = !strcmp(sec->name, "wallpaperPropertyGroups");
                bool is_par = !strcmp(sec->name, "wallpaperParallaxGroups");
                if (!is_prop && !is_par) continue;
                for (int di = 0; di < sec->kcount; di++) {
                    const TMCamlNode *dict = sec->kids[di];
                    if (strcmp(dict->name, "NSDictionary")) continue;
                    const char *layerName = NULL, *keyPath = NULL, *vlock = NULL, *vhome = NULL, *vsleep = NULL;
                    const char *minS = NULL, *maxS = NULL, *view = NULL;
                    for (int fi = 0; fi < dict->kcount; fi++) {
                        const TMCamlNode *f = dict->kids[fi];
                        const char *val = tm_attr(f, "value");
                        if (!val) continue;
                        if (!strcmp(f->name, "layerName")) layerName = val;
                        else if (!strcmp(f->name, "keyPath")) keyPath = val;
                        else if (!strcmp(f->name, "v_lock")) vlock = val;
                        else if (!strcmp(f->name, "v_home")) vhome = val;
                        else if (!strcmp(f->name, "v_sleep")) vsleep = val;
                        else if (!strcmp(f->name, "mapMinTo")) minS = val;
                        else if (!strcmp(f->name, "mapMaxTo")) maxS = val;
                        else if (!strcmp(f->name, "view")) view = val;
                    }
                    if (!layerName || !keyPath) continue;
                    const TmNameMap *map = names;
                    if (view && !strcmp(view, "Floating") && float_names) map = float_names;
                    const char *id = tm_namemap_lookup(map, layerName);
                    if (!id) continue;
                    if (is_prop) {
                        const char *raws[3] = { vlock, vhome, vsleep };
                        bool any = false;
                        double vals[3] = {0, 0, 0};
                        bool has[3] = {false, false, false};
                        for (int k = 0; k < 3; k++) {
                            if (!raws[k] || !*raws[k]) continue;
                            char *end = NULL;
                            double v = strtod(raws[k], &end);
                            if (end != raws[k] && isfinite(v)) { vals[k] = v; has[k] = true; any = true; }
                        }
                        if (any && tm_propvec_add(props, id, keyPath)) {
                            TmPropRec *r = &props->v[props->n - 1];
                            for (int k = 0; k < 3; k++) { r->has[k] = has[k]; r->val[k] = vals[k]; }
                        }
                    } else {
                        if (!minS || !maxS) continue;
                        char *e1 = NULL, *e2 = NULL;
                        double lo = strtod(minS, &e1), hi = strtod(maxS, &e2);
                        if (e1 == minS || e2 == maxS || !isfinite(lo) || !isfinite(hi)) continue;
                        tm_parvec_add(pars, id, keyPath, (lo + hi) / 2.0);
                    }
                }
            }
        }
        for (int i = 0; i < n->kcount; i++) {
            if (sn == scap) {
                int ncap = scap * 2;
                const TMCamlNode **ns = realloc((void *)stack, (size_t)ncap * sizeof(*ns));
                if (!ns) break;
                stack = ns;
                scap = ncap;
            }
            stack[sn++] = n->kids[i];
        }
    }
    free((void *)stack);
}

static TMCamlNode *tm_build_generated_states(const TmPropVec *props, const TmParVec *pars,
                                             const TmStrVec *plane_ids) {
    TMCamlNode *states = tm_new_el("states");
    if (!states) return NULL;
    const char *state_names[3] = { "Locked", "Unlock", "Sleep" };
    for (int s = 0; s < 3; s++) {
        TMCamlNode *st = tm_new_el("LKState");
        tm_attr_set(st, "name", state_names[s]);
        TMCamlNode *elems = tm_new_el("elements");
        /* emitted pairs tracked as index into props/pars via key strings */
        TmStrVec emitted = {0};
        for (int i = 0; i < props->n; i++) {
            const TmPropRec *r = &props->v[i];
            if (!tm_strvec_contains(plane_ids, r->id)) continue;
            size_t kl = strlen(r->id) + strlen(r->keyPath) + 2;
            char *key = malloc(kl);
            if (!key) continue;
            snprintf(key, kl, "%s\t%s", r->id, r->keyPath);
            if (tm_strvec_contains(&emitted, key)) { free(key); continue; }
            bool have = false;
            double value = 0;
            /* Parallax midpoint overrides property state values when both
             * target the same layer+keyPath (verified against 1.4.22 output). */
            for (int p = 0; p < pars->n; p++) {
                if (!strcmp(pars->v[p].id, r->id) && !strcmp(pars->v[p].keyPath, r->keyPath)) {
                    value = pars->v[p].mid;
                    have = true;
                    break;
                }
            }
            if (!have && r->has[s]) { value = r->val[s]; have = true; }
            if (!have) { free(key); continue; }
            tm_strvec_add(&emitted, key);
            free(key);
            TMCamlNode *setter = tm_build_setter(r->id, r->keyPath, value);
            if (setter) tm_node_add_child(elems, setter);
        }
        for (int p = 0; p < pars->n; p++) {
            const TmParRec *r = &pars->v[p];
            if (!tm_strvec_contains(plane_ids, r->id)) continue;
            size_t kl = strlen(r->id) + strlen(r->keyPath) + 2;
            char *key = malloc(kl);
            if (!key) continue;
            snprintf(key, kl, "%s\t%s", r->id, r->keyPath);
            if (tm_strvec_contains(&emitted, key)) { free(key); continue; }
            tm_strvec_add(&emitted, key);
            free(key);
            TMCamlNode *setter = tm_build_setter(r->id, r->keyPath, r->mid);
            if (setter) tm_node_add_child(elems, setter);
        }
        tm_strvec_free(&emitted);
        tm_node_add_child(st, elems);
        tm_node_add_child(states, st);
    }
    return states;
}

/* Removes a child from n; frees it. Safe for self. */
static void tm_remove_node_keep_ref(TMCamlNode *root, TMCamlNode *target) {
    TMCamlNode *parent = NULL;
    int idx = -1;
    if (!tm_find_node(root, target, &parent, &idx)) return;
    tm_remove_child_at(parent, idx);
}

/* ------------------------------------------------------------------ validation */

static bool tm_err(char *error, size_t n, const char *fmt, const char *a) {
    if (error && n) snprintf(error, n, fmt, a ? a : "?");
    return false;
}

bool TMCamlValidateDoc(const TMCamlDoc *doc, const char *ca_dir,
                       double expected_w, double expected_h,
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
    TmNodeVec nodes = {0};
    /* iterative traversal for validation */
    const TMCamlNode **stack = malloc(1024 * sizeof(*stack));
    if (!stack) { free(layers.v); tm_strvec_free(&ids); return tm_err(error, error_size, "out of memory%s", ""); }
    int sn = 0, scap = 1024;
    stack[sn++] = doc->root;
    bool has_locked = false, has_unlock = false, has_sleep = false;
    bool has_trans = false;
    (void)nodes;
    while (sn > 0 && ok) {
        const TMCamlNode *n = stack[--sn];
        const char *nm = n->name;
        if (!strcmp(nm, "style") || !strcmp(nm, "wallpaperPropertyGroups") ||
            !strcmp(nm, "wallpaperParallaxGroups") || !strcmp(nm, "modules") ||
            !strcmp(nm, "CABackdropLayer") || !strcmp(nm, "CASDFLayer") ||
            !strcmp(nm, "CASDFElementLayer")) {
            ok = tm_err(error, error_size, "unconverted iOS 26 node remains: %s", nm);
            break;
        }
        if (!strcmp(nm, "CAFilter") && tm_attr(n, "filter") && !strcmp(tm_attr(n, "filter"), "displacementMap")) {
            ok = tm_err(error, error_size, "unconverted displacement filter remains%s", "");
            break;
        }
        if (!strcmp(nm, "effect") && tm_attr(n, "type") && !strcmp(tm_attr(n, "type"), "CASDFGlassDisplacementEffect")) {
            ok = tm_err(error, error_size, "unconverted glass effect remains%s", "");
            break;
        }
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
    if (ok) {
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

/* ------------------------------------------------------------------ result helpers */

static void tm_result_init(TMCamlResult *r) {
    if (!r) return;
    memset(r, 0, sizeof(*r));
}

static void tm_result_step(TMCamlResult *r, const char *name, bool changed) {
    if (!r || !changed) return;
    if (r->step_count < (int)(sizeof(r->steps) / sizeof(r->steps[0]))) {
        snprintf(r->steps[r->step_count].name, sizeof(r->steps[r->step_count].name), "%s", name);
        r->steps[r->step_count].changed = true;
        r->step_count++;
    }
}

static void tm_result_fail(TMCamlResult *r, const char *msg, const char *arg) {
    if (!r) return;
    r->ok = false;
    snprintf(r->error, sizeof(r->error), msg, arg ? arg : "");
}

/* ------------------------------------------------------------------ backport */

static bool tm_floating_is_synthesized(const char *path) {
    if (!path) return false;
    size_t len = 0;
    char *text = tm_read_file(path, TM_MAX_FLOATING_BYTES, &len);
    if (!text) return false;
    bool ok = strstr(text, "_FLOATING") && strstr(text, "_CENTER_FLOATING") &&
              !strstr(text, "<CGImage") && !strstr(text, "<style");
    free(text);
    return ok;
}

static TMCamlNode *tm_find_layer_by_id(TMCamlNode *n, const char *id) {
    if (!n) return NULL;
    if (tm_is_layer_name(n->name) && tm_attr(n, "id") && !strcmp(tm_attr(n, "id"), id)) return n;
    for (int i = 0; i < n->kcount; i++) {
        TMCamlNode *r = tm_find_layer_by_id(n->kids[i], id);
        if (r) return r;
    }
    return NULL;
}

static void tm_ids_in_subtree(TMCamlNode *n, TmStrVec *ids) {
    if (!n) return;
    if (tm_is_layer_name(n->name)) {
        const char *id = tm_attr(n, "id");
        if (id) tm_strvec_add(ids, id);
    }
    for (int i = 0; i < n->kcount; i++) tm_ids_in_subtree(n->kids[i], ids);
}

static TMCamlDoc *tm_build_floating_doc(TMCamlNode *root_layer, TMCamlNode *floating_node,
                                        const TmPropVec *props, const TmParVec *pars,
                                        const TmStrVec *floating_ids) {
    TMCamlDoc *fdoc = calloc(1, sizeof(*fdoc));
    if (!fdoc) return NULL;
    TMCamlNode *caml = tm_new_el("caml");
    tm_attr_set(caml, "xmlns", "http://www.apple.com/CoreAnimation/1.0");
    TMCamlNode *root = tm_new_el("CALayer");
    tm_attr_set(root, "id", "__TMFLOATINGROOT__");
    tm_attr_set(root, "name", "Root Layer");
    const char *bounds = tm_attr(root_layer, "bounds");
    const char *pos = tm_attr(root_layer, "position");
    double bv[4]; int bc = 0; tm_parse_double_list(bounds, bv, 4, &bc);
    double pv[2]; int pc = 0; tm_parse_double_list(pos, pv, 2, &pc);
    double w = (bc >= 4 && bv[2] > 0) ? bv[2] : 414.0;
    double h = (bc >= 4 && bv[3] > 0) ? bv[3] : 896.0;
    double x = (pc >= 2) ? pv[0] : w / 2.0;
    double y = (pc >= 2) ? pv[1] : h / 2.0;
    char buf[128];
    snprintf(buf, sizeof(buf), "0 0 %.3f %.3f", w, h);
    tm_attr_set(root, "bounds", buf);
    snprintf(buf, sizeof(buf), "%.3f %.3f", x, y);
    tm_attr_set(root, "position", buf);
    tm_attr_set(root, "zPosition", "0");
    tm_attr_set(root, "geometryFlipped", "0");
    tm_attr_set(root, "opacity", "1");
    tm_attr_set(root, "allowsEdgeAntialiasing", "1");
    tm_attr_set(root, "allowsGroupOpacity", "1");
    tm_attr_set(root, "contentsFormat", "RGBA8");
    tm_attr_set(root, "cornerCurve", "circular");
    TMCamlNode *sub = tm_new_el("sublayers");
    tm_node_add_child(sub, floating_node);
    tm_node_add_child(root, sub);
    tm_node_add_child(caml, root);
    fdoc->root = caml;

    /* adapters on the floating doc */
    TMCamlRenamePTags(fdoc);
    TMCamlStripDisplacementAnimations(fdoc);
    TMCamlClampSepia(fdoc);
    TMCamlStripLiquidGlass(fdoc);

    TMCamlNode *states = tm_build_generated_states(props, pars, floating_ids);
    if (states) tm_node_add_child(root, states);
    TMCamlNode *trans = tm_build_standard_transitions();
    if (trans) tm_node_add_child(root, trans);
    return fdoc;
}

bool TMCamlBackportParameterized(const char *background_path,
                                 const char *floating_path,
                                 const char *asset_src_dir,
                                 TMCamlResult *result) {
    tm_result_init(result);
    if (result) result->ok = false;
    if (!background_path) { tm_result_fail(result, "missing background CAML%s", ""); return false; }
    size_t bg_len = 0;
    char *bg_xml = tm_read_file(background_path, TM_MAX_INPUT_BYTES, &bg_len);
    if (!bg_xml) { tm_result_fail(result, "could not read %s", background_path); return false; }
    TMCamlDoc *bg = TMCamlParse(bg_xml, bg_len);
    free(bg_xml);
    if (!bg) { tm_result_fail(result, "could not parse %s", background_path); return false; }

    TmAnalysis before_a;
    tm_analyze_internal(bg, NULL, result ? &result->before : NULL, &before_a);
    TmPropVec props = {0};
    TmParVec pars = {0};
    TmNameMap bg_names = {0};
    TmNameMap fl_names = {0};
    TMCamlDoc *fl_doc = NULL;
    TMCamlNode *floating_node = NULL;
    TmStrVec floating_ids = {0};
    bool split = false;
    char *fl_dir = NULL;

    TMCamlNode *root_layer = tm_root_layer(bg);
    if (!root_layer) { tm_result_fail(result, "missing root CALayer in %s", background_path); goto fail; }
    tm_collect_namemap(root_layer, &bg_names, true);
    TMCamlNode *style_floating = tm_find_floating_node(root_layer);
    if (style_floating) tm_collect_floating_namemap(style_floating, &fl_names);
    tm_parse_style(bg->root, &bg_names, &fl_names, &props, &pars);
    bool has_style_data = props.n > 0 || pars.n > 0;
    bool bg_changed = false;

    if (has_style_data) {
        if (floating_path && tm_floating_is_synthesized(floating_path)) {
            floating_node = tm_find_layer_by_id(bg->root, "floating");
            if (!floating_node) floating_node = tm_find_floating_node(root_layer);
            if (floating_node) {
                tm_ids_in_subtree(floating_node, &floating_ids);
                floating_node = tm_detach(bg->root, floating_node);
                split = true;
            }
        }
        tm_remove_named_children(root_layer, "style");
        tm_remove_named_children(root_layer, "states");
        tm_remove_named_children(root_layer, "stateTransitions");
        bg_changed = true;
        /* all layer ids minus the split floating subtree */
        TmStrVec bg_ids = {0};
        for (int i = 0; i < before_a.layer_ids.n; i++) {
            const char *id = before_a.layer_ids.v[i];
            if (split && tm_strvec_contains(&floating_ids, id)) continue;
            tm_strvec_add(&bg_ids, id);
        }
        if (TMCamlRenamePTags(bg)) tm_result_step(result, "rename-p-to-animation", true);
        if (TMCamlStripDisplacementAnimations(bg)) tm_result_step(result, "strip-parallax-animations", true);
        if (TMCamlClampSepia(bg)) tm_result_step(result, "clamp-sepia", true);
        if (TMCamlStripLiquidGlass(bg)) tm_result_step(result, "strip-liquid-glass", true);
        tm_strip_modules(bg->root);
        TMCamlNode *states = tm_build_generated_states(&props, &pars, &bg_ids);
        TMCamlNode *trans = tm_build_standard_transitions();
        if (!states || !trans) { tm_strvec_free(&bg_ids); tm_result_fail(result, "out of memory generating states%s", ""); goto fail; }
        tm_node_add_child(root_layer, states);
        tm_node_add_child(root_layer, trans);
        tm_result_step(result, "convert-parameterized-ca", true);
        tm_strvec_free(&bg_ids);

        if (split && floating_path) {
            fl_doc = tm_build_floating_doc(root_layer, floating_node, &props, &pars, &floating_ids);
            if (!fl_doc) { tm_result_fail(result, "out of memory building floating plane%s", ""); goto fail; }
            floating_node = NULL; /* owned by fl_doc now */
            tm_result_step(result, "split-floating-plane", true);
            tm_result_step(result, "sanitize-floating-plane", true);
            fl_dir = tm_dirname(floating_path);
            const char *bg_dir = tm_dirname(background_path);
            const char *src_dir = asset_src_dir ? asset_src_dir : bg_dir;
            /* validate before writing: floating assets resolve from bg dir */
            char verr[256] = {0};
            if (!TMCamlValidateDoc(bg, bg_dir, 0, 0, verr, sizeof(verr))) {
                free(fl_dir); fl_dir = NULL; free((char *)bg_dir);
                tm_result_fail(result, "background invariant failed: %s", verr);
                goto fail;
            }
            if (!TMCamlValidateDoc(fl_doc, src_dir, 0, 0, verr, sizeof(verr))) {
                free(fl_dir); fl_dir = NULL; free((char *)bg_dir);
                tm_result_fail(result, "floating invariant failed: %s", verr);
                goto fail;
            }
            /* copy referenced assets from bg/src into floating CA dir */
            TMCamlNode *froot = tm_root_layer(fl_doc);
            TMCamlNode *sub = tm_find_child(froot, "sublayers");
            TMCamlNode *fnode = (sub && sub->kcount > 0) ? sub->kids[0] : NULL;
            if (!tm_copy_referenced_assets(fnode, src_dir, fl_dir)) {
                free(fl_dir); fl_dir = NULL; free((char *)bg_dir);
                tm_result_fail(result, "could not copy floating asset(s) for %s", floating_path);
                goto fail;
            }
            size_t fl_len = 0;
            char *fl_out = TMCamlSerialize(fl_doc, &fl_len);
            if (!fl_out || !tm_write_file_atomic(floating_path, fl_out, fl_len)) {
                free(fl_out); free(fl_dir); fl_dir = NULL; free((char *)bg_dir);
                tm_result_fail(result, "could not write %s", floating_path);
                goto fail;
            }
            free(fl_out);
            free(fl_dir); fl_dir = NULL;
            free((char *)bg_dir);
        } else {
            char verr[256] = {0};
            char *bg_dir = tm_dirname(background_path);
            bool vok = TMCamlValidateDoc(bg, bg_dir, 0, 0, verr, sizeof(verr));
            free(bg_dir);
            if (!vok) { tm_result_fail(result, "background invariant failed: %s", verr); goto fail; }
        }
    } else {
        if (TMCamlStripLiquidGlass(bg)) { bg_changed = true; tm_result_step(result, "strip-liquid-glass", true); }
        if (TMCamlEnsureStandardStates(bg)) { bg_changed = true; tm_result_step(result, "ensure-standard-states", true); }
        char verr[256] = {0};
        char *bg_dir = tm_dirname(background_path);
        bool vok = TMCamlValidateDoc(bg, bg_dir, 0, 0, verr, sizeof(verr));
        free(bg_dir);
        if (!vok) { tm_result_fail(result, "invariant failed: %s", verr); goto fail; }
    }

    if (bg_changed) {
        size_t out_len = 0;
        char *out = TMCamlSerialize(bg, &out_len);
        if (!out || !tm_write_file_atomic(background_path, out, out_len)) {
            free(out);
            tm_result_fail(result, "could not write %s", background_path);
            goto fail;
        }
        free(out);
    }

    if (result) {
        result->ok = true;
        char *bg_dir = tm_dirname(background_path);
        TmAnalysis after_a;
        if (fl_doc) {
            tm_analyze_internal(fl_doc, NULL, &result->after, &after_a);
            tm_analysis_free(&after_a);
        } else {
            tm_analyze_internal(bg, bg_dir, &result->after, &after_a);
            tm_analysis_free(&after_a);
        }
        free(bg_dir);
    }
    tm_propvec_free(&props);
    tm_parvec_free(&pars);
    tm_namemap_free(&bg_names);
    tm_namemap_free(&fl_names);
    tm_strvec_free(&floating_ids);
    TMCamlFree(fl_doc);
    TMCamlFree(bg);
    tm_analysis_free(&before_a);
    return true;

fail:
    tm_propvec_free(&props);
    tm_parvec_free(&pars);
    tm_namemap_free(&bg_names);
    tm_namemap_free(&fl_names);
    tm_strvec_free(&floating_ids);
    TMCamlFree(fl_doc);
    TMCamlFree(bg);
    tm_analysis_free(&before_a);
    return false;
}

bool TMCamlNormalizeClassic(const char *caml_path, TMCamlResult *result) {
    tm_result_init(result);
    if (result) result->ok = false;
    if (!caml_path) { tm_result_fail(result, "missing CAML path%s", ""); return false; }
    size_t len = 0;
    char *xml = tm_read_file(caml_path, TM_MAX_INPUT_BYTES, &len);
    if (!xml) { tm_result_fail(result, "could not read %s", caml_path); return false; }
    TMCamlDoc *doc = TMCamlParse(xml, len);
    free(xml);
    if (!doc) { tm_result_fail(result, "could not parse %s", caml_path); return false; }
    TmAnalysis before_a;
    tm_analyze_internal(doc, NULL, result ? &result->before : NULL, &before_a);
    bool changed = false;
    if (TMCamlRenamePTags(doc)) { changed = true; tm_result_step(result, "rename-p-to-animation", true); }
    if (TMCamlStripDisplacementAnimations(doc)) { changed = true; tm_result_step(result, "strip-parallax-animations", true); }
    if (TMCamlClampSepia(doc)) { changed = true; tm_result_step(result, "clamp-sepia", true); }
    if (TMCamlStripLiquidGlass(doc)) { changed = true; tm_result_step(result, "strip-liquid-glass", true); }
    if (TMCamlEnsureStandardStates(doc)) { changed = true; tm_result_step(result, "ensure-standard-states", true); }
    char *dir = tm_dirname(caml_path);
    char verr[256] = {0};
    bool vok = TMCamlValidateDoc(doc, dir, 0, 0, verr, sizeof(verr));
    if (vok && changed) {
        size_t out_len = 0;
        char *out = TMCamlSerialize(doc, &out_len);
        if (!out || !tm_write_file_atomic(caml_path, out, out_len)) {
            free(out);
            vok = false;
            snprintf(verr, sizeof(verr), "could not write %s", caml_path);
        } else {
            free(out);
        }
    }
    if (vok && result) {
        TmAnalysis after_a;
        tm_analyze_internal(doc, dir, &result->after, &after_a);
        tm_analysis_free(&after_a);
    }
    free(dir);
    if (!vok) tm_result_fail(result, "invariant failed: %s", verr);
    else if (result) result->ok = true;
    tm_analysis_free(&before_a);
    TMCamlFree(doc);
    return vok;
}

/* ------------------------------------------------------------------ opaque floating relocation */

static bool tm_layer_hidden_in_lock_states(const TMCamlNode *state, const char *id) {
    if (!state || !id) return false;
    /* Walk LKStateSetValue targeting id with keyPath opacity < 0.5 */
    const TMCamlNode *stack[256];
    int sn = 0;
    stack[sn++] = state;
    while (sn > 0) {
        const TMCamlNode *n = stack[--sn];
        if (!strcmp(n->name, "LKStateSetValue")) {
            const char *tid = tm_attr(n, "targetId");
            const char *kp = tm_attr(n, "keyPath");
            if (tid && kp && !strcmp(tid, id) && !strcmp(kp, "opacity")) {
                const TMCamlNode *val = tm_find_child(n, "value");
                const char *vs = tm_attr(val, "value");
                if (vs) {
                    char *end = NULL;
                    double v = strtod(vs, &end);
                    if (end != vs && v < 0.5) return true;
                }
            }
        }
        for (int i = 0; i < n->kcount && sn < 256; i++) stack[sn++] = n->kids[i];
    }
    return false;
}

static bool tm_layer_visible_in_lock_states(const TMCamlDoc *doc, const char *id) {
    TMCamlNode *rl = tm_root_layer((TMCamlDoc *)doc);
    TMCamlNode *states = tm_find_child(rl, "states");
    if (!states) return true;
    for (int i = 0; i < states->kcount; i++) {
        TMCamlNode *st = states->kids[i];
        if (strcmp(st->name, "LKState")) continue;
        const char *sname = tm_attr(st, "name");
        if (!sname || (strcmp(sname, "Locked") && strcmp(sname, "Sleep"))) continue;
        if (tm_layer_hidden_in_lock_states(st, id)) return false;
    }
    return true;
}

static const char *tm_first_cgimage_src(const TMCamlNode *n) {
    if (!strcmp(n->name, "CGImage")) return tm_attr(n, "src");
    for (int i = 0; i < n->kcount; i++) {
        const char *r = tm_first_cgimage_src(n->kids[i]);
        if (r) return r;
    }
    return NULL;
}

static bool tm_subtree_contains(const TMCamlNode *n, const char *name) {
    if (!strcmp(n->name, name)) return true;
    for (int i = 0; i < n->kcount; i++) {
        if (tm_subtree_contains(n->kids[i], name)) return true;
    }
    return false;
}

static bool tm_has_real_sublayers(const TMCamlNode *n) {
    for (int i = 0; i < n->kcount; i++) {
        const TMCamlNode *c = n->kids[i];
        if (!strcmp(c->name, "sublayers")) {
            if (c->kcount > 0) return true;
        } else if (tm_has_real_sublayers(c)) {
            return true;
        }
    }
    return false;
}

static TMCamlNode *tm_find_state_section(TMCamlNode *root_layer, const char *tag,
                                         const char *attr_name, const char *attr_val) {
    TMCamlNode *section = tm_find_child(root_layer, tag);
    if (!section) return NULL;
    const char *child_tag = !strcmp(tag, "states") ? "LKState" : "LKStateTransition";
    const char *key = !strcmp(tag, "states") ? "name" : attr_name;
    for (int i = 0; i < section->kcount; i++) {
        TMCamlNode *c = section->kids[i];
        if (strcmp(c->name, child_tag)) continue;
        if (!strcmp(tag, "states")) {
            const char *nm = tm_attr(c, "name");
            if (nm && !strcmp(nm, attr_val)) return c;
        } else {
            const char *fs = tm_attr(c, "fromState");
            const char *ts = tm_attr(c, "toState");
            if (fs && ts && !strcmp(fs, attr_val) && !strcmp(ts, attr_name)) return c;
        }
    }
    (void)key;
    return NULL;
}

static TMCamlNode *tm_ensure_elements(TMCamlNode *state_node) {
    TMCamlNode *els = tm_find_child(state_node, "elements");
    if (!els) {
        els = tm_new_el("elements");
        if (!els) return NULL;
        tm_node_add_child(state_node, els);
    }
    return els;
}

/* Move one state/transition reference node from floating doc to bg doc.
 * Returns true when moved or dropped. */
static void tm_move_refs_for_layer(TMCamlDoc *fld, TMCamlDoc *bgd, const char *layer_id) {
    TMCamlNode *frl = tm_root_layer(fld);
    TMCamlNode *brl = tm_root_layer(bgd);
    if (!frl || !brl) return;

    TMCamlNode *fstates = tm_find_child(frl, "states");
    TMCamlNode *bstates = tm_find_child(brl, "states");
    if (fstates && bstates) {
        for (int si = 0; si < fstates->kcount; si++) {
            TMCamlNode *fst = fstates->kids[si];
            if (strcmp(fst->name, "LKState")) continue;
            const char *sname = tm_attr(fst, "name");
            if (!sname) continue;
            TMCamlNode *fel = tm_find_child(fst, "elements");
            if (!fel) continue;
            TMCamlNode *bst = tm_find_state_section(brl, "states", NULL, sname);
            if (!bst) continue;
            for (int j = fel->kcount - 1; j >= 0; j--) {
                TMCamlNode *ref = fel->kids[j];
                if (strcmp(ref->name, "LKStateSetValue")) continue;
                const char *tid = tm_attr(ref, "targetId");
                if (!tid || strcmp(tid, layer_id)) continue;
                memmove(&fel->kids[j], &fel->kids[j + 1],
                        (size_t)(fel->kcount - j - 1) * sizeof(*fel->kids));
                fel->kcount--;
                TMCamlNode *bel = tm_ensure_elements(bst);
                if (bel) tm_node_add_child(bel, ref);
                else tm_node_free(ref);
            }
        }
    }

    TMCamlNode *ftrans = tm_find_child(frl, "stateTransitions");
    TMCamlNode *btrans = tm_find_child(brl, "stateTransitions");
    if (ftrans && btrans) {
        for (int ti = 0; ti < ftrans->kcount; ti++) {
            TMCamlNode *ft = ftrans->kids[ti];
            if (strcmp(ft->name, "LKStateTransition")) continue;
            const char *fs = tm_attr(ft, "fromState");
            const char *ts = tm_attr(ft, "toState");
            if (!fs || !ts) continue;
            TMCamlNode *fel = tm_find_child(ft, "elements");
            if (!fel) continue;
            TMCamlNode *bt = tm_find_state_section(brl, "stateTransitions", ts, fs);
            if (!bt) continue;
            for (int j = fel->kcount - 1; j >= 0; j--) {
                TMCamlNode *ref = fel->kids[j];
                if (strcmp(ref->name, "LKStateTransitionElement")) continue;
                const char *tid = tm_attr(ref, "targetId");
                if (!tid || strcmp(tid, layer_id)) continue;
                memmove(&fel->kids[j], &fel->kids[j + 1],
                        (size_t)(fel->kcount - j - 1) * sizeof(*fel->kids));
                fel->kcount--;
                TMCamlNode *bel = tm_ensure_elements(bt);
                if (bel) tm_node_add_child(bel, ref);
                else tm_node_free(ref);
            }
        }
    }
}

bool TMCamlRelocateOpaqueFloating(const char *floating_path,
                                  const char *background_path,
                                  TMCamlOpaqueLayerFn opaque_fn, void *ctx,
                                  TMCamlResult *result) {
    tm_result_init(result);
    if (result) result->ok = false;
    if (!floating_path || !background_path || !opaque_fn) {
        tm_result_fail(result, "relocate requires floating, background and opacity callback%s", "");
        return false;
    }
    size_t fl_len = 0, bg_len = 0;
    char *fl_xml = tm_read_file(floating_path, TM_MAX_INPUT_BYTES, &fl_len);
    char *bg_xml = tm_read_file(background_path, TM_MAX_INPUT_BYTES, &bg_len);
    if (!fl_xml || !bg_xml) {
        free(fl_xml); free(bg_xml);
        tm_result_fail(result, "could not read plane CAMLs%s", "");
        return false;
    }
    TMCamlDoc *fld = TMCamlParse(fl_xml, fl_len);
    TMCamlDoc *bgd = TMCamlParse(bg_xml, bg_len);
    free(fl_xml); free(bg_xml);
    if (!fld || !bgd) {
        TMCamlFree(fld); TMCamlFree(bgd);
        tm_result_fail(result, "could not parse plane CAMLs%s", "");
        return false;
    }
    TMCamlNode *frl = tm_root_layer(fld);
    TMCamlNode *brl = tm_root_layer(bgd);
    if (!frl || !brl) { TMCamlFree(fld); TMCamlFree(bgd); tm_result_fail(result, "missing root CALayer%s", ""); return false; }

    double cb[4]; int cc = 0;
    tm_parse_double_list(tm_attr(frl, "bounds"), cb, 4, &cc);
    double canvasW = cc >= 4 ? cb[2] : 0, canvasH = cc >= 4 ? cb[3] : 0;
    if (!(canvasW > 0) || !(canvasH > 0)) { TMCamlFree(fld); TMCamlFree(bgd); tm_result_fail(result, "invalid floating canvas bounds%s", ""); return false; }

    TmNodeVec all_layers = {0};
    tm_collect_layers(fld->root, &all_layers);
    TmStrVec moved_ids = {0};
    TmNodeVec bg_layers = {0};
    tm_collect_layers(bgd->root, &bg_layers);
    TmStrVec bg_ids = {0};
    for (int i = 0; i < bg_layers.n; i++) {
        const char *id = tm_attr(bg_layers.v[i], "id");
        if (id) tm_strvec_add(&bg_ids, id);
    }
    free(bg_layers.v);

    char *fl_dir = tm_dirname(floating_path);
    char *bg_dir = tm_dirname(background_path);
    TmStrVec copied = {0};
    bool changed = false;
    bool ok = true;
    char errbuf[256] = {0};

    for (int pass = 0; pass < 64 && ok; pass++) {
        TMCamlNode *chosen = NULL;
        char *chosen_src_copy = NULL;
        for (int li = 0; li < all_layers.n; li++) {
            TMCamlNode *node = all_layers.v[li];
            /* skip detached nodes */
            if (!tm_find_node(fld->root, node, NULL, NULL)) continue;
            if (node == frl) continue;
            const char *id = tm_attr(node, "id");
            if (!id || !*id) continue;
            if (!strcmp(id, "__capRootLayer__")) continue;
            if (tm_has_real_sublayers(node)) continue;
            if (tm_strvec_contains(&moved_ids, id)) continue;
            if (tm_strvec_contains(&bg_ids, id)) continue;
            double b[4], p[2]; int bc = 0, pc = 0;
            tm_parse_double_list(tm_attr(node, "bounds"), b, 4, &bc);
            tm_parse_double_list(tm_attr(node, "position"), p, 2, &pc);
            if (bc < 4 || pc < 2) continue;
            double w = b[2], h = b[3], px = p[0], py = p[1];
            if (w < canvasW * 0.95 || h < canvasH * 0.95) continue;
            if (w > canvasW * 1.25 || h > canvasH * 1.25) continue;
            double tx = canvasW * 0.02 > 2.0 ? canvasW * 0.02 : 2.0;
            double ty = canvasH * 0.02 > 2.0 ? canvasH * 0.02 : 2.0;
            if (fabs(px - canvasW / 2.0) > tx) continue;
            if (fabs(py - canvasH / 2.0) > ty) continue;
            const char *ops = tm_attr(node, "opacity");
            double op = ops ? strtod(ops, NULL) : 1.0;
            if (op < 0.5) continue;
            if (!tm_layer_visible_in_lock_states(fld, id)) continue;

            const char *src = NULL;
            bool opaque = false;
            if (tm_subtree_contains(node, "CGImage")) {
                src = tm_first_cgimage_src(node);
                if (src && tm_safe_rel_path(src)) {
                    size_t sl = strlen(fl_dir) + strlen(src) + 2;
                    char *sp = malloc(sl);
                    if (sp) {
                        snprintf(sp, sl, "%s/%s", fl_dir, src);
                        if (tm_file_regular(sp)) opaque = opaque_fn(ctx, id, src, NULL);
                        free(sp);
                    }
                }
            } else if (!tm_subtree_contains(node, "contents")) {
                const char *bg = tm_attr(node, "backgroundColor");
                opaque = opaque_fn(ctx, id, NULL, bg);
            }
            if (!opaque) continue;
            chosen = node;
            if (src) {
                chosen_src_copy = tm_strdup(src);
                if (!chosen_src_copy) { ok = false; }
            }
            break;
        }
        if (!ok || !chosen) { free(chosen_src_copy); break; }
        const char *id = tm_attr(chosen, "id");
        if (chosen_src_copy) {
            if (!tm_strvec_contains(&copied, chosen_src_copy)) {
                size_t sl = strlen(fl_dir) + strlen(chosen_src_copy) + 2;
                size_t dl = strlen(bg_dir) + strlen(chosen_src_copy) + 2;
                char *sp = malloc(sl), *dp = malloc(dl);
                if (!sp || !dp) { free(sp); free(dp); ok = false; }
                else {
                    snprintf(sp, sl, "%s/%s", fl_dir, chosen_src_copy);
                    snprintf(dp, dl, "%s/%s", bg_dir, chosen_src_copy);
                    if (!tm_file_regular(dp) && !tm_copy_file(sp, dp)) {
                        snprintf(errbuf, sizeof(errbuf), "could not copy asset %s", chosen_src_copy);
                        ok = false;
                    } else {
                        tm_strvec_add(&copied, chosen_src_copy);
                    }
                    free(sp); free(dp);
                }
            }
            if (!ok) { free(chosen_src_copy); break; }
        }
        /* detach from floating and append to background sublayers */
        TMCamlNode *detached = tm_detach(fld->root, chosen);
        if (!detached) { free(chosen_src_copy); ok = false; break; }
        TMCamlNode *bsub = tm_find_child(brl, "sublayers");
        if (!bsub) {
            bsub = tm_new_el("sublayers");
            /* insert before states if present, else append */
            TMCamlNode *st = tm_find_child(brl, "states");
            int insert_at = brl->kcount;
            if (st) {
                for (int i = 0; i < brl->kcount; i++) if (brl->kids[i] == st) { insert_at = i; break; }
            }
            if (insert_at >= brl->kcount) tm_node_add_child(brl, bsub);
            else {
                tm_node_add_child(brl, bsub);
                TMCamlNode *tmp = brl->kids[brl->kcount - 1];
                memmove(&brl->kids[insert_at + 1], &brl->kids[insert_at],
                        (size_t)(brl->kcount - 1 - insert_at) * sizeof(*brl->kids));
                brl->kids[insert_at] = tmp;
            }
        }
        tm_node_add_child(bsub, detached);
        tm_move_refs_for_layer(fld, bgd, id);
        tm_strvec_add(&moved_ids, id);
        tm_strvec_add(&bg_ids, id);
        changed = true;
        free(chosen_src_copy);
    }

    if (ok && changed) {
        char verr[256] = {0};
        if (!TMCamlValidateDoc(fld, fl_dir, 0, 0, verr, sizeof(verr))) {
            snprintf(errbuf, sizeof(errbuf), "floating invariant failed: %s", verr);
            ok = false;
        } else if (!TMCamlValidateDoc(bgd, bg_dir, 0, 0, verr, sizeof(verr))) {
            snprintf(errbuf, sizeof(errbuf), "background invariant failed: %s", verr);
            ok = false;
        }
    }
    if (ok && changed) {
        size_t fl_out_len = 0, bg_out_len = 0;
        char *fl_out = TMCamlSerialize(fld, &fl_out_len);
        char *bg_out = TMCamlSerialize(bgd, &bg_out_len);
        if (!fl_out || !bg_out || !tm_write_file_atomic(floating_path, fl_out, fl_out_len) ||
            !tm_write_file_atomic(background_path, bg_out, bg_out_len)) {
            snprintf(errbuf, sizeof(errbuf), "could not write relocated plane CAMLs%s", "");
            ok = false;
        }
        free(fl_out); free(bg_out);
    }
    if (result) {
        result->ok = ok;
        if (ok) {
            if (changed) tm_result_step(result, "relocate-opaque-floating", true);
            TmAnalysis tmp;
            tm_analyze_internal(fld, fl_dir, &result->before, &tmp);
            tm_analysis_free(&tmp);
            tm_analyze_internal(bgd, bg_dir, &result->after, &tmp);
            tm_analysis_free(&tmp);
        } else {
            snprintf(result->error, sizeof(result->error), "%s", errbuf[0] ? errbuf : "relocation failed");
        }
    }
    free(fl_dir); free(bg_dir);
    tm_strvec_free(&copied);
    tm_strvec_free(&moved_ids);
    tm_strvec_free(&bg_ids);
    free(all_layers.v);
    TMCamlFree(fld);
    TMCamlFree(bgd);
    return ok;
}
