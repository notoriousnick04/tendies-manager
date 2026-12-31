#!/usr/bin/env python3
"""Fixture tests for the shared TMCaml backporter core.

Every adapter is exercised failing-before / passing-after: the raw fixture
must fail validation with a specific blocker, and after the adapter runs the
same validator must pass and the intentional nodes must survive.
"""
from __future__ import annotations

import os
import shutil
import struct
import subprocess
import tempfile
import unittest
import zlib

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
TOOL = os.environ.get("TMCAMLTOOL", os.path.join(ROOT, "build", "lab", "tmcamltool"))


def png_bytes(width: int, height: int, rgba: tuple[int, int, int, int]) -> bytes:
    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    raw = b"".join(b"\x00" + bytes(rgba) * width for _ in range(height))
    return (b"\x89PNG\r\n\x1a\n" +
            chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)) +
            chunk(b"IDAT", zlib.compress(raw)) +
            chunk(b"IEND", b""))


def write(path: str, text: str | bytes) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    mode = "wb" if isinstance(text, bytes) else "w"
    with open(path, mode) as f:
        f.write(text)


def run(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run([TOOL, *args], capture_output=True, text=True)


CLASSIC_RAW = """<?xml version="1.0" encoding="UTF-8"?>
<caml xmlns="http://www.apple.com/CoreAnimation/1.0">
  <CALayer id="root" name="Root Layer" bounds="0 0 414 896" position="207 448">
    <sublayers>
      <CALayer id="bg" name="Background" bounds="0 0 414 896" position="207 448">
        <contents><CGImage src="hero.png"/></contents>
      </CALayer>
      <CALayer id="floating" name="FLOATING" bounds="0 0 414 896" position="207 448">
        <sublayers>
          <CALayer id="hero" name="Hero" bounds="0 0 200 200" position="207 448">
            <contents><CGImage src="hero.png"/></contents>
            <filters>
              <CIFilter filter="CISepiaTone"><inputIntensity value="2.5"/></CIFilter>
            </filters>
            <animations>
              <p type="CAKeyframeAnimation" keyPath="position.y" duration="1"/>
              <animation type="CAKeyframeAnimation" keyPath="contents" duration="2"/>
              <animation type="CASpringAnimation" keyPath="opacity"/>
            </animations>
          </CALayer>
          <CABackdropLayer id="glass" bounds="0 0 414 896" position="207 448"/>
          <CASDFLayer id="glass_sdf" bounds="0 0 414 896" position="207 448"/>
          <CALayer id="tint" name="Tint" bounds="0 0 414 896" position="207 448">
            <filters><CAFilter filter="displacementMap"/></filters>
          </CALayer>
        </sublayers>
      </CALayer>
    </sublayers>
    <states>
      <LKState name="Locked">
        <elements>
          <LKStateSetValue targetId="glass" keyPath="opacity"><value type="real" value="1"/></LKStateSetValue>
        </elements>
      </LKState>
      <LKState name="Unlock"><elements/></LKState>
    </states>
  </CALayer>
</caml>
"""

BG_RAW = """<?xml version="1.0" encoding="UTF-8"?>
<caml xmlns="http://www.apple.com/CoreAnimation/1.0">
  <CALayer id="__capRootLayer__" name="Root Layer" bounds="0 0 414 896" position="207 448">
    <style>
      <wallpaperPropertyGroups type="NSArray">
        <NSDictionary>
          <image type="null"/>
          <keyPath type="string" value="position.y"/>
          <layerName type="string" value="Hero"/>
          <v_home type="real" value="448"/>
          <v_lock type="real" value="440"/>
          <v_sleep type="real" value="460"/>
          <view type="string" value="Floating"/>
        </NSDictionary>
        <NSDictionary>
          <image type="null"/>
          <keyPath type="string" value="position.x"/>
          <layerName type="string" value="Backdrop"/>
          <v_home type="real" value="207"/>
          <v_lock type="real" value="200"/>
          <v_sleep type="real" value="210"/>
          <view type="string" value="Background"/>
        </NSDictionary>
      </wallpaperPropertyGroups>
      <wallpaperParallaxGroups type="NSArray">
        <NSDictionary>
          <axis type="string" value="y"/>
          <image type="null"/>
          <keyPath type="string" value="position.y"/>
          <layerName type="string" value="Hero"/>
          <mapMaxTo type="real" value="480"/>
          <mapMinTo type="real" value="400"/>
          <title type="string" value="New Gyro Effect"/>
          <view type="string" value="Floating"/>
        </NSDictionary>
        <NSDictionary>
          <axis type="string" value="y"/>
          <image type="null"/>
          <keyPath type="string" value="position.y"/>
          <layerName type="string" value="GyroOnly"/>
          <mapMaxTo type="real" value="120"/>
          <mapMinTo type="real" value="80"/>
          <title type="string" value="New Gyro Effect"/>
          <view type="string" value="Background"/>
        </NSDictionary>
      </wallpaperParallaxGroups>
    </style>
    <sublayers>
      <CALayer id="backdrop" name="Backdrop" bounds="0 0 414 896" position="207 448">
        <contents><CGImage src="bg.png"/></contents>
        <sublayers>
          <CALayer id="gyro" name="GyroOnly" bounds="0 0 100 100" position="207 448"/>
        </sublayers>
      </CALayer>
      <CALayer id="floating" name="FLOATING" bounds="0 0 414 896" position="207 448">
        <sublayers>
          <CALayer id="hero" name="Hero" bounds="0 0 200 200" position="207 448">
            <contents><CGImage src="hero.png"/></contents>
            <filters>
              <CIFilter filter="CISepiaTone"><inputIntensity value="3"/></CIFilter>
            </filters>
            <animations>
              <p type="CAKeyframeAnimation" keyPath="position.y" duration="1">
                <values><real value="0"/><real value="50"/></values>
              </p>
              <animation type="CAKeyframeAnimation" keyPath="contents" duration="2"/>
            </animations>
          </CALayer>
        </sublayers>
      </CALayer>
    </sublayers>
  </CALayer>
</caml>
"""

FLOATING_TEMPLATE = """<?xml version="1.0" encoding="UTF-8"?>
<caml xmlns="http://www.apple.com/CoreAnimation/1.0">
  <CALayer allowsEdgeAntialiasing="1" allowsGroupOpacity="1" bounds="0 0 414 896" contentsFormat="RGBA8" cornerCurve="circular" hidden="0" name="_FLOATING" position="207.000 448.000">
    <sublayers>
      <CALayer allowsEdgeAntialiasing="1" allowsGroupOpacity="1" anchorPoint="0 0" bounds="0 0 0 0" contentsFormat="RGBA8" cornerCurve="circular" name="_CENTER_FLOATING" position="207.000 448.000"/>
    </sublayers>
  </CALayer>
</caml>
"""


def standard_states() -> str:
    return """    <states>
      <LKState name="Locked"><elements/></LKState>
      <LKState name="Unlock"><elements/></LKState>
      <LKState name="Sleep"><elements/></LKState>
    </states>
    <stateTransitions>
      <LKStateTransition fromState="*" toState="Unlock"><elements/></LKStateTransition>
      <LKStateTransition fromState="Unlock" toState="*"><elements/></LKStateTransition>
      <LKStateTransition fromState="*" toState="Locked"><elements/></LKStateTransition>
      <LKStateTransition fromState="Locked" toState="*"><elements/></LKStateTransition>
      <LKStateTransition fromState="*" toState="Sleep"><elements/></LKStateTransition>
      <LKStateTransition fromState="Sleep" toState="*"><elements/></LKStateTransition>
    </stateTransitions>
"""


class Fixture(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.mkdtemp(prefix="tmcaml-test-")
        self.hero = png_bytes(2, 2, (200, 30, 40, 255))
        self.art = png_bytes(2, 2, (30, 200, 40, 128))

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    # ---------------------------------------------------------------- parser
    def test_malformed_fails_closed_and_leaves_file(self) -> None:
        path = os.path.join(self.tmp, "main.caml")
        bad = "<caml><CALayer id=\"root\" bounds=\"0 0 10 10\">"
        write(path, bad)
        r = run("normalize", path)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("ok=0", r.stdout)
        self.assertEqual(open(path).read(), bad)

    def test_oversized_input_rejected(self) -> None:
        path = os.path.join(self.tmp, "big.caml")
        with open(path, "wb") as f:
            f.write(b"<caml>")
            f.seek(33 * 1024 * 1024)
            f.write(b"</caml>")
        r = run("normalize", path)
        self.assertEqual(r.returncode, 1)
        self.assertIn("ok=0", r.stdout)

    def test_unknown_root_rejected(self) -> None:
        path = os.path.join(self.tmp, "weird.caml")
        write(path, "<plist><dict/></plist>")
        r = run("validate", path)
        self.assertEqual(r.returncode, 1)
        self.assertIn("expected caml", r.stdout)

    # --------------------------------------------------------------- classic
    def _classic_fixture(self) -> str:
        ca = os.path.join(self.tmp, "classic", "wallpaper.ca")
        write(os.path.join(ca, "main.caml"), CLASSIC_RAW)
        write(os.path.join(ca, "hero.png"), self.hero)
        return os.path.join(ca, "main.caml")

    def test_classic_raw_fails_then_normalizes(self) -> None:
        caml = self._classic_fixture()
        ca = os.path.dirname(caml)
        before = run("validate", caml, ca)
        self.assertEqual(before.returncode, 1)
        self.assertIn("INVALID", before.stdout)

        r = run("normalize", caml)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("ok=1", r.stdout)
        for step in ("strip-parallax-animations", "rename-p-to-animation",
                     "clamp-sepia", "strip-liquid-glass", "ensure-standard-states"):
            self.assertIn(step, r.stdout)
        after = run("classify", caml, ca)
        self.assertIn("family=classic", after.stdout)
        self.assertIn("layers=5", after.stdout)
        self.assertIn("states=1/1/1", after.stdout)
        self.assertIn("transitions=6", after.stdout)
        self.assertIn("p=0", after.stdout)
        self.assertIn("glass=0/0", after.stdout)
        self.assertIn("disp_anim=0", after.stdout)
        self.assertIn("content_anim=1", after.stdout)
        self.assertIn("anims=2", after.stdout)
        self.assertIn("sepia_oob=0", after.stdout)
        out = open(caml).read()
        self.assertNotIn("<CABackdropLayer", out)
        self.assertNotIn("<CASDFLayer", out)
        self.assertNotIn('keyPath="position.y"', out)
        self.assertNotIn('value="2.5"', out)
        self.assertNotIn('targetId="glass"', out)
        self.assertIn('keyPath="contents"', out)
        self.assertIn('CASpringAnimation', out)
        ok = run("validate", caml, ca)
        self.assertEqual(ok.returncode, 0, ok.stdout)

    def test_classic_idempotent(self) -> None:
        caml = self._classic_fixture()
        self.assertEqual(run("normalize", caml).returncode, 0)
        first = open(caml, "rb").read()
        r = run("normalize", caml)
        self.assertEqual(r.returncode, 0)
        self.assertIn("steps=\n", r.stdout)
        self.assertEqual(open(caml, "rb").read(), first)

    # ------------------------------------------------------------ backport
    def _backport_fixture(self) -> tuple[str, str]:
        bundle = os.path.join(self.tmp, "bundle")
        bg = os.path.join(bundle, "bg.ca")
        fl = os.path.join(bundle, "fl.ca")
        write(os.path.join(bg, "main.caml"), BG_RAW)
        write(os.path.join(bg, "bg.png"), self.hero)
        write(os.path.join(bg, "hero.png"), self.art)
        write(os.path.join(fl, "main.caml"), FLOATING_TEMPLATE)
        return os.path.join(bg, "main.caml"), os.path.join(fl, "main.caml")

    def test_parameterized_raw_fails_then_backports(self) -> None:
        bg, fl = self._backport_fixture()
        raw = run("validate", bg, os.path.dirname(bg))
        self.assertEqual(raw.returncode, 1)
        self.assertIn("unconverted iOS 26 node remains: style", raw.stdout)

        r = run("backport", bg, fl)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("ok=1", r.stdout)
        for step in ("convert-parameterized-ca", "split-floating-plane",
                     "sanitize-floating-plane"):
            self.assertIn(step, r.stdout)

        bg_txt = open(bg).read()
        fl_txt = open(fl).read()
        # Background keeps Backdrop + GyroOnly, loses the whole floating subtree.
        self.assertIn('id="backdrop"', bg_txt)
        self.assertIn('id="gyro"', bg_txt)
        self.assertNotIn('id="floating"', bg_txt)
        self.assertNotIn('id="hero"', bg_txt)
        self.assertNotIn("<style>", bg_txt)
        self.assertNotIn("wallpaperPropertyGroups", bg_txt)
        # Property state values apply when the key has no parallax entry.
        self.assertRegex(bg_txt, r'(?s)<LKState name="Locked">(?:(?!</LKState>).)*targetId="backdrop" keyPath="position.x">(?:(?!</LKState>).)*value="200"')
        # Gyro-only parallax entry generates the midpoint (100) for the background layer.
        self.assertRegex(bg_txt, r'(?s)<LKState name="Locked">(?:(?!</LKState>).)*targetId="gyro" keyPath="position.y">(?:(?!</LKState>).)*value="100"')
        # Floating plane is synthesized in place with its own subtree and states.
        self.assertIn('id="floating"', fl_txt)
        self.assertIn('id="hero"', fl_txt)
        self.assertIn('keyPath="contents"', fl_txt)
        self.assertNotIn('<animation type="CAKeyframeAnimation" keyPath="position.y"', fl_txt)
        self.assertNotIn("<p ", fl_txt)
        self.assertNotIn('value="3"', fl_txt)
        # Parallax midpoint overrides the property state values for the same key.
        self.assertEqual(fl_txt.count('targetId="hero" keyPath="position.y">'), 3)
        for st in ("Locked", "Unlock", "Sleep"):
            self.assertRegex(fl_txt, r'(?s)<LKState name="%s">(?:(?!</LKState>).)*targetId="hero" keyPath="position.y">(?:(?!</LKState>).)*value="440"' % st)
        # Referenced floating asset was copied beside the floating CAML.
        self.assertTrue(os.path.isfile(os.path.join(os.path.dirname(fl), "hero.png")))
        self.assertEqual(run("validate", bg, os.path.dirname(bg)).returncode, 0)
        self.assertEqual(run("validate", fl, os.path.dirname(fl)).returncode, 0)
        bg_stats = run("classify", bg, os.path.dirname(bg)).stdout
        fl_stats = run("classify", fl, os.path.dirname(fl)).stdout
        self.assertIn("family=classic", bg_stats)
        self.assertIn("states=1/1/1", bg_stats)
        self.assertIn("glass=0/0", bg_stats)
        self.assertIn("content_anim=0", bg_stats)
        self.assertIn("states=1/1/1", fl_stats)
        self.assertIn("content_anim=1", fl_stats)
        self.assertIn("missing=0", fl_stats)

    def test_parameterized_idempotent(self) -> None:
        bg, fl = self._backport_fixture()
        self.assertEqual(run("backport", bg, fl).returncode, 0)
        bg1, fl1 = open(bg, "rb").read(), open(fl, "rb").read()
        r = run("backport", bg, fl)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertNotIn("split-floating-plane", r.stdout)
        self.assertEqual(open(bg, "rb").read(), bg1)
        self.assertEqual(open(fl, "rb").read(), fl1)

    def test_backport_rejects_missing_asset_without_writing(self) -> None:
        bg, fl = self._backport_fixture()
        os.remove(os.path.join(os.path.dirname(bg), "hero.png"))
        original_bg = open(bg, "rb").read()
        r = run("backport", bg, fl)
        self.assertEqual(r.returncode, 1)
        self.assertIn("missing referenced asset", r.stdout)
        self.assertEqual(open(bg, "rb").read(), original_bg)
        self.assertEqual(open(fl).read(), FLOATING_TEMPLATE)

    # ------------------------------------------------------------- relocate
    def _relocate_fixture(self) -> tuple[str, str]:
        bundle = os.path.join(self.tmp, "reloc")
        bg = os.path.join(bundle, "bg.ca")
        fl = os.path.join(bundle, "fl.ca")
        write(os.path.join(bg, "main.caml"), f"""<?xml version="1.0" encoding="UTF-8"?>
<caml xmlns="http://www.apple.com/CoreAnimation/1.0">
  <CALayer id="root" name="Root Layer" bounds="0 0 414 896" position="207 448">
    <sublayers>
      <CALayer id="bg" name="Background" bounds="0 0 414 896" position="207 448"/>
    </sublayers>
{standard_states()}  </CALayer>
</caml>
""")
        write(os.path.join(fl, "main.caml"), f"""<?xml version="1.0" encoding="UTF-8"?>
<caml xmlns="http://www.apple.com/CoreAnimation/1.0">
  <CALayer id="root" name="Root Layer" bounds="0 0 414 896" position="207 448">
    <sublayers>
      <CALayer id="opaque" name="Opaque" bounds="0 0 414 896" position="207 448">
        <contents><CGImage src="opaque.png"/></contents>
      </CALayer>
      <CALayer id="solid" name="Solid" bounds="0 0 414 896" position="207 448" backgroundColor="0.2 0.4 0.8 1"/>
      <CALayer id="art" name="Art" bounds="0 0 414 896" position="207 448">
        <contents><CGImage src="art.png"/></contents>
      </CALayer>
    </sublayers>
    <states>
      <LKState name="Locked"><elements>
        <LKStateSetValue targetId="opaque" keyPath="opacity"><value type="real" value="1"/></LKStateSetValue>
        <LKStateSetValue targetId="art" keyPath="opacity"><value type="real" value="1"/></LKStateSetValue>
      </elements></LKState>
      <LKState name="Unlock"><elements>
        <LKStateSetValue targetId="opaque" keyPath="opacity"><value type="real" value="1"/></LKStateSetValue>
      </elements></LKState>
      <LKState name="Sleep"><elements>
        <LKStateSetValue targetId="opaque" keyPath="opacity"><value type="real" value="1"/></LKStateSetValue>
      </elements></LKState>
    </states>
    <stateTransitions>
      <LKStateTransition fromState="*" toState="Unlock"><elements>
        <LKStateTransitionElement targetId="opaque"/>
      </elements></LKStateTransition>
      <LKStateTransition fromState="Unlock" toState="*"><elements/></LKStateTransition>
      <LKStateTransition fromState="*" toState="Locked"><elements/></LKStateTransition>
      <LKStateTransition fromState="Locked" toState="*"><elements/></LKStateTransition>
      <LKStateTransition fromState="*" toState="Sleep"><elements/></LKStateTransition>
      <LKStateTransition fromState="Sleep" toState="*"><elements/></LKStateTransition>
    </stateTransitions>
  </CALayer>
</caml>
""")
        write(os.path.join(fl, "opaque.png"), self.hero)
        write(os.path.join(fl, "art.png"), self.art)
        return os.path.join(bg, "main.caml"), os.path.join(fl, "main.caml")

    def test_relocate_moves_opaque_only_and_carries_state(self) -> None:
        bg, fl = self._relocate_fixture()
        r = run("relocate", fl, bg)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("relocate-opaque-floating", r.stdout)
        bg_txt = open(bg).read()
        fl_txt = open(fl).read()
        self.assertIn('id="opaque"', bg_txt)
        self.assertIn('id="solid"', bg_txt)
        self.assertNotIn('id="art"', bg_txt)
        self.assertIn('id="art"', fl_txt)
        self.assertNotIn('id="opaque"', fl_txt)
        self.assertTrue(os.path.isfile(os.path.join(os.path.dirname(bg), "opaque.png")))
        self.assertRegex(bg_txt, r'(?s)<LKState name="Locked">(?:(?!</LKState>).)*targetId="opaque"')
        self.assertIn('targetId="opaque"', bg_txt.split("<stateTransitions>")[1])
        self.assertNotIn('targetId="opaque"', fl_txt)
        self.assertEqual(run("validate", bg, os.path.dirname(bg)).returncode, 0)
        self.assertEqual(run("validate", fl, os.path.dirname(fl)).returncode, 0)

        bg1, fl1 = open(bg, "rb").read(), open(fl, "rb").read()
        r2 = run("relocate", fl, bg)
        self.assertEqual(r2.returncode, 0, r2.stdout)
        self.assertNotIn("relocate-opaque-floating", r2.stdout)
        self.assertEqual(open(bg, "rb").read(), bg1)
        self.assertEqual(open(fl, "rb").read(), fl1)

    def test_relocate_skips_hidden_in_lock_states(self) -> None:
        bg, fl = self._relocate_fixture()
        txt = open(fl).read()
        # Hide the opaque layer in the Locked state: relocation must leave it.
        txt = txt.replace('<LKState name="Locked"><elements>\n        <LKStateSetValue targetId="opaque" keyPath="opacity"><value type="real" value="1"/></LKStateSetValue>',
                          '<LKState name="Locked"><elements>\n        <LKStateSetValue targetId="opaque" keyPath="opacity"><value type="real" value="0"/></LKStateSetValue>')
        write(fl, txt)
        r = run("relocate", fl, bg)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertNotIn('id="opaque"', open(bg).read())
        self.assertIn('id="opaque"', open(fl).read())


if __name__ == "__main__":
    if not os.path.isfile(TOOL):
        raise SystemExit(f"missing {TOOL}; run tools/tendies-lab/build.sh first")
    unittest.main(verbosity=2)
