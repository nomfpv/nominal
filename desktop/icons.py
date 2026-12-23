"""Makes nominal-icons.ttf: the logos of the model makers as characters, in their own colors (COLR). Windows Terminal draws them in
the Nominal profile next to the normal font. Run it again after a change here:

    pip install fonttools skia-pathops && python desktop/icons.py

The shapes are from Lobe Icons (MIT, see THIRD_PARTY.md). The logos belong to their owners.
"""

from pathlib import Path

import pathops
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.cu2quPen import Cu2QuPen
from fontTools.pens.transformPen import TransformPen
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.svgLib.path import parse_path

EM, CELL = 1000, 600  # as wide as a letter of JetBrains Mono: the logo reaches over the space after it
SIZE, LEFT, MIDDLE = 1000, 60, 365  # MIDDLE: half the height of a capital letter
FIRST = 0x10E000  # maki/lua/nominal/shader.lua names them in this order

CLAUDE = "M4.709 15.955l4.72-2.647.08-.23-.08-.128H9.2l-.79-.048-2.698-.073-2.339-.097-2.266-.122-.571-.121L0 11.784l.055-.352.48-.321.686.06 1.52.103 2.278.158 1.652.097 2.449.255h.389l.055-.157-.134-.098-.103-.097-2.358-1.596-2.552-1.688-1.336-.972-.724-.491-.364-.462-.158-1.008.656-.722.881.06.225.061.893.686 1.908 1.476 2.491 1.833.365.304.145-.103.019-.073-.164-.274-1.355-2.446-1.446-2.49-.644-1.032-.17-.619a2.97 2.97 0 01-.104-.729L6.283.134 6.696 0l.996.134.42.364.62 1.414 1.002 2.229 1.555 3.03.456.898.243.832.091.255h.158V9.01l.128-1.706.237-2.095.23-2.695.08-.76.376-.91.747-.492.584.28.48.685-.067.444-.286 1.851-.559 2.903-.364 1.942h.212l.243-.242.985-1.306 1.652-2.064.73-.82.85-.904.547-.431h1.033l.76 1.129-.34 1.166-1.064 1.347-.881 1.142-1.264 1.7-.79 1.36.073.11.188-.02 2.856-.606 1.543-.28 1.841-.315.833.388.091.395-.328.807-1.969.486-2.309.462-3.439.813-.042.03.049.061 1.549.146.662.036h1.622l3.02.225.79.522.474.638-.079.485-1.215.62-1.64-.389-3.829-.91-1.312-.329h-.182v.11l1.093 1.068 2.006 1.81 2.509 2.33.127.578-.322.455-.34-.049-2.205-1.657-.851-.747-1.926-1.62h-.128v.17l.444.649 2.345 3.521.122 1.08-.17.353-.608.213-.668-.122-1.374-1.925-1.415-2.167-1.143-1.943-.14.08-.674 7.254-.316.37-.729.28-.607-.461-.322-.747.322-1.476.389-1.924.315-1.53.286-1.9.17-.632-.012-.042-.14.018-1.434 1.967-2.18 2.945-1.726 1.845-.414.164-.717-.37.067-.662.401-.589 2.388-3.036 1.44-1.882.93-1.086-.006-.158h-.055L4.132 18.56l-1.13.146-.487-.456.061-.746.231-.243 1.908-1.312-.006.006z"
GEMINI = "M20.616 10.835a14.147 14.147 0 01-4.45-3.001 14.111 14.111 0 01-3.678-6.452.503.503 0 00-.975 0 14.134 14.134 0 01-3.679 6.452 14.155 14.155 0 01-4.45 3.001c-.65.28-1.318.505-2.002.678a.502.502 0 000 .975c.684.172 1.35.397 2.002.677a14.147 14.147 0 014.45 3.001 14.112 14.112 0 013.679 6.453.502.502 0 00.975 0c.172-.685.397-1.351.677-2.003a14.145 14.145 0 013.001-4.45 14.113 14.113 0 016.453-3.678.503.503 0 000-.975 13.245 13.245 0 01-2.003-.678z"
DEEPSEEK = "M23.748 4.482c-.254-.124-.364.113-.512.234-.051.039-.094.09-.137.136-.372.397-.806.657-1.373.626-.829-.046-1.537.214-2.163.848-.133-.782-.575-1.248-1.247-1.548-.352-.156-.708-.311-.955-.65-.172-.241-.219-.51-.305-.774-.055-.16-.11-.323-.293-.35-.2-.031-.278.136-.356.276-.313.572-.434 1.202-.422 1.84.027 1.436.633 2.58 1.838 3.393.137.093.172.187.129.323-.082.28-.18.552-.266.833-.055.179-.137.217-.329.14a5.526 5.526 0 01-1.736-1.18c-.857-.828-1.631-1.742-2.597-2.458a11.365 11.365 0 00-.689-.471c-.985-.957.13-1.743.388-1.836.27-.098.093-.432-.779-.428-.872.004-1.67.295-2.687.684a3.055 3.055 0 01-.465.137 9.597 9.597 0 00-2.883-.102c-1.885.21-3.39 1.102-4.497 2.623C.082 8.606-.231 10.684.152 12.85c.403 2.284 1.569 4.175 3.36 5.653 1.858 1.533 3.997 2.284 6.438 2.14 1.482-.085 3.133-.284 4.994-1.86.47.234.962.327 1.78.397.63.059 1.236-.03 1.705-.128.735-.156.684-.837.419-.961-2.155-1.004-1.682-.595-2.113-.926 1.096-1.296 2.746-2.642 3.392-7.003.05-.347.007-.565 0-.845-.004-.17.035-.237.23-.256a4.173 4.173 0 001.545-.475c1.396-.763 1.96-2.015 2.093-3.517.02-.23-.004-.467-.247-.588zM11.581 18c-2.089-1.642-3.102-2.183-3.52-2.16-.392.024-.321.471-.235.763.09.288.207.486.371.739.114.167.192.416-.113.603-.673.416-1.842-.14-1.897-.167-1.361-.802-2.5-1.86-3.301-3.307-.774-1.393-1.224-2.887-1.298-4.482-.02-.386.093-.522.477-.592a4.696 4.696 0 011.529-.039c2.132.312 3.946 1.265 5.468 2.774.868.86 1.525 1.887 2.202 2.891.72 1.066 1.494 2.082 2.48 2.914.348.292.625.514.891.677-.802.09-2.14.11-3.054-.614zm1-6.44a.306.306 0 01.415-.287.302.302 0 01.2.288.306.306 0 01-.31.307.303.303 0 01-.304-.308zm3.11 1.596c-.2.081-.399.151-.59.16a1.245 1.245 0 01-.798-.254c-.274-.23-.47-.358-.552-.758a1.73 1.73 0 01.016-.588c.07-.327-.008-.537-.239-.727-.187-.156-.426-.199-.688-.199a.559.559 0 01-.254-.078c-.11-.054-.2-.19-.114-.358.028-.054.16-.186.192-.21.356-.202.767-.136 1.146.016.352.144.618.408 1.001.782.391.451.462.576.685.914.176.265.336.537.445.848.067.195-.019.354-.25.452z"
ZAI = "M12.105 2L9.927 4.953H.653L2.83 2h9.276zM23.254 19.048L21.078 22h-9.242l2.174-2.952h9.244zM24 2L9.264 22H0L14.736 2H24z"
MISTRAL = [
    ("M3.428 3.4h3.429v3.428H3.428V3.4zm13.714 0h3.43v3.428h-3.43V3.4z", "#FFD700"),
    ("M3.428 6.828h6.857v3.429H3.429V6.828zm10.286 0h6.857v3.429h-6.857V6.828z", "#FFAF00"),
    ("M3.428 10.258h17.144v3.428H3.428v-3.428z", "#FF8205"),
    ("M3.428 13.686h3.429v3.428H3.428v-3.428zm6.858 0h3.429v3.428h-3.429v-3.428zm6.856 0h3.43v3.428h-3.43v-3.428z", "#FA500F"),
    ("M0 17.114h10.286v3.429H0v-3.429zm13.714 0H24v3.429H13.714v-3.429z", "#E10500"),
]

