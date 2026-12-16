#!/usr/bin/env python3
# Unit 648: the web-font gate page's fonts (testpages/pages/JS-webfont*),
# tiny faces of rectangles with known advances, so a width in the page says
# which face drew it. Needs fontTools (pip install fonttools).
# Usage: gen-webfont-testfonts.py <testpages/pages>
#   JS-webfont-wide.woff  VBWide: A-Z, one em each
#   JS-webfont-cyr.ttf    VBWide's cyrillic subset: U+0414, never fetched
#   VBIcons: U+E000, one and a half em -- printed as base64 for the page's
#   data: URL (the page embeds it)
import sys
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
import base64, os
build('VBWide', [(f'u{c:04X}', c, 1000) for c in range(0x41, 0x5B)], f'{out}/JS-webfont-wide', ['woff'])
build('VBWideCyr', [('u0414', 0x414, 1000)], f'{out}/JS-webfont-cyr', ['ttf'])
build('VBIcons', [('uniE000', 0xE000, 1500)], f'{out}/JS-webfont-icons', ['woff'])
with open(f'{out}/JS-webfont-icons.woff', 'rb') as fh:
    print(base64.b64encode(fh.read()).decode())
os.remove(f'{out}/JS-webfont-icons.woff')
