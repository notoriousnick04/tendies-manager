#!/usr/bin/env python3
"""Host-side .tendies inspector, classifier, state renderer and contact sheets.

No device required. Reads .tendies archives, extracted trees, descriptor
folders or a bare main.caml. Pillow is only needed for render/sheet.
"""
from __future__ import annotations

import argparse
import glob
import json
import math
import os
import plistlib
import re
import shutil
import sys
import tempfile
import zipfile
import xml.etree.ElementTree as ET

LAYER_TAGS = {"CALayer", "CATransformLayer", "CAGradientLayer", "CATextLayer",
              "CAShapeLayer", "CAReplicatorLayer", "CAEmitterLayer", "CAEAGLLayer", "CAMetalLayer"}
STATE_NAMES = ("Locked", "Unlock", "Sleep")
FORBIDDEN_OUTPUT = ("style", "wallpaperPropertyGroups", "wallpaperParallaxGroups",
                    "CABackdropLayer", "CASDFLayer", "CASDFElementLayer", "modules")


def ns(tag: str) -> str:
    return tag.split("}")[-1]


def load_plist(path):
    try:
        with open(path, "rb") as f:
            return plistlib.load(f)
    except Exception:
        return None


def find_descriptor_roots(path: str):
    """Returns (tempdir_or_None, list of descriptor folders)."""
    tmp = None
    p = os.path.abspath(path)
    if os.path.isfile(p) and (p.endswith(".tendies") or zipfile.is_zipfile(p)):
        tmp = tempfile.mkdtemp(prefix="tendies-lab-")
        with zipfile.ZipFile(p) as z:
            for info in z.infolist():
                name = info.filename
                if name.startswith("/") or ".." in name.split("/"):
                    continue
                z.extract(info, tmp)
        p = tmp
    elif os.path.isfile(p):
        return None, [os.path.dirname(p)]
    if os.path.isdir(p):
        descs = sorted({os.path.dirname(x) for x in glob.glob(
            os.path.join(p, "**", "com.apple.posterkit.provider.descriptor.identifier"),
            recursive=True)})
        if not descs:
            wps = sorted({os.path.dirname(os.path.dirname(x)) for x in glob.glob(
                os.path.join(p, "**", "Wallpaper.plist"), recursive=True)})
            descs = wps
        if descs:
            return tmp, descs
    return tmp, [p]


