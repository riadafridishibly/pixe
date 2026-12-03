#!/usr/bin/env python3
"""Generate Pixe app icon proposals as SVG (1024x1024, macOS icon grid).

Run: python3 design/icon/make_icons.py
Writes design/icon/svg/*.svg. Open design/icon/index.html to compare.
"""

import colorsys
import math
import os

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "svg")

# macOS icon grid: 1024 canvas, 824 body, 100 margin.
BODY_MIN, BODY_MAX = 100, 924
C = 512


def squircle_path(n=5.0, steps=360):
    a = (BODY_MAX - BODY_MIN) / 2
    pts = []
    for i in range(steps):
        t = 2 * math.pi * i / steps
        ct, st = math.cos(t), math.sin(t)
        x = C + a * math.copysign(abs(ct) ** (2 / n), ct)
        y = C + a * math.copysign(abs(st) ** (2 / n), st)
        pts.append(f"{x:.2f},{y:.2f}")
    return "M" + " L".join(pts) + " Z"


SQ = squircle_path()


def icon(defs, body, bg):
    """bg: fill for the squircle; body: content drawn clipped to it."""
    return f"""<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
  <defs>
    <path id="sq" d="{SQ}"/>
    <clipPath id="clip"><use href="#sq"/></clipPath>
    <filter id="iconShadow" x="-20%" y="-20%" width="140%" height="140%">
      <feDropShadow dx="0" dy="12" stdDeviation="14" flood-color="#000" flood-opacity="0.32"/>
    </filter>
{defs}
  </defs>
  <use href="#sq" fill="{bg}" filter="url(#iconShadow)"/>
  <g clip-path="url(#clip)">
{body}
  </g>
  <use href="#sq" fill="none" stroke="#fff" stroke-opacity="0.10" stroke-width="3"/>
</svg>
"""


def lerp(a, b, t):
    return a + (b - a) * t


def hex2rgb(h):
    h = h.lstrip("#")
    return tuple(int(h[i:i + 2], 16) for i in (0, 2, 4))


def rgb2hex(c):
    return "#" + "".join(f"{max(0, min(255, round(v))):02x}" for v in c)


def mix(c1, c2, t):
    a, b = hex2rgb(c1), hex2rgb(c2)
    return rgb2hex(tuple(lerp(x, y, t) for x, y in zip(a, b)))


def bilinear(tl, tr, bl, br, u, v):
    return mix(mix(tl, tr, u), mix(bl, br, u), v)


PHOTO = {
    "sunset": ("#ffb36b", "#ff4f7b"),
    "ocean": ("#4fd6ff", "#3a5bff"),
    "forest": ("#9af0a8", "#14a37f"),
    "lavender": ("#c79bff", "#6a4dff"),
    "sand": ("#ffe08a", "#ff9f43"),
    "rose": ("#ff9ec4", "#c2457a"),
}


def photo_gradients(prefix="g"):
    out = []
    for name, (a, b) in PHOTO.items():
        out.append(
            f'    <linearGradient id="{prefix}-{name}" x1="0" y1="0" x2="1" y2="1">'
            f'<stop offset="0" stop-color="{a}"/><stop offset="1" stop-color="{b}"/></linearGradient>'
        )
    return "\n".join(out)


# ---------------------------------------------------------------- 01 checker
def checker():
    defs = photo_gradients() + """
    <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#262b3d"/><stop offset="1" stop-color="#0e1018"/>
    </linearGradient>"""
    size, gap, start = 168, 28, 232
    lit = {(0, 1): "sunset", (1, 0): "ocean", (1, 2): "lavender", (2, 1): "forest"}
    body = []
    for r in range(3):
        for c in range(3):
            x, y = start + c * (size + gap), start + r * (size + gap)
            if (r, c) in lit:
                body.append(f'    <rect x="{x}" y="{y}" width="{size}" height="{size}" rx="30" fill="url(#g-{lit[(r, c)]})"/>')
                body.append(f'    <rect x="{x}" y="{y}" width="{size}" height="{size}" rx="30" fill="none" stroke="#fff" stroke-opacity="0.25" stroke-width="3"/>')
            else:
                body.append(f'    <rect x="{x}" y="{y}" width="{size}" height="{size}" rx="30" fill="#fff" fill-opacity="0.07"/>')
    return icon(defs, "\n".join(body), "url(#bg)")


