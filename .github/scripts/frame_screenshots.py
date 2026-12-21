#!/usr/bin/env python3
"""Turn the app pages drawn by tool/screenshot_test.dart into store images.

Every page gets a headline, a subtitle, the app logo and a colour gradient that flows through
the whole set. Normally run by tool/screenshots.sh; on its own:

    python .github/scripts/frame_screenshots.py screenshots/en
    python .github/scripts/frame_screenshots.py screenshots/de

Input is "<device>_<page>.png". German captions are used for a folder named "de", English ones
otherwise. Output goes to <folder>/framed/<spec>/<number>_<page>.png at the exact pixel size of
each store slot (RGB, no alpha), numbered in upload order:

    appstore_iphone_6_3   1206 x 2622   required (Dynamic Island, medium display)
    appstore_iphone_6_9   1320 x 2868   optional (Dynamic Island, large display)
    appstore_ipad_13      2064 x 2752   required, as the app runs on iPad
    playstore_phone       1080 x 1920   required, 2 to 8
    playstore_tablet      1440 x 2560   7" and 10" slots, at least 4

Also written: <folder>/framed/playstore_feature_graphic.png (1024 x 500, required) and
screenshots/playstore_icon.png (512 x 512, required).
"""

import os
import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont

# Where the app logo lives, relative to the repo root (two levels up from here).
REPO_ROOT = Path(__file__).resolve().parents[2]
APP_NAME = "Voice Message Transcriber"
LOGO_PATH = REPO_ROOT / "assets" / "icon" / "logo_transparent.png"

# Colours of the gradient's corners, from the app icon (plum to pink):
# top-left, top-right, bottom-left, bottom-right.
MESH_CORNERS = (
    (50, 27, 35),
    (112, 54, 78),
    (128, 62, 90),
    (222, 150, 176),
)
# Soft palette blobs layered on top of the bilinear blend for an organic,
# mesh-like wobble. Each is (colour, centre_x, centre_y, radius, strength) in
# fractions of the full gradient strip.
MESH_BLOBS = (
    ((150, 76, 106), 0.20, 0.75, 0.45, 0.45),
    ((236, 179, 199), 0.90, 0.90, 0.45, 0.35),
    ((86, 42, 62), 0.60, 0.25, 0.50, 0.40),
)
# Dark wash over the whole canvas.
DARK_WASH = 0.06

# The pages in upload order.
PAGE_ORDER = ["transcript", "private", "start", "models"]

# Headline and subtitle per page. Pages without a caption are not framed.
CAPTIONS = {
    "transcript": (
        "Read your voice messages",
        "Follow along word by word, or tap a word to hear it.",
    ),
    "private": (
        "Stays on your device",
        "Transcription works offline. No account, no cloud, no tracking.",
    ),
    "start": (
        "Share a voice message from any app",
        "Or open an audio file from your phone.",
    ),
    "models": (
        "Quick or thorough",
        "Choose the speech model that suits you, with up to 25 languages.",
    ),
}
CAPTIONS_DE = {
    "transcript": (
        "Sprachnachrichten lesen",
        "Wort für Wort mitlesen oder ein Wort antippen, um es zu hören.",
    ),
    "private": (
        "Bleibt auf deinem Gerät",
        "Funktioniert offline. Kein Konto, keine Cloud, kein Tracking.",
    ),
    "start": (
        "Sprachnachricht aus jeder App teilen",
        "Oder eine Audiodatei vom Handy öffnen.",
    ),
    "models": (
        "Schnell oder gründlich",
        "Wähle das passende Sprachmodell, mit bis zu 25 Sprachen.",
    ),
}
TAGLINE = {"en": "Voice messages as text, right on your device", "de": "Sprachnachrichten als Text, direkt auf deinem Gerät"}

# Output targets: name -> (width, height, source device).
SPECS = [
    ("appstore_iphone_6_3", 1206, 2622, "iphone"),
    ("appstore_iphone_6_9", 1320, 2868, "iphone"),
    ("appstore_ipad_13", 2064, 2752, "ipad"),
    ("playstore_phone", 1080, 1920, "phone"),
    ("playstore_tablet", 1440, 2560, "tablet"),
]