class CamlDoc:
    def __init__(self, path: str):
        self.path = path
        self.dir = os.path.dirname(path)
        self.raw = ""
        self.root = None
        self.error = None
        self.layers = []
        self.states = {}
        self.style_states = {}
        self.transitions = 0
        self.features = {}
        try:
            self.raw = open(path, "r", encoding="utf-8", errors="replace").read()
            root = ET.fromstring(self.raw)
            for c in root:
                if ns(c.tag) == "CALayer":
                    self.root = c
                    break
            if self.root is None:
                self.error = "no CALayer root"
            else:
                self._walk(self.root, None)
                self._parse_states(self.root)
                self._parse_style(self.root)
                self._features()
        except Exception as exc:  # malformed XML is reported, not fatal
            self.error = f"{type(exc).__name__}: {exc}"

    def _walk(self, e, parent):
        a = e.attrib

        def nums(key, default):
            try:
                vals = [float(x) for x in (a.get(key) or "").split()]
                return vals if vals else list(default)
            except ValueError:
                return list(default)

        layer = {
            "tag": ns(e.tag), "id": a.get("id"), "name": a.get("name"),
            "attrs": dict(a), "children": [], "parent": parent, "src": None,
            "bounds": nums("bounds", [0, 0, 0, 0]),
            "position": nums("position", [0, 0]),
            "anchor": nums("anchorPoint", [0.5, 0.5]),
            "gf": int(float(a.get("geometryFlipped", "0") or 0)),
            "z": float(a.get("zPosition", "0") or 0),
            "opacity": float(a.get("opacity", "1") or 1),
            "rot": 0.0, "sx": 1.0, "sy": 1.0, "bg": None,
        }
        tr = a.get("transform") or ""
        for m in re.finditer(r"rotate\(([-0-9.eE]+)deg\)", tr):
            layer["rot"] += float(m.group(1))
        for m in re.finditer(r"scale\(([-0-9.eE]+)(?:,\s*([-0-9.eE]+))?(?:,\s*([-0-9.eE]+))?\)", tr):
            layer["sx"] *= float(m.group(1))
            layer["sy"] *= float(m.group(2)) if m.group(2) is not None else float(m.group(1))
        bg = a.get("backgroundColor")
        if bg:
            p = [float(x) for x in bg.split()]
            if len(p) >= 3:
                layer["bg"] = p[:4] if len(p) >= 4 else p[:3] + [1.0]
        for c in e:
            ct = ns(c.tag)
            if ct == "sublayers":
                for cc in c:
                    if ns(cc.tag) in LAYER_TAGS:
                        ch = self._walk(cc, layer)
                        layer["children"].append(ch)
            elif ct == "contents":
                for cc in c:
                    if ns(cc.tag) == "CGImage":
                        layer["src"] = cc.attrib.get("src")
            elif ct == "filters":
                for cc in c:
                    if ns(cc.tag) == "CIFilter" and cc.attrib.get("filter") == "CISepiaTone":
                        intensity = None
                        for v in cc:
                            if ns(v.tag) == "inputIntensity":
                                intensity = v.attrib.get("value")
                        layer["sepia"] = intensity
        self.layers.append(layer)
        return layer

    def _parse_states(self, root):
        def walk(e):
            for c in e:
                t = ns(c.tag)
                if t == "states":
                    for st in c:
                        if ns(st.tag) != "LKState":
                            continue
                        name = st.attrib.get("name")
                        d = {}
                        for container in st:
                            for el in container:
                                if ns(el.tag) != "LKStateSetValue":
                                    continue
                                tid = el.attrib.get("targetId")
                                kp = el.attrib.get("keyPath")
                                for v in el:
                                    if ns(v.tag) == "value":
                                        try:
                                            d.setdefault(tid, {})[kp] = float(v.attrib.get("value"))
                                        except (TypeError, ValueError):
                                            pass
                        self.states[name] = d
                elif t == "stateTransitions":
                    self.transitions = sum(1 for x in c if ns(x.tag) == "LKStateTransition")
                elif t in LAYER_TAGS:
                    walk(c)
        walk(root)

    def _parse_style(self, root):
        for el in root.iter():
            if ns(el.tag) != "style":
                continue
            for section, key in (("wallpaperPropertyGroups", "wp"), ("wallpaperParallaxGroups", "px")):
                for sec in el:
                    if ns(sec.tag) != section:
                        continue
                    for d in sec:
                        if ns(d.tag) != "NSDictionary":
                            continue
                        vals = {}
                        for f in d:
                            vals[ns(f.tag)] = f.attrib.get("value")
                        name = vals.get("layerName")
                        kp = vals.get("keyPath")
                        if not name or not kp:
                            continue
                        if key == "wp":
                            for src, dst in (("v_lock", "Locked"), ("v_home", "Unlock"), ("v_sleep", "Sleep")):
                                if vals.get(src) is not None:
                                    try:
                                        q = self.style_states.setdefault(name, {}).setdefault(dst, {})
                                        q[kp] = float(vals[src])
                                    except ValueError:
                                        pass
                        else:
                            try:
                                lo = float(vals.get("mapMinTo"))
                                hi = float(vals.get("mapMaxTo"))
                            except (TypeError, ValueError):
                                continue
                            for dst in STATE_NAMES:
                                self.style_states.setdefault(name, {}).setdefault(dst, {}).setdefault(kp, (lo + hi) / 2.0)

    def _features(self):
        names = [ns(e.tag) for e in self.root.iter()] if self.root is not None else []
        raw = self.raw
        f = {}
        f["layers"] = len(self.layers)
        f["states"] = sorted(self.states.keys())
        f["style_states"] = len(self.style_states)
        f["transitions"] = self.transitions
        f["animations_container"] = sum(1 for n in names if n == "animations")
        f["animation_nodes"] = sum(1 for n in names if n in ("animation", "p"))
        f["p_tags"] = sum(1 for n in names if n == "p")
        f["prop_groups"] = sum(1 for n in names if n == "wallpaperPropertyGroups")
        f["parallax_groups"] = sum(1 for n in names if n == "wallpaperParallaxGroups")
        f["style_blocks"] = sum(1 for n in names if n == "style")
        f["modules"] = sum(1 for n in names if n == "modules")
        f["backdrop"] = sum(1 for n in names if n == "CABackdropLayer")
        f["sdf"] = sum(1 for n in names if n in ("CASDFLayer", "CASDFElementLayer"))
        f["displacement_filters"] = sum(1 for n in names if n == "CAFilter" and
                                        "displacementMap" in ("" if n is None else ""))
        f["displacement_markers"] = raw.count("displacementMap") + raw.count("CASDFGlassDisplacementEffect")
        f["sepia_out_of_range"] = 0
        for layer in self.layers:
            s = layer.get("sepia")
            if s is not None:
                try:
                    v = float(s)
                    if v < 0 or v > 1:
                        f["sepia_out_of_range"] += 1
                except ValueError:
                    pass
        anim_keys = []
        for e in (self.root.iter() if self.root is not None else []):
            if ns(e.tag) in ("animation", "p"):
                anim_keys.append(e.attrib.get("keyPath") or "?")
        f["animation_keypaths"] = sorted(set(anim_keys))
        f["displacement_animations"] = sum(1 for k in anim_keys if k.startswith("position."))
        f["content_animations"] = sum(1 for k in anim_keys if k == "contents")
        refs = self.asset_refs()
        f["asset_refs"] = len(refs)
        f["missing_assets"] = [r for r in refs if not os.path.isfile(os.path.join(self.dir, r))]
        f["animated"] = f["animation_nodes"] > 0
        f["floating_layers"] = [l["id"] for l in self.layers
                                if l["id"] == "floating" or l["name"] == "FLOATING"]
        self.features = f

    def asset_refs(self):
        out = []
        for l in self.layers:
            if l["src"] and l["src"] not in out:
                out.append(l["src"])
        return out

    def state_for_layer(self, layer, state):
        if state in self.states:
            return self.states[state].get(layer["id"], {})
        # style states are keyed by layer name
        if state in STATE_NAMES and layer.get("name") in self.style_states:
            return self.style_states[layer["name"]].get(state, {})
        return {}