# -------------------------------------------------------------- 02 justified
def justified():
    defs = photo_gradients() + """
    <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#fdfdff"/><stop offset="1" stop-color="#e3e8f2"/>
    </linearGradient>"""
    x0, w, gap, rh = 212, 600, 22, 170
    rows = [
        [(250, "sunset"), (140, "ocean"), (166, "sand")],
        [(150, "forest"), (236, "lavender"), (170, "rose")],
        [(196, "ocean"), (150, "sand"), (210, "sunset")],
    ]
    y = C - (3 * rh + 2 * gap) / 2
    body = []
    for ri, row in enumerate(rows):
        x = x0
        for ci, (tw, g) in enumerate(row):
            body.append(f'    <rect x="{x}" y="{y}" width="{tw}" height="{rh}" rx="22" fill="url(#g-{g})"/>')
            if (ri, ci) == (1, 1):
                o = 13
                body.append(
                    f'    <rect x="{x - o}" y="{y - o}" width="{tw + 2 * o}" height="{rh + 2 * o}" rx="{22 + o}" '
                    f'fill="none" stroke="#2f6bff" stroke-width="10"/>'
                )
            x += tw + gap
        y += rh + gap
    return icon(defs, "\n".join(body), "url(#bg)")


# -------------------------------------------------------- 03 pixel landscape
def pixel_landscape():
    cell, n = 64, 16
    sky = ["#241a52", "#2e1d5e", "#3b2169", "#4e2675", "#652b80", "#7f3186",
           "#9c3a86", "#b9447f", "#d35377", "#e86670", "#f57d67", "#fb965f",
           "#ffad5c", "#ffc35e", "#ffd567", "#ffe073"]
    back = [4, 5, 6, 7, 8, 7, 6, 5, 5, 6, 7, 8, 7, 6, 5, 5]
    front = [3, 3, 4, 5, 4, 3, 3, 3, 3, 4, 4, 3, 2, 2, 3, 3]
    sun_c, sun_r = (10.0, 7.6), 2.6
    body = []
    for r in range(n):
        body.append(f'    <rect x="0" y="{r * cell}" width="1024" height="{cell + 1}" fill="{sky[r]}"/>')
    for r in range(n):
        for c in range(n):
            if math.hypot(c + 0.5 - sun_c[0], r + 0.5 - sun_c[1]) <= sun_r:
                body.append(f'    <rect x="{c * cell}" y="{r * cell}" width="{cell + 1}" height="{cell + 1}" fill="#fff1b8"/>')
    for c, h in enumerate(back):
        body.append(f'    <rect x="{c * cell}" y="{(n - h) * cell}" width="{cell + 1}" height="{h * cell}" fill="#5b2f7d"/>')
    for c, h in enumerate(front):
        body.append(f'    <rect x="{c * cell}" y="{(n - h) * cell}" width="{cell + 1}" height="{h * cell}" fill="#231640"/>')
    return icon("", '  <g shape-rendering="crispEdges">\n' + "\n".join(body) + "\n  </g>", "#241a52")


# ---------------------------------------------------------------- 04 pixel P
def pixel_p():
    glyph = ["####.", "#...#", "#...#", "####.", "#....", "#....", "#...."]
    pitch, block = 80, 68
    x0, y0 = C - 5 * pitch / 2 + (pitch - block) / 2, C - 7 * pitch / 2 + (pitch - block) / 2
    defs = """
    <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#1c1f2b"/><stop offset="1" stop-color="#0b0c12"/>
    </linearGradient>
    <linearGradient id="ink" gradientUnits="userSpaceOnUse" x1="300" y1="220" x2="720" y2="800">
      <stop offset="0" stop-color="#ff6a9a"/><stop offset="0.5" stop-color="#ffb35c"/><stop offset="1" stop-color="#4fd6ff"/>
    </linearGradient>
    <filter id="glow" x="-30%" y="-30%" width="160%" height="160%"><feGaussianBlur stdDeviation="22"/></filter>"""
    lit, dim = [], []
    for r, row in enumerate(glyph):
        for c, ch in enumerate(row):
            x, y = x0 + c * pitch, y0 + r * pitch
            rect = f'<rect x="{x}" y="{y}" width="{block}" height="{block}" rx="14"/>'
            (lit if ch == "#" else dim).append(rect)
    body = (
        '    <g fill="#fff" fill-opacity="0.06">' + "".join(dim) + "</g>\n"
        '    <g fill="url(#ink)" opacity="0.55" filter="url(#glow)">' + "".join(lit) + "</g>\n"
        '    <g fill="url(#ink)">' + "".join(lit) + "</g>"
    )
    return icon(defs, body, "url(#bg)")


