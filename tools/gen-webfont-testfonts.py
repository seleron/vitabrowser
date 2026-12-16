#!/usr/bin/env python3
# Unit 648: the web-font gate page's fonts (testpages/pages/JS-webfont*),
# tiny faces of rectangles with known advances, so a width in the page says
# which face drew it. Needs fontTools (pip install fonttools).
# Usage: gen-webfont-testfonts.py <testpages/pages>
#   JS-webfont-wide.woff  VBWide: A-Z, one em each
#   JS-webfont-cyr.ttf    VBWide's cyrillic subset: U+0414, never fetched
#   VBIcons: U+E000, one and a half em -- printed as base64 for the page's
#   data: URL (the page embeds it)
#   JS-webfont-var.woff2  VBVar: variable weight (unit 649, below)
import os, sys
# the same bytes on every run: fontTools stamps head.created / modified
# from SOURCE_DATE_EPOCH when it is set
os.environ.setdefault('SOURCE_DATE_EPOCH', '1765843200')	# 2025-12-16
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen

def rect(w, h, x0=50, y0=0):
    p = TTGlyphPen(None)
    p.moveTo((x0, y0)); p.lineTo((x0, h)); p.lineTo((w - x0, h)); p.lineTo((w - x0, y0)); p.closePath()
    return p.glyph()

def build(name, cmap_adv, out_base, flavors):
    fb = FontBuilder(1000, isTTF=True)
    order = ['.notdef', 'space'] + [g for g, _, _ in cmap_adv]
    fb.setupGlyphOrder(order)
    cmap = {0x20: 'space'}
    glyphs = {'.notdef': rect(500, 700), 'space': TTGlyphPen(None).glyph()}
    metrics = {'.notdef': (500, 50), 'space': (250, 0)}
    for g, cp, adv in cmap_adv:
        cmap[cp] = g; glyphs[g] = rect(adv, 700); metrics[g] = (adv, 50)
    fb.setupCharacterMap(cmap)
    fb.setupGlyf(glyphs)
    fb.setupHorizontalMetrics(metrics)
    fb.setupHorizontalHeader(ascent=800, descent=-200)
    fb.setupNameTable({'familyName': name, 'styleName': 'Regular'})
    fb.setupOS2(sTypoAscender=800, sTypoDescender=-200, usWinAscent=800, usWinDescent=200)
    fb.setupPost()
    for fl in flavors:
        fb.font.flavor = None if fl == 'ttf' else fl
        fb.save(f'{out_base}.{fl}')

out = sys.argv[1]
# VBWide: A-Z one em wide each; 'Д' (U+0414) too -- only in the cyrillic face
import base64
build('VBWide', [(f'u{c:04X}', c, 1000) for c in range(0x41, 0x5B)], f'{out}/JS-webfont-wide', ['woff'])
build('VBWideCyr', [('u0414', 0x414, 1000)], f'{out}/JS-webfont-cyr', ['ttf'])
build('VBIcons', [('uniE000', 0xE000, 1500)], f'{out}/JS-webfont-icons', ['woff'])
with open(f'{out}/JS-webfont-icons.woff', 'rb') as fh:
    print(base64.b64encode(fh.read()).decode())
os.remove(f'{out}/JS-webfont-icons.woff')

# Unit 649: JS-webfont-var.woff2, VBVar -- a variable font (wght 100-900,
# default 400) whose 'X' is 0.6 em wide at 100, 1.2 at 400 and 2.2 at 900:
# 24px at weight 400 and 36px at 700 in a 20px line, so the width says
# both that WOFF2 was read (Brotli) and that the weight axis was applied.
# WOFF2 output needs the brotli module (pip install brotli).
from fontTools.designspaceLib import DesignSpaceDocument, AxisDescriptor, SourceDescriptor
from fontTools import varLib
import tempfile

def var_master(path, adv):
    fb = FontBuilder(1000, isTTF=True)
    fb.setupGlyphOrder(['.notdef', 'space', 'X'])
    fb.setupCharacterMap({0x20: 'space', 0x58: 'X'})
    fb.setupGlyf({'.notdef': rect(500, 700), 'space': TTGlyphPen(None).glyph(),
                  'X': rect(adv, 700)})
    fb.setupHorizontalMetrics({'.notdef': (500, 50), 'space': (250, 0), 'X': (adv, 50)})
    fb.setupHorizontalHeader(ascent=800, descent=-200)
    fb.setupNameTable({'familyName': 'VBVar', 'styleName': 'Regular'})
    fb.setupOS2(sTypoAscender=800, sTypoDescender=-200, usWinAscent=800, usWinDescent=200)
    fb.setupPost()
    fb.save(path)

with tempfile.TemporaryDirectory() as tmp:
    ds = DesignSpaceDocument()
    ax = AxisDescriptor()
    ax.tag, ax.name, ax.minimum, ax.default, ax.maximum = 'wght', 'Weight', 100, 400, 900
    ds.addAxis(ax)
    for w, adv in ((100, 600), (400, 1200), (900, 2200)):
        p = f'{tmp}/m{w}.ttf'
        var_master(p, adv)
        src = SourceDescriptor()
        src.path, src.location = p, {'Weight': w}
        ds.addSource(src)
    vf, _, _ = varLib.build(ds)
    vf.flavor = 'woff2'
    vf.save(f'{out}/JS-webfont-var.woff2')