def plane_entries(descriptor_root):
    """Yields dicts describing each wallpaper bundle / plane."""
    out = []
    for wp_path in sorted(glob.glob(os.path.join(descriptor_root, "**", "Wallpaper.plist"), recursive=True)):
        if "__MACOSX" in wp_path:
            continue
        wp = load_plist(wp_path)
        if not isinstance(wp, dict):
            continue
        bundle = os.path.dirname(wp_path)
        assets = wp.get("assets") if isinstance(wp.get("assets"), dict) else {}
        entry = {"wallpaper": wp, "bundle": bundle, "planes": [], "kind": "unknown"}
        for group_key, group in assets.items():
            if not isinstance(group, dict):
                continue
            for variant_key, variant in group.items():
                if not isinstance(variant, dict):
                    continue
                vtype = variant.get("type")
                if vtype == "ParameterizedCA":
                    ca = variant.get("assetFileName")
                    if not ca and os.path.isdir(bundle):
                        cas = [d for d in os.listdir(bundle) if d.endswith(".ca")]
                        ca = cas[0] if cas else None
                    if ca:
                        entry["planes"] = [{"role": "wallpaper", "ca": ca,
                                            "caml": os.path.join(bundle, ca, "main.caml")}]
                        entry["kind"] = "parameterized-ca"
                elif vtype == "LayeredAnimation" or any(k in variant for k in
                       ("foregroundAnimationFileName", "backgroundAnimationFileName",
                        "floatingAnimationFileNameKey", "floatingAnimationFileName")):
                    for role, keys in (("background", ("backgroundAnimationFileName",)),
                                       ("floating", ("floatingAnimationFileNameKey", "floatingAnimationFileName")),
                                       ("foreground", ("foregroundAnimationFileNameKey", "foregroundAnimationFileName"))):
                        ca = None
                        for k in keys:
                            if isinstance(variant.get(k), str):
                                ca = variant[k]
                                break
                        if ca:
                            entry["planes"].append({"role": role, "ca": ca,
                                                    "caml": os.path.join(bundle, ca, "main.caml")})
                    entry["kind"] = "layered-animation"
                elif isinstance(variant.get("assetFileName"), str):
                    ca = variant["assetFileName"]
                    entry["planes"] = [{"role": "background", "ca": ca,
                                        "caml": os.path.join(bundle, ca, "main.caml")}]
                    entry["kind"] = "modern-template"
                entry["variant"] = {"group": group_key, "key": variant_key, **variant}
                out.append(entry)
                return out  # one variant is enough for the report
    return out