# Per-page layout: tilt in degrees, caption position, text/image alignment.
# Tilts are gentle and one screen stays straight so the set doesn't feel busy.
LAYOUTS = [
    {"tilt": -2.5, "caption": "top", "align": "left"},
    {"tilt": 2.5, "caption": "bottom", "align": "right"},
    {"tilt": -2.5, "caption": "bottom", "align": "left"},
    {"tilt": 0, "caption": "top", "align": "center"},
]

# Poppins, downloaded by tool/screenshots.sh into FONT_DIR.
_FONT_DIR = Path(os.environ.get("FONT_DIR", "/usr/share/fonts/truetype/google-fonts"))
_FONTS = {
    "bold": _FONT_DIR / "Poppins-Bold.ttf",
    "medium": _FONT_DIR / "Poppins-Medium.ttf",
    "regular": _FONT_DIR / "Poppins-Regular.ttf",
}


# Used when Poppins is missing. DejaVu ships on Ubuntu and has umlauts, which
# Pillow's built-in font draws as boxes ("m☐glich").
_FALLBACK_FONTS = {
    "bold": Path("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"),
    "medium": Path("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"),
    "regular": Path("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"),
}


def _font(weight, size):
    for fonts in (_FONTS, _FALLBACK_FONTS):
        path = fonts.get(weight)
        if path and path.exists():
            return ImageFont.truetype(str(path), size)
    return ImageFont.load_default(size)


def _page_of(stem):
    return stem.split("_", 1)[1] if "_" in stem else stem


def _device_of(stem):
    return stem.split("_", 1)[0] if "_" in stem else stem


# --- gradient ---------------------------------------------------------------

def _smoothstep(t):
    return t * t * (3 - 2 * t)


def _mesh_strip(width, height):
    """Continuous four-colour mesh gradient as an (H, W, 3) float array."""
    xs = _smoothstep(np.linspace(0, 1, width))[None, :, None]
    ys = _smoothstep(np.linspace(0, 1, height))[:, None, None]
    tl, tr, bl, br = (np.array(c, float) for c in MESH_CORNERS)
    top = tl * (1 - xs) + tr * xs
    bot = bl * (1 - xs) + br * xs
    grid = top * (1 - ys) + bot * ys

    gx = np.linspace(0, 1, width)[None, :]
    gy = np.linspace(0, 1, height)[:, None]
    for colour, cx, cy, radius, strength in MESH_BLOBS:
        d2 = ((gx - cx) ** 2 + (gy - cy) ** 2) / (radius ** 2)
        w = np.exp(-d2)[..., None] * strength
        grid = grid * (1 - w) + np.array(colour, float) * w

    return np.clip(grid, 0, 255)


# --- screenshot styling -----------------------------------------------------

def _rounded(img, radius):
    mask = Image.new("L", img.size, 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, img.size[0], img.size[1]], radius, fill=255)
    out = img.convert("RGBA")
    out.putalpha(mask)
    return out


def _prepare_shot(src):
    shot = Image.open(src).convert("RGBA")
    return _rounded(shot, round(shot.size[0] * 0.05))


# --- text -------------------------------------------------------------------

def _wrap(draw, text, font, max_w):
    words = text.split()
    lines, line = [], ""
    for word in words:
        trial = f"{line} {word}".strip()
        if draw.textlength(trial, font=font) <= max_w or not line:
            line = trial
        else:
            lines.append(line)
            line = word
    if line:
        lines.append(line)
    return lines


def _draw_lines(canvas, lines, font, top, align, box_left, box_right, fill, line_gap):
    """Draw centre/left/right aligned lines (no shadow). Returns bottom y."""
    draw = ImageDraw.Draw(canvas)
    asc, desc = font.getmetrics()
    line_h = asc + desc + line_gap
    y = top
    for line in lines:
        w = draw.textlength(line, font=font)
        x = box_left if align == "left" else (box_right - w if align == "right" else (box_left + box_right - w) / 2)
        draw.text((x, y), line, font=font, fill=fill)
        y += line_h
    return y


def _apply_scrim(canvas, width, height, ramps):
    """Darken vertical bands behind text for contrast (a smooth wash, not a
    per-glyph shadow). Each ramp is (y0, y1, alpha0, alpha1) in pixels/0-1."""
    col = np.zeros(height, float)
    for y0, y1, a0, a1 in ramps:
        y0, y1 = max(0, int(y0)), min(height, int(y1))
        if y1 > y0:
            col[y0:y1] = np.maximum(col[y0:y1], np.linspace(a0, a1, y1 - y0))
    alpha = np.repeat((col * 255).astype("uint8")[:, None], width, axis=1)
    layer = Image.new("RGBA", (width, height), (0, 0, 0, 0))
    layer.putalpha(Image.fromarray(alpha, "L"))
    canvas.alpha_composite(layer)


