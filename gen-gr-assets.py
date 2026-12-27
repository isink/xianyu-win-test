#!/usr/bin/env python3
"""Generate self-drawn brand assets for 数据表格工作台 (Grist workbench).
Motif matches the patched GristLogo.svg: deep-blue rounded square, white
table with blue header band, grey grid lines, one orange cell."""
from PIL import Image, ImageDraw
import os

BLUE = (29, 78, 216, 255)      # #1D4ED8
HEADER = (59, 130, 246, 255)   # #3B82F6
ORANGE = (245, 158, 11, 255)   # #F59E0B
GRID = (148, 163, 184, 255)    # #94A3B8
OUTLINE = (30, 58, 138, 255)   # #1E3A8A
WHITE = (255, 255, 255, 255)


def draw_icon(size):
    """Square app-icon style motif, drawn at 4x and downscaled."""
    s = size * 4
    img = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    m = int(s * 0.04)                      # outer margin
    r = int(s * 0.17)                      # outer corner radius
    d.rounded_rectangle([m, m, s - m, s - m], radius=r, fill=BLUE)
    # white table
    tx0, ty0 = int(s * 0.235), int(s * 0.225)
    tx1, ty1 = int(s * 0.775), int(s * 0.795)
    tr = int(s * 0.06)
    d.rounded_rectangle([tx0, ty0, tx1, ty1], radius=tr, fill=WHITE)
    # header band (top ~1/3 of the table)
    hy = ty0 + (ty1 - ty0) // 3
    d.rectangle([tx0, ty0, tx1, hy], fill=HEADER)
    d.rounded_rectangle([tx0, ty0, tx1, ty0 + tr * 2], radius=tr, fill=HEADER)
    d.rectangle([tx0, hy - 2, tx1, hy], fill=HEADER)
    # orange cell: right column, middle row
    cx0 = tx0 + (tx1 - tx0) * 2 // 3
    ry1 = ty0 + (ty1 - ty0) * 2 // 3
    d.rectangle([cx0, hy, tx1, ry1], fill=ORANGE)
    # grid lines
    lw = max(3, int(s * 0.011))
    for fx in (tx0 + (tx1 - tx0) // 3, tx0 + (tx1 - tx0) * 2 // 3):
        d.line([fx, ty0, fx, ty1], fill=GRID, width=lw)
    for fy in (hy, ry1):
        d.line([tx0, fy, tx1, fy], fill=GRID, width=lw)
    d.rounded_rectangle([tx0, ty0, tx1, ty1], radius=tr, outline=OUTLINE, width=max(3, int(s * 0.012)))
    return img.resize((size, size), Image.LANCZOS)


def wide_lockup(width, height):
    """Icon left-aligned on transparent canvas (form-page logo slot)."""
    img = Image.new("RGBA", (width, height), (0, 0, 0, 0))
    icon = draw_icon(height)
    img.paste(icon, (0, 0), icon)
    return img


def centered(width, height):
    img = Image.new("RGBA", (width, height), (0, 0, 0, 0))
    icon = draw_icon(height)
    img.paste(icon, ((width - height) // 2, 0), icon)
    return img


base = os.path.dirname(os.path.abspath(__file__))
assets = os.path.join(base, "gr-build", "assets")
shell_icons = os.path.join(base, "gr-shell", "src-tauri", "icons")
os.makedirs(assets, exist_ok=True)
os.makedirs(shell_icons, exist_ok=True)

draw_icon(512).save(os.path.join(assets, "favicon.png"))
draw_icon(1024).save(os.path.join(assets, "grist.png"))
centered(600, 349).save(os.path.join(assets, "img-grist.png"))
wide_lockup(250, 88).save(os.path.join(assets, "logo-grist.png"))

icon = draw_icon(512)
icon.save(os.path.join(shell_icons, "icon.png"))
icon.save(os.path.join(shell_icons, "icon.ico"),
          sizes=[(16, 16), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])
print("assets written:", sorted(os.listdir(assets)), sorted(os.listdir(shell_icons)))