def collect_docs(path: str):
    tmp, roots = find_descriptor_roots(path)
    packs = []
    for root in roots:
        entries = plane_entries(root) if os.path.isdir(root) else []
        if not entries:
            # bare CAML or CA folder
            camls = sorted(glob.glob(os.path.join(root, "**", "main.caml"), recursive=True))
            if not camls and os.path.isfile(root):
                camls = [root]
            if camls:
                packs.append({"root": root, "kind": "bare-caml", "wallpaper": {},
                              "planes": [{"role": "wallpaper", "ca": "", "caml": c} for c in camls]})
        for e in entries:
            packs.append({"root": root, "kind": e["kind"], "wallpaper": e["wallpaper"],
                          "variant": e.get("variant", {}), "planes": e["planes"]})
    return tmp, packs


def classify_pack(pack):
    wp = pack["wallpaper"] or {}
    blockers = []
    adapters = []
    families = []
    kind = pack["kind"]
    has_style = False
    has_glass = False
    has_p = False
    has_missing = False
    has_displacement = False
    has_content_anim = False
    has_opaque_float = False
    for plane in pack["planes"]:
        doc = CamlDoc(plane["caml"])
        if doc.error:
            blockers.append(f"malformed CAML {os.path.basename(plane['ca'] or plane['caml'])}: {doc.error}")
            continue
        f = doc.features
        if f.get("prop_groups") or f.get("parallax_groups") or f.get("style_blocks"):
            has_style = True
        if f.get("backdrop") or f.get("sdf") or f.get("displacement_markers"):
            has_glass = True
        if f.get("p_tags"):
            has_p = True
        if f.get("missing_assets"):
            has_missing = True
        if f.get("displacement_animations"):
            has_displacement = True
        if f.get("content_animations"):
            has_content_anim = True
        if plane["role"] == "floating":
            for layer in doc.layers:
                if layer.get("bg") and layer["bg"][3] >= 0.9:
                    if len(layer["children"]) == 0 and layer["bounds"][2] >= 300 and layer["bounds"][3] >= 700:
                        has_opaque_float = True
    if kind == "parameterized-ca" or has_style:
        families.append("ParameterizedCA")
        adapters.append("convert-parameterized-ca")
    if kind == "layered-animation" or pack["planes"]:
        families.append("LayeredAnimation")
        adapters.append("normalize-classic")
    if (wp.get("family") or "").lower() == "marble" or "Lavender" in str(wp.get("name", "")):
        families.append("Marble/Lavender")
    if has_glass:
        families.append("LiquidGlass")
        adapters.append("strip-liquid-glass")
    if has_p:
        adapters.append("rename-p-to-animation")
    if has_displacement:
        adapters.append("strip-parallax-animations")
    if has_opaque_float:
        adapters.append("relocate-opaque-floating")
    if has_content_anim:
        families.append("animated-content")
    if not families:
        families.append("unknown")
    if has_missing:
        blockers.append("missing referenced asset(s)")
    if not pack["planes"]:
        blockers.append("no CA bundles found")
    if wp.get("family") in ("Mercury", "Photos", "Unity") or pack.get("descriptor_kind") == "symbolic":
        blockers.append("provider mismatch: non-Collections descriptor")
    if blockers:
        verdict = "unsupported"
    elif has_style:
        verdict = "needs_adapter"  # converted in daemon; host preview does not rewrite yet
    elif has_glass or has_p:
        verdict = "needs_adapter"
    else:
        verdict = "supported"
    return {
        "verdict": verdict,
        "families": sorted(set(families)),
        "adapters": sorted(set(adapters)),
        "blockers": blockers,
        "signals": {
            "parameterized_style": has_style, "liquid_glass": has_glass,
            "p_tags": has_p, "missing_assets": has_missing,
            "displacement_animations": has_displacement,
            "content_animations": has_content_anim,
            "opaque_floating": has_opaque_float,
        },
    }