# --------------------------------------------------------------- 05 swipe
def swipe():
    defs = photo_gradients() + """
    <linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0" stop-color="#5a8dff"/><stop offset="1" stop-color="#7a3cff"/>
    </linearGradient>
    <linearGradient id="sky" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#ffd59a"/><stop offset="1" stop-color="#ff6f91"/>
    </linearGradient>
    <filter id="card" x="-30%" y="-30%" width="160%" height="160%">
      <feDropShadow dx="0" dy="18" stdDeviation="22" flood-color="#1a0a50" flood-opacity="0.45"/>
    </filter>
    <clipPath id="front"><rect x="292" y="250" width="440" height="560" rx="40"/></clipPath>"""
    card = 'x="292" y="250" width="440" height="560" rx="40"'
    body = f"""    <g transform="rotate(-14 512 530) translate(-70 0)" filter="url(#card)">
      <rect {card} fill="url(#g-ocean)"/>
      <rect {card} fill="#fff" fill-opacity="0.18"/>
    </g>
    <g transform="rotate(14 512 530) translate(70 0)" filter="url(#card)">
      <rect {card} fill="url(#g-forest)"/>
      <rect {card} fill="#fff" fill-opacity="0.18"/>
    </g>
    <g filter="url(#card)">
      <g clip-path="url(#front)">
        <rect {card} fill="url(#sky)"/>
        <circle cx="590" cy="440" r="62" fill="#fff5d6"/>
        <path d="M292 660 L400 520 L470 590 L565 470 L732 640 L732 810 L292 810 Z" fill="#8a4f9e"/>
        <path d="M292 730 L385 645 L470 705 L605 600 L732 700 L732 810 L292 810 Z" fill="#3d2b6b"/>
      </g>
      <rect {card} fill="none" stroke="#fff" stroke-width="12"/>
    </g>"""
    return icon(defs, body, "url(#bg)")


# ---------------------------------------------------------------- 06 loupe
def loupe():
    tl, tr, bl, br = "#ff5f8f", "#ffc14d", "#5b4dff", "#22c8ee"
    lx, ly, lr = 455, 455, 235
    defs = f"""
    <linearGradient id="top" x1="0" y1="0" x2="1" y2="0">
      <stop offset="0" stop-color="{tl}"/><stop offset="1" stop-color="{tr}"/>
    </linearGradient>
    <linearGradient id="bot" x1="0" y1="0" x2="1" y2="0">
      <stop offset="0" stop-color="{bl}"/><stop offset="1" stop-color="{br}"/>
    </linearGradient>
    <linearGradient id="fade" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#fff"/><stop offset="1" stop-color="#000"/>
    </linearGradient>
    <mask id="topMask"><rect x="100" y="100" width="824" height="824" fill="url(#fade)"/></mask>
    <clipPath id="lens"><circle cx="{lx}" cy="{ly}" r="{lr}"/></clipPath>
    <filter id="drop" x="-30%" y="-30%" width="160%" height="160%">
      <feDropShadow dx="0" dy="14" stdDeviation="18" flood-color="#1a1040" flood-opacity="0.40"/>
    </filter>"""
    body = [
        '    <rect x="100" y="100" width="824" height="824" fill="url(#bot)"/>',
        '    <rect x="100" y="100" width="824" height="824" fill="url(#top)" mask="url(#topMask)"/>',
        '    <g clip-path="url(#lens)" shape-rendering="crispEdges">',
    ]
    cell = 94
    gx0, gy0 = lx - lr - 20, ly - lr - 20
    steps = math.ceil((2 * lr + 40) / cell)
    for r in range(steps):
        for c in range(steps):
            x, y = gx0 + c * cell, gy0 + r * cell
            u = (x + cell / 2 - (lx - lr)) / (2 * lr)
            v = (y + cell / 2 - (ly - lr)) / (2 * lr)
            col = bilinear(tl, tr, bl, br, max(0, min(1, u)), max(0, min(1, v)))
            h, l, sat = colorsys.rgb_to_hls(*(ch / 255 for ch in hex2rgb(col)))
            l = max(0.35, min(0.75, l + ((r * 7 + c * 13) % 5 - 2) * 0.035))
            col = rgb2hex(ch * 255 for ch in colorsys.hls_to_rgb(h, l, max(sat, 0.85)))
            body.append(f'      <rect x="{x}" y="{y}" width="{cell}" height="{cell}" fill="{col}" stroke="#000" stroke-opacity="0.18" stroke-width="5"/>')
    body.append("    </g>")
    hx = lx + (lr + 10) * math.cos(math.pi / 4)
    body.append(f"""    <g filter="url(#drop)">
      <rect x="{hx - 6}" y="{hx - 38}" width="250" height="76" rx="38" fill="#fff" transform="rotate(45 {hx} {hx})"/>
      <circle cx="{lx}" cy="{ly}" r="{lr}" fill="none" stroke="#fff" stroke-width="40"/>
    </g>
    <path d="M{lx - lr + 50} {ly - 40} A{lr - 50} {lr - 50} 0 0 1 {lx - 40} {ly - lr + 50}" fill="none" stroke="#fff" stroke-opacity="0.55" stroke-width="18" stroke-linecap="round"/>""")
    return icon(defs, "\n".join(body), "#ffffff")