# Its gradient, as in the logo: from, to, color. The color fades out toward the end.
GEMINI_LIGHTS = [((7, 15.5), (11, 12), (8, 185, 98)), ((8, 5.5), (11.5, 11), (249, 69, 67)), ((3.5, 13.5), (9.94, 12.81), (250, 188, 18))]
STEPS = 9


def gemini():
    """In steps, each over everything right of it and below, so that no seams show"""
    layers = []
    for y in range(STEPS):
        for x in range(STEPS):
            left, top, size = 24 * x / STEPS, 24 * y / STEPS, 24 / STEPS
            at, color = (left + size / 2, top + size / 2), (49, 134, 255)
            for a, b, light in GEMINI_LIGHTS:
                d = (b[0] - a[0], b[1] - a[1])
                t = ((at[0] - a[0]) * d[0] + (at[1] - a[1]) * d[1]) / (d[0] ** 2 + d[1] ** 2)
                k = 1 - min(max(t, 0), 1)
                color = tuple(c + (l - c) * k for c, l in zip(color, light))
            layers.append((GEMINI, "#%02x%02x%02x" % tuple(round(c) for c in color), (left, top)))
    return layers


LOGOS = [
    ("claude", [(CLAUDE, "#D97757", None)]),
    ("gemini", gemini()),
    ("deepseek", [(DEEPSEEK, "#4D6BFE", None)]),
    ("mistral", [(d, c, None) for d, c in MISTRAL]),
    ("zai", [(ZAI, "#FFFFFF", None)]),
]