def layer_report(doc):
    return {
        "path": doc.path, "error": doc.error, "features": doc.features,
        "states": sorted(doc.states.keys()),
        "layers": [{"id": l["id"], "name": l["name"], "tag": l["tag"],
                    "bounds": l["bounds"], "position": l["position"], "src": l["src"]}
                   for l in doc.layers][:200],
    }


def pack_report(pack):
    planes = []
    for plane in pack["planes"]:
        doc = CamlDoc(plane["caml"])
        planes.append({"role": plane["role"], "ca": plane["ca"], **layer_report(doc)})
    wp = pack["wallpaper"] or {}
    return {"root": pack["root"], "kind": pack["kind"], "name": wp.get("name"),
            "family": wp.get("family"), "logicalScreenClass": wp.get("logicalScreenClass"),
            "classify": classify_pack(pack), "planes": planes}


# ---------------------------------------------------------------- renderer
def _num_list(s):
    try:
        return [float(x) for x in (s or "").split()]
    except ValueError:
        return []


def render_doc(doc, state, out_size=(414, 896), scale=2, background=(0.0, 0.0, 0.0, 0.0)):
    from PIL import Image
    if doc.error or doc.root is None:
        raise RuntimeError(doc.error or "no root layer")
    root_layer = doc.layers[0]
    rb = root_layer["bounds"]
    canvas = (int(round(rb[2] if len(rb) > 3 and rb[2] > 0 else out_size[0])),
              int(round(rb[3] if len(rb) > 3 and rb[3] > 0 else out_size[1])))
    W, H = canvas
    S = scale
    img = Image.new("RGBA", (W * S, H * S), tuple(int(round(c * 255)) for c in background[:3]) + (255,))

    def draw(layer, M, state_map):
        a = layer["attrs"]
        bw, bh = layer["bounds"][2], layer["bounds"][3]
        px, py = layer["position"][0], layer["position"][1]
        ax, ay = layer["anchor"][0] if layer["anchor"] else 0.5, layer["anchor"][1] if len(layer["anchor"]) > 1 else 0.5
        op, rot, sx, sy = layer["opacity"], layer["rot"], layer["sx"], layer["sy"]
        ov = state_map.get(layer["id"], {})
        for k, v in ov.items():
            if k == "position.x": px = v
            elif k == "position.y": py = v
            elif k == "bounds.size.width": bw = v
            elif k == "bounds.size.height": bh = v
            elif k == "transform.scale.xy": sx = sy = v
            elif k == "transform.rotation.z": rot = math.degrees(v) if abs(v) < 7 else v
            elif k == "opacity": op = v
        if bw <= 0 or bh <= 0 or op <= 0.001:
            for ch in layer["children"]:
                draw(ch, M, state_map)
            return
        ox, oy = ax * bw, ay * bh
        r = math.radians(rot)
        c, s = math.cos(r), math.sin(r)
        A, B, C, D = c * sx, -s * sy, s * sx, c * sy
        tx, ty = px - (A * ox + B * oy), py - (C * ox + D * oy)
        # geometryFlipped flips this layer's child coordinate system vertically.
        if layer["gf"]:
            C = -C
            D = -D
            ty = bh - ty
        ma, mb, mtx, mc, md, mty = M
        A2 = ma * A + mb * C
        B2 = ma * B + mb * D
        tx2 = ma * tx + mb * ty + mtx
        C2 = mc * A + md * C
        D2 = mc * B + md * D
        ty2 = mc * tx + md * ty + mty
        M2 = (A2, B2, tx2, C2, D2, ty2)
        if layer.get("bg"):
            bg = layer["bg"]
            rgba = (int(bg[0] * 255), int(bg[1] * 255), int(bg[2] * 255), int(bg[3] * op * 255))
            polys = apply_matrix_polygon(W, H, S, M2, layer["bounds"], ox, oy, bw, bh)
            if polys:
                overlay = Image.new("RGBA", (W * S, H * S), (0, 0, 0, 0))
                from PIL import ImageDraw
                ImageDraw.Draw(overlay).polygon(polys, fill=rgba)
                img.alpha_composite(overlay)
        if layer["src"] and op > 0.001:
            fp = os.path.join(os.path.dirname(doc.path), layer["src"])
            if not os.path.isfile(fp):
                return
            try:
                im = Image.open(fp).convert("RGBA")
            except Exception:
                return
            dw = max(1, int(round(bw * S)))
            dh = max(1, int(round(bh * S)))
            if (dw, dh) != im.size:
                im = im.resize((dw, dh), Image.LANCZOS)
            if op < 0.999:
                al = im.getchannel("A").point(lambda p: int(p * op))
                im.putalpha(al)
            sep = layer.get("sepia")
            if sep is not None:
                try:
                    inten = max(0.0, min(1.0, float(sep)))
                    r_, g_, b_, a_ = im.split()
                    if inten > 0:
                        gray = im.convert("L")
                        from PIL import ImageEnhance
                        sepia_img = Image.new("RGBA", im.size, (112, 66, 20, 255))
                        mask = gray.point(lambda p: int(p * inten))
                        tinted = Image.composite(sepia_img, im, mask)
                        im = Image.blend(im, tinted, inten)
                        r_, g_, b_, a_ = im.split()
                        im = Image.merge("RGBA", (r_, g_, b_, a_))
                except Exception:
                    pass
            det = A2 * D2 - B2 * C2
            if abs(det) < 1e-12:
                return
            iA, iB, iC, iD = D2 / det, -B2 / det, -C2 / det, A2 / det
            itx = -(iA * tx2 + iB * ty2)
            ity = -(iC * tx2 + iD * ty2)
            # Map output pixels (x, y_down) back into local image coords.
            coeff = (iA, -iB, iB * S * H + S * itx,
                     -iC, iD, S * bh - iD * S * H - S * ity)
            warped = im.transform((W * S, H * S), Image.AFFINE, coeff, resample=Image.BILINEAR)
            img.alpha_composite(warped)
        for ch in layer["children"]:
            draw(ch, M2, state_map)

    def state_map_for(layer):
        if state in doc.states:
            return doc.states[state]
        # style states keyed by layer name -> translate to ids
        out = {}
        if state in STATE_NAMES:
            for l in doc.layers:
                nm = l.get("name")
                if nm and nm in doc.style_states:
                    out[l["id"]] = doc.style_states[nm].get(state, {})
        return out

    draw(doc.layers[0], (1, 0, 0, 0, 1, 0), state_map_for(None))
    return img


