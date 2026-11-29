#!/usr/bin/env python3
"""Draw the launcher icon and the Android TV banner from web/tv/public/icon.svg's design.

Needs Pillow. Run from anywhere; writes into android/app/src/main/res.
"""
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

RES = Path(__file__).resolve().parent.parent / "app/src/main/res"
FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"
TOP, BOTTOM = (0x1A, 0x6F, 0xC4), (0x08, 0x3A, 0x80)
YELLOW_TOP, YELLOW_BOTTOM = (0xFF, 0xDC, 0x3E), (0xE7, 0xA5, 0x00)
DOTS = [(0xE8, 0x39, 0x2F), (0x57, 0xB9, 0x47), (0xF2, 0xC3, 0x1D), (0x3F, 0x6F, 0xE0)]


def gradient(size, top, bottom):
    w, h = size
    img = Image.new("RGB", size)
    px = img.load()
    for y in range(h):
        t = y / max(1, h - 1)
        c = tuple(round(a + (b - a) * t) for a, b in zip(top, bottom))
        for x in range(w):
            px[x, y] = c
    return img


def mark(draw, img, ox, oy, s):
    """The TV-with-play-button mark in a 512-unit box at (ox, oy), scale s."""
    def r(v): return round(v * s)
    draw.rounded_rectangle([ox + r(112), oy + r(128), ox + r(400), oy + r(328)], radius=r(14),
                           fill=(0x0A, 0x3F, 0x87), outline=(0xA8, 0xD4, 0xFF), width=max(1, r(14)))
    tri = gradient((r(80), r(92)), YELLOW_TOP, YELLOW_BOTTOM)
    mask = Image.new("L", tri.size, 0)
    ImageDraw.Draw(mask).polygon([(0, 0), (r(80), r(46)), (0, r(92))], fill=255)
    img.paste(tri, (ox + r(222), oy + r(182)), mask)
    for i, colour in enumerate(DOTS):
        cx, cy, rad = ox + r(188 + 46 * i), oy + r(384), r(16)
        draw.ellipse([cx - rad, cy - rad, cx + rad, cy + rad], fill=colour)


def icon(px):
    big = px * 4
    img = Image.new("RGBA", (big, big), (0, 0, 0, 0))
    bg = gradient((big, big), TOP, BOTTOM)
    mask = Image.new("L", (big, big), 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, big - 1, big - 1], radius=round(big * 112 / 512), fill=255)
    img.paste(bg, (0, 0), mask)
    mark(ImageDraw.Draw(img), img, 0, 0, big / 512)
    return img.resize((px, px), Image.LANCZOS)


def banner(w, h):
    k = 4
    W, H = w * k, h * k
    img = gradient((W, H), TOP, BOTTOM).convert("RGBA")
    draw = ImageDraw.Draw(img)
    s = H * 0.78 / 512
    mark(draw, img, round(-0.02 * H), round(H * 0.5 - 256 * s + 10 * s), s)
    font = ImageFont.truetype(FONT, round(H * 0.165))
    small = ImageFont.truetype(FONT, round(H * 0.165))
    x = round(W * 0.355)
    y = round(H * 0.385)
    draw.text((x, y), "DVBZig", font=font, fill=(255, 255, 255))
    tw = draw.textlength("DVBZig", font=font)
    draw.text((x + tw + H * 0.05, y), "TV", font=small, fill=YELLOW_TOP)
    return img.resize((w, h), Image.LANCZOS)


for folder, px in {"mipmap-mdpi": 48, "mipmap-hdpi": 72, "mipmap-xhdpi": 96, "mipmap-xxhdpi": 144, "mipmap-xxxhdpi": 192}.items():
    (RES / folder).mkdir(parents=True, exist_ok=True)
    icon(px).save(RES / folder / "ic_launcher.png")
(RES / "drawable-xhdpi").mkdir(parents=True, exist_ok=True)
banner(320, 180).save(RES / "drawable-xhdpi" / "banner.png")
print("icons written to", RES)