# ------------------------------------------------------------ 07 viewfinder
def viewfinder():
    defs = """
    <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#1d2029"/><stop offset="1" stop-color="#0a0b0f"/>
    </linearGradient>
    <linearGradient id="px" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0" stop-color="#ffb36b"/><stop offset="0.55" stop-color="#ff4f7b"/><stop offset="1" stop-color="#8a4dff"/>
    </linearGradient>
    <filter id="glow" x="-80%" y="-80%" width="260%" height="260%"><feGaussianBlur stdDeviation="40"/></filter>"""
    lo, hi, arm = 262, 762, 130
    paths = [
        f"M{lo} {lo + arm} V{lo} H{lo + arm}",
        f"M{hi - arm} {lo} H{hi} V{lo + arm}",
        f"M{hi} {hi - arm} V{hi} H{hi - arm}",
        f"M{lo + arm} {hi} H{lo} V{hi - arm}",
    ]
    s = 190
    body = (
        f'    <rect x="{C - s / 2}" y="{C - s / 2}" width="{s}" height="{s}" rx="40" fill="url(#px)" opacity="0.8" filter="url(#glow)"/>\n'
        f'    <rect x="{C - s / 2}" y="{C - s / 2}" width="{s}" height="{s}" rx="40" fill="url(#px)"/>\n'
        '    <g fill="none" stroke="#fff" stroke-width="44" stroke-linecap="round" stroke-linejoin="round">\n'
        + "\n".join(f'      <path d="{p}"/>' for p in paths)
        + "\n    </g>"
    )
    return icon(defs, body, "url(#bg)")


# -------------------------------------------------------------- 08 subpixel
def subpixel():
    defs = """
    <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#16171d"/><stop offset="1" stop-color="#060709"/>
    </linearGradient>
    <filter id="glow" x="-60%" y="-30%" width="220%" height="160%"><feGaussianBlur stdDeviation="30"/></filter>"""
    w, g, h = 84, 24, 300
    trip = 3 * w + 2 * g
    pitch_x, pitch_y = trip + 30, h + 30
    cols = ["#ff3b5c", "#2ee66b", "#3b8bff"]
    dim, lit = [], []
    for j in range(-2, 3):
        for i in range(-2, 3):
            ox = C - trip / 2 + i * pitch_x
            oy = C - h / 2 + j * pitch_y
            for k, col in enumerate(cols):
                rect = f'<rect x="{ox + k * (w + g)}" y="{oy}" width="{w}" height="{h}" rx="{w / 2}" fill="{col}"/>'
                (lit if i == 0 and j == 0 else dim).append(rect)
    body = (
        '    <g opacity="0.08">' + "".join(dim) + "</g>\n"
        '    <g filter="url(#glow)" opacity="0.9">' + "".join(lit) + "</g>\n"
        "    <g>" + "".join(lit) + "</g>"
    )
    return icon(defs, body, "url(#bg)")


# ------------------------------------------- shared pixel sunset (09-11)
P_GLYPH = ["####.", "#...#", "#...#", "####.", "#....", "#....", "#...."]
P_CELLS = {(c, r) for r, row in enumerate(P_GLYPH) for c, ch in enumerate(row) if ch == "#"}
SKY = ["#241a52", "#3b2169", "#652b80", "#9c3a86", "#d35377", "#f57d67", "#ffad5c", "#ffd567"]
SUN, BACK_HILL, FRONT_HILL = "#fff1b8", "#5b2f7d", "#231640"