def _scaled(img, height):
    return img.resize((round(img.width * height / img.height), height), Image.LANCZOS)


def _logo_row(canvas, width, top, logo):
    """Centre the logo icon + wordmark near the top. Returns bottom y."""
    draw = ImageDraw.Draw(canvas)
    icon_h = round(width * 0.052)
    font = _font("bold", round(width * 0.042))
    text = APP_NAME
    text_w = draw.textlength(text, font=font)
    gap = round(width * 0.018)
    icon = _scaled(logo, icon_h)
    total = icon.width + gap + text_w
    x = (width - total) / 2
    asc, desc = font.getmetrics()
    canvas.alpha_composite(icon, (round(x), round(top + (asc + desc - icon_h) / 2)))
    x += icon.width + gap
    draw.text((x, top), text, font=font, fill="white")
    return top + asc + desc


# --- composition ------------------------------------------------------------

def _caption_metrics(canvas, width, page, max_w, gap):
    draw = ImageDraw.Draw(canvas)
    headline, subtitle = CAPTIONS[page]
    hf = _font("bold", round(width * 0.072))
    sf = _font("medium", round(width * 0.036))
    hlines = _wrap(draw, headline, hf, max_w)
    slines = _wrap(draw, subtitle, sf, max_w) if subtitle else []
    ha = sum(hf.getmetrics()) + round(width * 0.012)
    sa = sum(sf.getmetrics()) + round(width * 0.010)
    h = len(hlines) * ha
    if slines:
        h += gap + len(slines) * sa
    return h, hlines, slines, hf, sf


def _compose(page, shot, gradient_slice, width, height, layout, logo):
    canvas = Image.fromarray(gradient_slice.astype("uint8"), "RGB").convert("RGBA")
    canvas.alpha_composite(Image.new("RGBA", (width, height), (0, 0, 0, round(255 * DARK_WASH))))

    margin = round(width * 0.07)
    align = layout["align"]
    box_left, box_right = margin, width - margin
    text_max_w = (box_right - box_left) if align == "center" else round(width * 0.78)

    logo_top = round(height * 0.035)
    logo_font = _font("bold", round(width * 0.042))
    logo_bottom = logo_top + sum(logo_font.getmetrics())
    content_top = logo_bottom + round(height * 0.02)

    cap_gap = round(width * 0.02)
    cap_h, hlines, slines, hf, sf = _caption_metrics(canvas, width, page, text_max_w, cap_gap)

    if layout["caption"] == "top":
        cap_top = content_top
        region_top = cap_top + cap_h + round(height * 0.03)
        region_bottom = height - round(height * 0.045)
    else:
        region_top = content_top + round(height * 0.01)
        cap_top = height - round(height * 0.05) - cap_h
        region_bottom = cap_top - round(height * 0.03)

    # Contrast scrim: a soft top band for the logo (+ top caption) and a bottom
    # band when the caption sits low. Peaks where the text is, fades to nothing.
    ramps = [(0, height * 0.16, 0.34, 0.0)]
    if layout["caption"] == "top":
        ramps.append((0, cap_top + cap_h + height * 0.06, 0.44, 0.0))
    else:
        ramps.append((cap_top - height * 0.07, height, 0.0, 0.46))
    _apply_scrim(canvas, width, height, ramps)

    region_h = max(1, region_bottom - region_top)
    scale = min(region_h * 0.97 / shot.height, (width * 0.82) / shot.width)
    dev = shot.resize((max(1, round(shot.width * scale)), max(1, round(shot.height * scale))))
    radius = round(dev.width * 0.05)

    smask = Image.new("L", dev.size, 0)
    ImageDraw.Draw(smask).rounded_rectangle([0, 0, dev.width, dev.height], radius, fill=130)
    shadow_src = Image.new("RGBA", dev.size, (0, 0, 0, 255))
    shadow_src.putalpha(smask)
    shadow_rot = shadow_src.rotate(layout["tilt"], expand=True, resample=Image.BICUBIC)
    dev_rot = dev.rotate(layout["tilt"], expand=True, resample=Image.BICUBIC)

    fit = min(1.0, (width * 0.86) / dev_rot.width, region_h / dev_rot.height)
    if fit < 1.0:
        dev_rot = dev_rot.resize((round(dev_rot.width * fit), round(dev_rot.height * fit)))
        shadow_rot = shadow_rot.resize(dev_rot.size)

    nudge = {"left": 0.06, "right": -0.06, "center": 0.0}[align] * width
    dev_x = round(width / 2 + nudge - dev_rot.width / 2)
    dev_y = round(region_top + (region_h - dev_rot.height) / 2)

    shadow = Image.new("RGBA", (width, height), (0, 0, 0, 0))
    shadow.alpha_composite(shadow_rot, (dev_x, dev_y + round(width * 0.02)))
    shadow = shadow.filter(ImageFilter.GaussianBlur(round(width * 0.022)))
    canvas.alpha_composite(shadow)
    canvas.alpha_composite(dev_rot, (dev_x, dev_y))

    _logo_row(canvas, width, logo_top, logo)
    y = _draw_lines(canvas, hlines, hf, cap_top, align, box_left, box_right, "white", round(width * 0.012))
    if slines:
        _draw_lines(canvas, slines, sf, y + cap_gap, align, box_left, box_right, "white", round(width * 0.010))

    return canvas.convert("RGB")


