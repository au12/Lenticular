#!/usr/bin/env python3
"""Draws the Lenticular app icon and the art derived from it.

An isometric stack of photo prints floats over a twilight sky. Every print shows the same
mountain lake at sunset, each frame nudged a little, like the frames of a handheld burst.
The prints are stacked with gaps and taper toward the top, like a lenticular cloud.

Writes:
  Resources/AppIcon.png        1024 px master (the build turns it into AppIcon.icns)
  docs/icon-512.png            512 px for the README
  pkg/resources/background*.png installer backgrounds (light and dark)
  docs/hero.png                README banner

Needs Pillow and numpy:  python3 scripts/make_icon.py
"""
import math
import os
import sys

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SS = 2                      # supersampling factor
S = 1024 * SS               # working canvas


def px(v):
    return int(round(v * SS))


# --------------------------------------------------------------------------- helpers

def vgradient(w, h, stops):
    """Vertical gradient; stops = [(0..1, (r, g, b)), ...]. Returns float32 HxWx3."""
    ys = np.linspace(0.0, 1.0, h)
    out = np.empty((h, w, 3), np.float32)
    xp = [p for p, _ in stops]
    for c in range(3):
        col = np.interp(ys, xp, [s[1][c] for s in stops]).astype(np.float32)
        out[:, :, c] = col[:, None]
    return out


def ridge(n, seed, octaves=7, rough=0.52, sharp=0.6):
    """A mountain ridgeline in [0, 1], n samples."""
    rng = np.random.default_rng(seed)
    x = np.linspace(0.0, 1.0, n)
    smooth = np.zeros(n)
    ridged = np.zeros(n)
    amp, freq = 1.0, 1.6
    for _ in range(octaves):
        p = rng.uniform(0, 2 * math.pi, 3)
        s = np.sin(2 * math.pi * freq * x + p[0]) * 0.65 + np.sin(2 * math.pi * freq * 1.73 * x + p[1]) * 0.35
        smooth += amp * s
        ridged += amp * (1.0 - np.abs(np.sin(math.pi * freq * x + p[2])))
        amp *= rough
        freq *= 2.07
    y = smooth * (1 - sharp) + ridged * sharp
    y -= y.min()
    y /= max(y.max(), 1e-6)
    return y


def soft_ellipse(img_np, cx, cy, rx, ry, color, alpha, blur):
    """Adds a blurred filled ellipse to a float HxWx3 image (in place)."""
    h, w, _ = img_np.shape
    m = Image.new("L", (w, h), 0)
    ImageDraw.Draw(m).ellipse([cx - rx, cy - ry, cx + rx, cy + ry], fill=255)
    m = m.filter(ImageFilter.GaussianBlur(blur))
    a = (np.asarray(m, np.float32) / 255.0)[:, :, None] * alpha
    img_np[:] = img_np * (1 - a) + np.array(color, np.float32)[None, None, :] * a


# --------------------------------------------------------------------------- the landscape