def ridge(points, u):
    for (u0, h0), (u1, h1) in zip(points, points[1:]):
        if u0 <= u <= u1:
            return lerp(h0, h1, (u - u0) / (u1 - u0))
    return points[-1][1]


def sky_at(v, sky=SKY):
    t = max(0, min(1, v)) * (len(sky) - 1)
    i = min(int(t), len(sky) - 2)
    return mix(sky[i], sky[i + 1], t - i)


def scene(u, v, back, front, sun=None, sky=SKY, hills=(BACK_HILL, FRONT_HILL)):
    """Colour of the sunset scene at (u, v) in 0..1; sun = (u, v, r) or None."""
    if v > 1 - ridge(front, u):
        return hills[1]
    if v > 1 - ridge(back, u):
        return hills[0]
    if sun and math.hypot(u - sun[0], v - sun[1]) <= sun[2]:
        return SUN
    return sky_at(v, sky)


# Ridges for the full-icon scene, kept below the P in 10 and 11.
BACK = [(0, .30), (.14, .40), (.26, .44), (.36, .33), (.50, .28), (.64, .33), (.76, .40), (.90, .36), (1, .30)]
FRONT = [(0, .18), (.18, .27), (.32, .17), (.50, .22), (.63, .29), (.78, .16), (1, .22)]


def sunset_p():
    """09: the pixel P, each block a 2x2 window onto the sunset."""
    pitch, block = 80, 68
    x0, y0 = C - 5 * pitch / 2 + (pitch - block) / 2, C - 7 * pitch / 2 + (pitch - block) / 2
    w, h = 5 * pitch, 7 * pitch
    back = [(0, .30), (.3, .42), (.55, .32), (.8, .38), (1, .30)]
    front = [(0, .18), (.25, .12), (.5, .2), (.75, .14), (1, .18)]
    sun = (.86, .25, .13)
    sky = ["#ff5f9e", "#ff7a7a", "#ff9a5c", "#ffc15c", "#ffe08a"]
    hills = ("#a0549e", "#6b3a9e")
    sub = block / 2
    clip, cells, dim = [], [], []
    for r, row in enumerate(P_GLYPH):
        for c, ch in enumerate(row):
            x, y = x0 + c * pitch, y0 + r * pitch
            rect = f'<rect x="{x}" y="{y}" width="{block}" height="{block}" rx="14"/>'
            if ch != "#":
                dim.append(rect)
                continue
            clip.append(rect)
            for j in range(2):
                for i in range(2):
                    sx, sy = x + i * sub, y + j * sub
                    u = (sx + sub / 2 - (x0 - (pitch - block) / 2)) / w
                    v = (sy + sub / 2 - (y0 - (pitch - block) / 2)) / h
                    col = scene(u, v, back, front, sun, sky, hills)
                    cells.append(f'<rect x="{sx}" y="{sy}" width="{sub + 0.5}" height="{sub + 0.5}" fill="{col}"/>')
    defs = """
    <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#1c1a2b"/><stop offset="1" stop-color="#0b0a12"/>
    </linearGradient>
    <clipPath id="p">""" + "".join(clip) + """</clipPath>
    <filter id="glow" x="-30%" y="-30%" width="160%" height="160%"><feGaussianBlur stdDeviation="24"/></filter>"""
    lit = "".join(cells)
    body = (
        '    <g fill="#fff" fill-opacity="0.06">' + "".join(dim) + "</g>\n"
        f'    <g clip-path="url(#p)" filter="url(#glow)" opacity="0.6">{lit}</g>\n'
        f'    <g clip-path="url(#p)" shape-rendering="crispEdges">{lit}</g>'
    )
    return icon(defs, body, "url(#bg)")


