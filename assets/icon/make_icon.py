#!/usr/bin/env python3
"""Draws the Pixe app icon: a 5x7 pixel "P" whose blocks show a pixel sunset.

Run: python3 assets/icon/make_icon.py
Writes pixe.svg next to this file and renders pixe.png (512 px, embedded in
the binary) with rsvg-convert (brew install librsvg).
"""

import math
import os
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))

# macOS icon grid: 1024 canvas, 824 body, 100 margin.
BODY_MIN, BODY_MAX = 100, 924
C = 512

P_GLYPH = ["####.", "#...#", "#...#", "####.", "#....", "#....", "#...."]

# The sunset, in 0..1 over the P's box. Ridges are (x, height) points.
SKY = ["#ff5f9e", "#ff7a7a", "#ff9a5c", "#ffc15c", "#ffe08a"]
SUN, SUN_AT = "#fff1b8", (.86, .25, .13)  # colour; x, y, radius
BACK_HILL, BACK = "#a0549e", [(0, .30), (.3, .42), (.55, .32), (.8, .38), (1, .30)]
FRONT_HILL, FRONT = "#6b3a9e", [(0, .18), (.25, .12), (.5, .2), (.75, .14), (1, .18)]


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


def mix(c1, c2, t):
    a = [int(c1[i:i + 2], 16) for i in (1, 3, 5)]
    b = [int(c2[i:i + 2], 16) for i in (1, 3, 5)]
    return "#" + "".join(f"{round(x + (y - x) * t):02x}" for x, y in zip(a, b))


def ridge(points, u):
    for (u0, h0), (u1, h1) in zip(points, points[1:]):
        if u0 <= u <= u1:
            return h0 + (h1 - h0) * (u - u0) / (u1 - u0)
    return points[-1][1]


def scene(u, v):
    """Colour of the sunset at (u, v), both 0..1."""
    if v > 1 - ridge(FRONT, u):
        return FRONT_HILL
    if v > 1 - ridge(BACK, u):
        return BACK_HILL
    if math.hypot(u - SUN_AT[0], v - SUN_AT[1]) <= SUN_AT[2]:
        return SUN
    t = max(0, min(1, v)) * (len(SKY) - 1)
    i = min(int(t), len(SKY) - 2)
    return mix(SKY[i], SKY[i + 1], t - i)


def sunset_p():
    """Each lit block of the P is a 2x2 window onto the sunset; the rest of the 5x7 grid is dim."""
    pitch, block = 80, 68
    box_x, box_y = C - 5 * pitch / 2, C - 7 * pitch / 2
    x0, y0 = box_x + (pitch - block) / 2, box_y + (pitch - block) / 2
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
                    col = scene((sx + sub / 2 - box_x) / (5 * pitch), (sy + sub / 2 - box_y) / (7 * pitch))
                    cells.append(f'<rect x="{sx}" y="{sy}" width="{sub + 0.5}" height="{sub + 0.5}" fill="{col}"/>')
    lit = "".join(cells)
    return f"""<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
  <defs>
    <path id="sq" d="{squircle_path()}"/>
    <clipPath id="clip"><use href="#sq"/></clipPath>
    <filter id="iconShadow" x="-20%" y="-20%" width="140%" height="140%">
      <feDropShadow dx="0" dy="12" stdDeviation="14" flood-color="#000" flood-opacity="0.32"/>
    </filter>
    <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#1c1a2b"/><stop offset="1" stop-color="#0b0a12"/>
    </linearGradient>
    <clipPath id="p">{"".join(clip)}</clipPath>
    <filter id="glow" x="-30%" y="-30%" width="160%" height="160%"><feGaussianBlur stdDeviation="24"/></filter>
  </defs>
  <use href="#sq" fill="url(#bg)" filter="url(#iconShadow)"/>
  <g clip-path="url(#clip)">
    <g fill="#fff" fill-opacity="0.06">{"".join(dim)}</g>
    <g clip-path="url(#p)" filter="url(#glow)" opacity="0.6">{lit}</g>
    <g clip-path="url(#p)" shape-rendering="crispEdges">{lit}</g>
  </g>
  <use href="#sq" fill="none" stroke="#fff" stroke-opacity="0.10" stroke-width="3"/>
</svg>
"""


if __name__ == "__main__":
    svg, png = os.path.join(HERE, "pixe.svg"), os.path.join(HERE, "pixe.png")
    with open(svg, "w") as f:
        f.write(sunset_p())
    subprocess.run(["rsvg-convert", "-w", "512", "-h", "512", svg, "-o", png], check=True)
    print("wrote", svg, png)