def apply_matrix_polygon(W, H, S, M, bounds, ox, oy, bw, bh):
    # bounds origin usually 0,0; map the layer rectangle corners through M.
    A, B, tx, C, D, ty = M
    bx, by = bounds[0], bounds[1]
    corners = [(bx, by), (bx + bw, by), (bx + bw, by + bh), (bx, by + bh)]
    out = []
    for x, y in corners:
        X = A * x + B * y + tx
        Y = C * x + D * y + ty
        out.append((X * S, (H - Y) * S))
    return out


def compose_planes(pack, state, scale=2, background=(0.0, 0.0, 0.0, 0.0)):
    from PIL import Image
    base = None
    for plane in pack["planes"]:
        doc = CamlDoc(plane["caml"])
        if doc.error:
            continue
        img = render_doc(doc, state, scale=scale, background=background)
        if base is None:
            base = img
        else:
            if base.size != img.size:
                img = img.resize(base.size, Image.LANCZOS)
            base.alpha_composite(img)
    if base is None:
        base = Image.new("RGBA", (414 * scale, 896 * scale), (0, 0, 0, 255))
    return base


def cmd_inspect(args):
    tmp, packs = collect_docs(args.path)
    out = [pack_report(p) for p in packs]
    if tmp:
        shutil.rmtree(tmp, ignore_errors=True)
    if args.json:
        print(json.dumps(out, indent=2, default=str))
        return 0
    for rep in out:
        c = rep["classify"]
        print(f"pack: {rep.get('name') or os.path.basename(rep['root'])}  kind={rep['kind']} family={rep.get('family')} logical={rep.get('logicalScreenClass')}")
        print(f"  verdict={c['verdict']} families={','.join(c['families'])} adapters={','.join(c['adapters']) or '-'}")
        if c["blockers"]:
            print("  blockers: " + "; ".join(c["blockers"]))
        for pl in rep["planes"]:
            f = pl["features"]
            if pl.get("error"):
                print(f"  [{pl['role']}] {pl['ca']}: ERROR {pl['error']}")
                continue
            print(f"  [{pl['role']}] {pl['ca'] or os.path.basename(pl['path'])} layers={f.get('layers')} states={f.get('states')} transitions={f.get('transitions')} anims={f.get('animation_nodes')} keys={f.get('animation_keypaths')} refs={f.get('asset_refs')} missing={len(f.get('missing_assets', []))} glass={f.get('backdrop',0)+f.get('sdf',0)} p={f.get('p_tags',0)} sepia_oob={f.get('sepia_out_of_range',0)}")
    return 0