def p_sunrise(led=False):
    """10/11: the landscape, with a pixel P rising in place of the sun.

    The grid is shifted half a cell so the 5-wide P centres on the icon.
    led draws each pixel as a separate rounded tile on a dark board.
    """
    cell, cols, rows = 64, 17, 16
    x0 = -cell / 2
    pc, pr = 6, 3  # P's top-left cell
    tiles, glow = [], []
    gap = 8 if led else 0
    for r in range(rows):
        for c in range(cols):
            x, y = x0 + c * cell, r * cell
            u, v = (x + cell / 2) / 1024, (y + cell / 2) / 1024
            col = scene(u, v, BACK, FRONT)
            is_p = (c - pc, r - pr) in P_CELLS and col == sky_at(v)
            if is_p:
                col = SUN
            if led:
                dim = "" if is_p else ' fill-opacity="0.55"'
                rect = f'<rect x="{x + gap / 2}" y="{y + gap / 2}" width="{cell - gap}" height="{cell - gap}" rx="12" fill="{col}"{dim}/>'
            else:
                rect = f'<rect x="{x}" y="{y}" width="{cell + 1}" height="{cell + 1}" fill="{col}"/>'
            tiles.append(rect)
            if is_p:
                glow.append(rect)
    defs = '    <filter id="glow" x="-30%" y="-30%" width="160%" height="160%"><feGaussianBlur stdDeviation="26"/></filter>'
    render = "" if led else ' shape-rendering="crispEdges"'
    body = (
        f"    <g{render}>" + "".join(tiles) + "</g>\n"
        '    <g filter="url(#glow)" opacity="0.7">' + "".join(glow) + "</g>\n"
        f"    <g{render}>" + "".join(glow) + "</g>"
    )
    return icon(defs, body, "#0c0a14" if led else SKY[0])


def lit_p(muted=0.2, cell=72):
    """12: full LED board of the sunset, muted; the P's cells lit in the scene's own colours.

    The grid is offset so the 5x7 P sits in the centre at any cell size. The scene
    was laid out for 64 px cells and scales with the cell, so the P's cells keep
    their colours.
    """
    k = cell / 64
    gap, radius = 8 * k, 12 * k
    pc = math.ceil((C - 2.5 * cell) / cell)
    pr = math.ceil((C - 3.5 * cell) / cell)
    x0, y0 = C - 2.5 * cell - pc * cell, C - 3.5 * cell - pr * cell
    cols, rows = math.ceil((1024 - x0) / cell), math.ceil((1024 - y0) / cell)
    drop = 96 / 1024  # the 64 px layout's scene sat this far above the centred P
    sky = ["#ff4f9a", "#ff6f7f", "#ff925f", "#ffb84f", "#ffdc7a"]
    hills = ("#b04fb0", "#6e3ab8")
    back = [(0, .36), (.2, .44), (.375, .47), (.5, .36), (.62, .40), (.8, .48), (1, .38)]
    front = [(0, .24), (.18, .30), (.36, .22), (.55, .27), (.75, .20), (1, .26)]
    sun = (.655, .30, .085)
    dim, lit = [], []
    for r in range(rows):
        for c in range(cols):
            x, y = x0 + c * cell + gap / 2, y0 + r * cell + gap / 2
            cx, cy = x0 + (c + .5) * cell, y0 + (r + .5) * cell
            u, v = (C + (cx - C) / k) / 1024, (C + (cy - C) / k) / 1024 - drop
            col = scene(u, v, back, front, sun, sky, hills)
            rect = f'<rect x="{x}" y="{y}" width="{cell - gap}" height="{cell - gap}" rx="{radius}" fill="{col}"/>'
            (lit if (c - pc, r - pr) in P_CELLS else dim).append(rect)
    defs = '    <filter id="glow" x="-30%" y="-30%" width="160%" height="160%"><feGaussianBlur stdDeviation="26"/></filter>'
    body = (
        f'    <g fill-opacity="{muted}">' + "".join(dim) + "</g>\n"
        '    <g filter="url(#glow)" opacity="0.75">' + "".join(lit) + "</g>\n"
        "    <g>" + "".join(lit) + "</g>"
    )
    return icon(defs, body, "#0c0a14")


ICONS = {
    "01-checker": checker,
    "02-justified": justified,
    "03-pixel-landscape": pixel_landscape,
    "04-pixel-p": pixel_p,
    "05-swipe": swipe,
    "06-loupe": loupe,
    "07-viewfinder": viewfinder,
    "08-subpixel": subpixel,
    "09-sunset-p": sunset_p,
    "10-p-sunrise": p_sunrise,
    "11-p-sunrise-led": lambda: p_sunrise(led=True),
    "12-lit-p": lit_p,
}

if __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True)
    for name, fn in ICONS.items():
        with open(os.path.join(OUT, f"{name}.svg"), "w") as f:
            f.write(fn())
        print("wrote", name)