def shape(d, corner=None):
    path = pathops.Path()
    parse_path(d, path.getPen())
    path.simplify(fix_winding=True)
    if corner:
        rest = pathops.Path()
        pen = rest.getPen()
        x, y = corner
        pen.moveTo((x, y)); pen.lineTo((25, y)); pen.lineTo((25, 25)); pen.lineTo((x, 25)); pen.closePath()
        path = pathops.op(path, rest, pathops.PathOp.INTERSECTION)
    return path


def glyph(paths):
    pen = TTGlyphPen(None)
    k = SIZE / 24
    for path in paths:
        path.draw(TransformPen(Cu2QuPen(pen, 0.6, reverse_direction=False), (k, 0, 0, -k, LEFT, MIDDLE + SIZE / 2)))
    return pen.glyph()


def main():
    glyphs, cmap, layers, palette = {".notdef": TTGlyphPen(None).glyph(), "space": TTGlyphPen(None).glyph()}, {0x20: "space"}, {}, []
    for i, (name, parts) in enumerate(LOGOS):
        cmap[FIRST + i] = name
        whole = {d for d, _, _ in parts}
        glyphs[name] = glyph([shape(d) for d in sorted(whole)])
        layers[name] = []
        for n, (d, color, corner) in enumerate(parts):
            g = glyph([shape(d, corner)])
            if not g.numberOfContours:
                continue
            if color not in palette:
                palette.append(color)
            glyphs["%s.%d" % (name, n)] = g
            layers[name].append(("%s.%d" % (name, n), palette.index(color)))
    fb = FontBuilder(EM, isTTF=True)
    fb.setupGlyphOrder(list(glyphs))
    fb.setupCharacterMap(cmap)
    fb.setupGlyf(glyphs)
    fb.setupHorizontalMetrics({n: (CELL, getattr(g, "xMin", 0) or 0) for n, g in glyphs.items()})
    fb.setupHorizontalHeader(ascent=1020, descent=-300)
    names = {"familyName": "Nominal Icons", "styleName": "Regular", "uniqueFontIdentifier": "Nominal Icons 1", "fullName": "Nominal Icons",
             "version": "Version 1.000", "psName": "NominalIcons-Regular"}
    fb.setupNameTable(names)
    fb.setupOS2(sTypoAscender=1020, sTypoDescender=-300, usWinAscent=1020, usWinDescent=300, fsSelection=0x40)
    fb.setupPost(isFixedPitch=1)
    fb.setupCOLR(layers)
    fb.setupCPAL([[tuple(int(c[i:i + 2], 16) / 255 for i in (1, 3, 5)) + (1.0,) for c in palette]])
    fb.font["head"].created = fb.font["head"].modified = 3849984000  # the same file every time
    fb.font.recalcTimestamp = False
    fb.save(Path(__file__).with_name("nominal-icons.ttf"))


if __name__ == "__main__":
    main()