def landscape(w, h, shift=0.0, seed=7):
    """Mountain lake at sunset with a small lenticular cloud. Float RGB 0..255, HxWx3.
    `shift` slides the scene sideways a little (each print is a different burst frame)."""
    big_w = int(w * 1.25)
    off = int((0.10 + shift) * w)
    hz = int(h * 0.64)                                        # horizon / waterline

    sky = vgradient(big_w, h, [(0.00, (28, 42, 112)), (0.22, (78, 70, 164)),
                               (0.42, (226, 118, 126)), (0.54, (255, 164, 108)),
                               (0.64, (255, 214, 148)), (1.0, (255, 214, 148))])
    # sun and its glow
    sx, sy, sr = big_w * 0.64, h * 0.43, w * 0.062
    yy, xx = np.mgrid[0:h, 0:big_w].astype(np.float32)
    d = np.sqrt((xx - sx) ** 2 + ((yy - sy) * 1.15) ** 2)
    glow = np.exp(-(d / (w * 0.30)) ** 2)[:, :, None]
    sky = sky + glow * np.array([70, 48, 18], np.float32) * 0.9
    core = np.clip(1.0 - (d - sr) / (sr * 0.25), 0, 1)[:, :, None]
    sky = sky * (1 - core) + np.array([255, 244, 214], np.float32) * core

    # a little lenticular cloud: stacked lenses lit from below
    for i, (dy, rx, ry, a) in enumerate([(0, 0.17, 0.030, 0.85), (-0.034, 0.13, 0.024, 0.8), (-0.060, 0.085, 0.018, 0.75)]):
        cx, cy = big_w * 0.30, h * (0.25 + dy)
        soft_ellipse(sky, cx, cy + h * 0.008, rx * w, ry * h * 1.4, (255, 170, 160), a * 0.55, w * 0.006)
        soft_ellipse(sky, cx, cy, rx * w, ry * h, (255, 226, 214) if i else (255, 214, 200), a, w * 0.004)

    img = sky.copy()
    # mountain ranges, far to near; atmospheric haze lightens the far ones
    layers = [
        # base, amplitude, body color, rim color (lit by the sun), seed, sharpness, snow
        (hz - h * 0.12, h * 0.22, (150, 96, 150), (255, 178, 156), 11, 0.62, True),
        (hz - h * 0.05, h * 0.15, (92, 56, 118), (196, 110, 128), 23, 0.6, False),
        (hz - h * 0.008, h * 0.085, (40, 28, 70), (92, 52, 96), 37, 0.7, False),
    ]
    for base, amp, col_dark, col_rim, seed_l, sharp, snow in layers:
        r = ridge(big_w, seed + seed_l, sharp=sharp)
        top = base - r * amp
        # shade from a smoothed ridge so the jagged edge does not streak the slopes
        k = np.exp(-np.linspace(-3, 3, 61) ** 2)
        smooth_top = np.convolve(np.pad(top, 30, mode="edge"), k / k.sum(), mode="valid")
        mask = (yy >= top[None, :]) & (yy < hz)
        depth = np.clip((yy - smooth_top[None, :]) / (amp * 0.9), 0, 1)[:, :, None]
        side = np.clip(1.0 - np.abs(xx - sx) / (big_w * 0.6), 0, 1)[:, :, None] ** 1.5
        lit = (1 - depth) * (0.25 + 0.75 * side)
        col = np.array(col_rim, np.float32) * lit + np.array(col_dark, np.float32) * (1 - lit)
        if snow:
            cap = np.clip(((base - amp * 0.62) - smooth_top[None, :]) / (amp * 0.2), 0, 1) * \
                  np.clip(1 - (yy - top[None, :]) / (amp * 0.16), 0, 1)
            col = col * (1 - cap[:, :, None] * 0.75) + np.array([255, 232, 226], np.float32) * cap[:, :, None] * 0.75
        img = np.where(mask[:, :, None], col, img)

    # the lake: a blurred, darkened, rippled reflection
    above = img[:hz][::-1]
    refl = np.zeros_like(img[hz:])
    n = h - hz
    src = above[:n] if above.shape[0] >= n else np.pad(above, ((0, n - above.shape[0]), (0, 0), (0, 0)), mode="edge")
    rows = np.arange(n)
    ripple = (np.sin(rows * 0.9) * 2.5 + np.sin(rows * 0.37) * 1.5).astype(int)
    for i in range(n):
        refl[i] = np.roll(src[i], ripple[i], axis=0)
    refl_img = Image.fromarray(np.clip(refl, 0, 255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(w * 0.004))
    refl = np.asarray(refl_img, np.float32)
    fade = np.linspace(0.9, 0.55, n)[:, None, None]
    refl = refl * fade + np.array([24, 26, 70], np.float32) * (1 - fade)
    # glints from the sun on the water
    gl = np.exp(-((xx[hz:] - sx) / (w * 0.035)) ** 2) * (np.sin(yy[hz:] * 1.7) > 0.55)
    refl += gl[:, :, None] * np.array([120, 90, 40], np.float32)
    img[hz:] = refl
    # dark near shore
    shore = ridge(big_w, seed + 99, octaves=5, rough=0.5, sharp=0.2)
    shore_top = h - h * 0.04 - shore * h * 0.035
    m2 = yy >= shore_top[None, :]
    img = np.where(m2[:, :, None], np.array([24, 22, 44], np.float32), img)

    return np.clip(img[:, off:off + w], 0, 255)


def print_texture(w, h, shift, seed):
    """A photo print: the landscape inside a white border, with a soft gloss."""
    border = int(w * 0.055)
    photo = landscape(w - 2 * border, h - 2 * border, shift=shift, seed=seed)
    tex = np.empty((h, w, 3), np.float32)
    tex[:] = np.array([252, 250, 246], np.float32)
    tex[border:h - border, border:w - border] = photo
    # thin inner shadow line around the photo
    tex[border - 1:border + 1, border:w - border] *= 0.82
    tex[h - border - 1:h - border + 1, border:w - border] *= 0.9
    tex[border:h - border, border - 1:border + 1] *= 0.86
    tex[border:h - border, w - border - 1:w - border + 1] *= 0.9
    # gloss: a faint diagonal sheen
    yy, xx = np.mgrid[0:h, 0:w].astype(np.float32)
    band = np.exp(-(((xx / w) + (yy / h) * 0.9 - 0.62) / 0.16) ** 2)[:, :, None]
    tex = tex + band * 26
    rgba = np.dstack([np.clip(tex, 0, 255), np.full((h, w), 255, np.float32)]).astype(np.uint8)
    return Image.fromarray(rgba, "RGBA")


# --------------------------------------------------------------------------- isometric stack

U = np.array([math.cos(math.radians(30)), math.sin(math.radians(30))])    # plane x axis on screen
V = np.array([-math.cos(math.radians(30)), math.sin(math.radians(30))])   # plane y axis on screen


def plane_matrix(w, h, rot_deg):
    """2x2 matrix taking plane (x, y) (texture-centred, in px) to screen offsets."""
    r = math.radians(rot_deg)
    R = np.array([[math.cos(r), -math.sin(r)], [math.sin(r), math.cos(r)]])
    P = np.column_stack([U, V])            # plane -> screen
    return P @ R


def corners(center, w, h, rot):
    M = plane_matrix(w, h, rot)
    pts = []
    for sx, sy in ((-1, -1), (1, -1), (1, 1), (-1, 1)):
        p = M @ np.array([sx * w / 2, sy * h / 2]) + center
        pts.append((float(p[0]), float(p[1])))
    return pts


def draw_print(canvas, tex, center, w, h, rot, thickness):
    """Projects `tex` (a print) onto the canvas at `center` with plane size w x h."""
    M = plane_matrix(w, h, rot)
    tw, th = tex.size
    # texture px -> plane: x = (tx / tw - .5) * w ; screen = M @ plane + center
    A = M @ np.diag([w / tw, h / th])
    t = center - A @ np.array([tw / 2, th / 2])
    Ainv = np.linalg.inv(A)
    tinv = -Ainv @ t
    data = (Ainv[0, 0], Ainv[0, 1], tinv[0], Ainv[1, 0], Ainv[1, 1], tinv[1])

    cs = corners(center, w, h, rot)
    # paper thickness: the two front edges extruded downward
    edge = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    ed = ImageDraw.Draw(edge)
    lowest = sorted(range(4), key=lambda i: cs[i][1])[-1]
    for nb in ((lowest + 1) % 4, (lowest - 1) % 4):
        a, b = cs[lowest], cs[nb]
        shade = (236, 204, 214, 255) if b[0] < a[0] else (248, 226, 230, 255)   # warm underside light
        ed.polygon([a, b, (b[0], b[1] + thickness), (a[0], a[1] + thickness)], fill=shade)
    canvas.alpha_composite(edge)

    proj = tex.transform(canvas.size, Image.AFFINE, data, resample=Image.BICUBIC, fillcolor=(0, 0, 0, 0))
    canvas.alpha_composite(proj)
    # crisp highlight along the two back edges
    hl = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    hd = ImageDraw.Draw(hl)
    top_i = sorted(range(4), key=lambda i: cs[i][1])[0]
    for nb in ((top_i + 1) % 4, (top_i - 1) % 4):
        hd.line([cs[top_i], cs[nb]], fill=(255, 255, 255, 150), width=max(1, SS))
    canvas.alpha_composite(hl)
    return cs


def poly_mask(size, pts, offset=(0, 0)):
    m = Image.new("L", size, 0)
    ImageDraw.Draw(m).polygon([(x + offset[0], y + offset[1]) for x, y in pts], fill=255)
    return m


def superellipse_mask(size, box, n=5.0):
    x0, y0, x1, y1 = box
    a = (x1 - x0) / 2
    b = (y1 - y0) / 2
    cx, cy = x0 + a, y0 + b
    yy, xx = np.mgrid[0:size, 0:size].astype(np.float32)
    v = np.abs((xx - cx) / a) ** n + np.abs((yy - cy) / b) ** n
    # anti-aliased edge
    edge = np.clip((1.0 - v) * a / 2.0 + 0.5, 0, 1)
    return Image.fromarray((edge * 255).astype(np.uint8), "L")


def render_icon():
    canvas = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    box = (px(100), px(100), px(924), px(924))
    mask = superellipse_mask(S, box)

    # drop shadow under the tile
    sh = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    sh.putalpha(mask.point(lambda v: int(v * 0.42)))
    sh = sh.transform(sh.size, Image.AFFINE, (1, 0, 0, 0, 1, -px(12)))
    sh = sh.filter(ImageFilter.GaussianBlur(px(18)))
    canvas.alpha_composite(sh)

    # twilight sky tile with a warm glow behind the stack
    bg_np = vgradient(S, S, [(0.0, (22, 28, 70)), (0.35, (54, 52, 118)), (0.72, (150, 96, 150)), (1.0, (238, 150, 128))])
    yy, xx = np.mgrid[0:S, 0:S].astype(np.float32)
    g = np.exp(-(((xx - S * 0.5) / (S * 0.36)) ** 2 + ((yy - S * 0.62) / (S * 0.28)) ** 2))[:, :, None]
    bg_np = bg_np + g * np.array([90, 60, 40], np.float32) * 0.85
    # a few faint stars up top
    rng = np.random.default_rng(3)
    for _ in range(38):
        sx_, sy_ = rng.uniform(px(140), px(884)), rng.uniform(px(120), px(380))
        r_ = rng.uniform(0.6, 1.6) * SS
        soft_ellipse(bg_np, sx_, sy_, r_, r_, (255, 248, 235), rng.uniform(0.25, 0.7), 0.6 * SS)
    tile = Image.fromarray(np.clip(bg_np, 0, 255).astype(np.uint8), "RGB").convert("RGBA")
    tile.putalpha(mask)
    canvas.alpha_composite(tile)

    # the stack (bottom to top): plane scale, in-plane rotation, burst shift
    stack = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    W, H = px(430), px(303)
    layers = [(0.80, 3.0, -0.03), (0.95, -2.5, 0.02), (1.00, 2.0, -0.015), (0.95, -1.5, 0.012), (0.86, 0.0, 0.0)]
    gap = px(64)
    base = np.array([S * 0.5, S * 0.5 + px(140)])
    tex_w, tex_h = 900, 634
    prev = None
    for i, (sc, rot, shift) in enumerate(layers):
        center = base - np.array([0, gap * i])
        w, h = W * sc, H * sc
        if prev is not None:
            # shadow of this print falling on the one below it
            pts = corners(center, w, h, rot)
            m = poly_mask((S, S), pts, offset=(px(10), gap * 0.9)).filter(ImageFilter.GaussianBlur(px(16)))
            shadow = Image.new("RGBA", (S, S), (20, 14, 40, 0))
            shadow.putalpha(m.point(lambda v: int(v * 0.42)))
            stack.alpha_composite(shadow)
        else:
            # soft contact glow / shadow beneath the whole stack
            pts = corners(center + np.array([0, px(48)]), w * 1.05, h * 1.05, rot)
            m = poly_mask((S, S), pts).filter(ImageFilter.GaussianBlur(px(30)))
            shadow = Image.new("RGBA", (S, S), (16, 10, 36, 0))
            shadow.putalpha(m.point(lambda v: int(v * 0.5)))
            stack.alpha_composite(shadow)
        # cloud vapour: a soft sunset-lit glow around each print, like the rim of a lenticular cloud
        vap = poly_mask((S, S), corners(center + np.array([0, px(6)]), w * 1.07, h * 1.07, rot)).filter(ImageFilter.GaussianBlur(px(20)))
        glow = Image.new("RGBA", (S, S), (255, 196, 206, 0))
        glow.putalpha(vap.point(lambda v: int(v * 0.30)))
        stack.alpha_composite(glow)
        tex = print_texture(tex_w, tex_h, shift, seed=7)
        draw_print(stack, tex, center, w, h, rot, thickness=px(6))
        prev = center

    canvas.alpha_composite(stack)

    # a soft top highlight on the tile edge
    hi = Image.new("RGBA", (S, S), (255, 255, 255, 0))
    ring = mask.filter(ImageFilter.GaussianBlur(px(2)))
    inner = superellipse_mask(S, (box[0] + px(3), box[1] + px(3), box[2] - px(3), box[3] - px(3)))
    edge = np.clip(np.asarray(ring, np.float32) - np.asarray(inner, np.float32), 0, 255)
    fade = np.clip(1.0 - (np.mgrid[0:S, 0:S][0].astype(np.float32) - px(100)) / px(500), 0, 1)
    hi.putalpha(Image.fromarray((edge * fade * 0.55).astype(np.uint8), "L"))
    canvas.alpha_composite(hi)

    return canvas.resize((1024, 1024), Image.LANCZOS)


def save_derived(icon):
    os.makedirs(os.path.join(ROOT, "Resources"), exist_ok=True)
    os.makedirs(os.path.join(ROOT, "docs"), exist_ok=True)
    os.makedirs(os.path.join(ROOT, "pkg", "resources"), exist_ok=True)
    icon.save(os.path.join(ROOT, "Resources", "AppIcon.png"))
    icon.resize((512, 512), Image.LANCZOS).save(os.path.join(ROOT, "docs", "icon-512.png"))

    # installer backgrounds: the icon in the bottom-left of the step list
    W, H = 1240, 836
    small = icon.resize((236, 236), Image.LANCZOS)
    for name, alpha in (("background.png", 1.0), ("background-dark.png", 0.94)):
        img = Image.new("RGBA", (W, H), (0, 0, 0, 0))
        ic = small.copy()
        if alpha < 1:
            ic.putalpha(ic.split()[3].point(lambda v: int(v * alpha)))
        img.alpha_composite(ic, (52, H - 236 - 44))
        img.save(os.path.join(ROOT, "pkg", "resources", name))

    # README hero: icon + wordmark on a dusk gradient
    HW, HH = 1600, 560
    hero_np = vgradient(HW, HH, [(0.0, (22, 28, 70)), (0.6, (70, 58, 130)), (1.0, (196, 120, 140))])
    hero = Image.fromarray(np.clip(hero_np, 0, 255).astype(np.uint8), "RGB").convert("RGBA")
    big = icon.resize((440, 440), Image.LANCZOS)
    hero.alpha_composite(big, (110, 60))
    d = ImageDraw.Draw(hero)
    font = None
    for path in ("/System/Library/Fonts/SFNS.ttf", "/System/Library/Fonts/Supplemental/Avenir Next.ttc",
                 "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"):
        if os.path.exists(path):
            try:
                from PIL import ImageFont
                font = ImageFont.truetype(path, 118)
                small_font = ImageFont.truetype(path, 36)
                break
            except Exception:
                font = None
    if font is not None:
        d.text((620, 170), "Lenticular", font=font, fill=(255, 255, 255, 255))
        d.text((626, 320), "Handheld super-resolution for Canon RAW", font=small_font, fill=(236, 226, 255, 235))
    hero.convert("RGB").save(os.path.join(ROOT, "docs", "hero.png"), optimize=True)


if __name__ == "__main__":
    icon = render_icon()
    save_derived(icon)
    print("wrote Resources/AppIcon.png, docs/icon-512.png, docs/hero.png, pkg/resources/background*.png")
    sys.exit(0)