# --- driver -----------------------------------------------------------------

def _feature_graphic(dst, lang, logo):
    """Google Play's 1024 x 500 banner. Content stays clear of the edges, which get cut off."""
    width, height = 1024, 500
    canvas = Image.fromarray(_mesh_strip(width, height).astype("uint8"), "RGB").convert("RGBA")
    icon = _scaled(logo, 140)
    canvas.alpha_composite(icon, (90, (height - 140) // 2))
    draw = ImageDraw.Draw(canvas)
    left, right = 330, width - 80
    title, sub = _font("bold", 58), _font("medium", 27)
    lines = _wrap(draw, APP_NAME, title, right - left)
    sub_lines = _wrap(draw, TAGLINE[lang], sub, right - left)
    title_h, sub_h = sum(title.getmetrics()) - 8, sum(sub.getmetrics())
    y = (height - len(lines) * title_h - 18 - len(sub_lines) * sub_h) // 2
    y = _draw_lines(canvas, lines, title, y, "left", left, right, "white", -8)
    _draw_lines(canvas, sub_lines, sub, y + 18, "left", left, right, "white", 0)
    canvas.convert("RGB").save(dst, "PNG")


def main():
    global CAPTIONS
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("screenshots")
    lang = "de" if root.name == "de" else "en"
    if lang == "de":
        CAPTIONS = CAPTIONS_DE
    out = root / "framed"
    sources = [
        p for p in sorted(root.glob("*.png"))
        if p.parent == root and _page_of(p.stem) in CAPTIONS
    ]
    if not sources:
        sys.exit(f"No screenshots found in {root}")

    logo = Image.open(LOGO_PATH).convert("RGBA")
    logo = logo.crop(logo.getchannel("A").getbbox())  # the file has wide empty margins
    out.mkdir(parents=True, exist_ok=True)
    _feature_graphic(out / "playstore_feature_graphic.png", lang, logo)
    icon = Image.open(REPO_ROOT / "assets" / "icon" / "logo.png").convert("RGBA")
    icon.resize((512, 512), Image.LANCZOS).save(root.parent / "playstore_icon.png")

    by_device = {}
    for p in sources:
        by_device.setdefault(_device_of(p.stem), []).append(p)
    for files in by_device.values():
        files.sort(key=lambda p: PAGE_ORDER.index(_page_of(p.stem))
                   if _page_of(p.stem) in PAGE_ORDER else len(PAGE_ORDER))

    for name, w, h, device in SPECS:
        files = by_device.get(device, [])
        if not files:
            continue
        strip = _mesh_strip(w * len(files), h)
        for i, src in enumerate(files):
            page = _page_of(src.stem)
            layout = LAYOUTS[i % len(LAYOUTS)]
            shot = _prepare_shot(src)
            grad = strip[:, i * w:(i + 1) * w, :]
            img = _compose(page, shot, grad, w, h, layout, logo)
            dst = out / name / f"{i + 1}_{page}.png"
            dst.parent.mkdir(parents=True, exist_ok=True)
            img.save(dst, "PNG")
            print("framed", src.name, "->", dst.relative_to(root), img.size)


if __name__ == "__main__":
    main()