def cmd_classify(args):
    tmp, packs = collect_docs(args.path)
    out = []
    for p in packs:
        wp = p["wallpaper"] or {}
        out.append({"name": wp.get("name") or os.path.basename(p["root"]),
                    "kind": p["kind"], **classify_pack(p)})
    if tmp:
        shutil.rmtree(tmp, ignore_errors=True)
    print(json.dumps(out, indent=2) if args.json else "\n".join(
        f"{o['name']}: {o['verdict']} families={','.join(o['families'])} blockers={';'.join(o['blockers']) or '-'}" for o in out))
    return 0


def cmd_render(args):
    from PIL import Image
    tmp, packs = collect_docs(args.path)
    if not packs:
        print("no packs found", file=sys.stderr)
        return 1
    pack = packs[0]
    state = args.state or "Locked"
    if args.compose:
        img = compose_planes(pack, state, scale=args.scale)
    else:
        doc = CamlDoc(pack["planes"][0]["caml"])
        img = render_doc(doc, state, scale=args.scale)
    if args.out:
        os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
        img.convert("RGB").save(args.out)
        print(args.out)
    if tmp:
        shutil.rmtree(tmp, ignore_errors=True)
    return 0


def cmd_sheet(args):
    from PIL import Image, ImageDraw
    tmp, packs = collect_docs(args.path)
    if not packs:
        print("no packs found", file=sys.stderr)
        return 1
    pack = packs[0]
    states = ["Locked", "Unlock", "Sleep"]
    thumbs = []
    for st in states:
        try:
            img = compose_planes(pack, st, scale=args.scale).convert("RGB")
        except Exception as exc:
            img = Image.new("RGB", (414 * args.scale, 896 * args.scale), (30, 30, 30))
            ImageDraw.Draw(img).text((10, 10), str(exc), fill=(255, 80, 80))
        w = args.width
        h = int(img.height * w / img.width)
        thumbs.append((st, img.resize((w, h), Image.LANCZOS)))
    pad = 12
    label_h = 24
    sheet = Image.new("RGB", (pad + len(thumbs) * (args.width + pad), label_h + thumbs[0][1].height + pad), (16, 16, 20))
    d = ImageDraw.Draw(sheet)
    for i, (st, im) in enumerate(thumbs):
        x = pad + i * (args.width + pad)
        sheet.paste(im, (x, label_h))
        d.text((x + 4, 6), st, fill=(230, 230, 230))
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    sheet.save(args.out)
    print(args.out)
    if tmp:
        shutil.rmtree(tmp, ignore_errors=True)
    return 0


def cmd_report(args):
    tmp, packs = collect_docs(args.path)
    out = [pack_report(p) for p in packs]
    if tmp:
        shutil.rmtree(tmp, ignore_errors=True)
    text = json.dumps(out, indent=2, default=str)
    if args.out:
        with open(args.out, "w") as f:
            f.write(text)
        print(args.out)
    else:
        print(text)
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(prog="tendies-lab")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("inspect"); p.add_argument("path"); p.add_argument("--json", action="store_true"); p.set_defaults(fn=cmd_inspect)
    p = sub.add_parser("classify"); p.add_argument("path"); p.add_argument("--json", action="store_true"); p.set_defaults(fn=cmd_classify)
    p = sub.add_parser("render"); p.add_argument("path"); p.add_argument("--state", default="Locked"); p.add_argument("--out"); p.add_argument("--scale", type=int, default=1); p.add_argument("--compose", action="store_true"); p.set_defaults(fn=cmd_render)
    p = sub.add_parser("sheet"); p.add_argument("path"); p.add_argument("--out", required=True); p.add_argument("--width", type=int, default=260); p.add_argument("--scale", type=int, default=1); p.set_defaults(fn=cmd_sheet)
    p = sub.add_parser("report"); p.add_argument("path"); p.add_argument("--out"); p.set_defaults(fn=cmd_report)
    args = ap.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
