"""Educational visual generator. Pillow renders slides/diagrams/code/terminal/quiz as 1920x1080 PNG (also used
as the fallback video engine's frames); diagrams additionally export SVG for reuse in Remotion/HTML."""
import platform
import re
from functools import lru_cache
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont, ImageOps

from app.schemas.content import Scene
from app.services import mermaid_lite

W, H = 1920, 1080
BG, PANEL, FG, MUTED, ACCENT, WARN = "#0d0b1a", "#17132b", "#f8f7ff", "#a59cc9", "#a78bfa", "#ff7ac6"
LIME = "#bef264"  # fresh highlight for ticks / dots / terminal prompts
VIOLET, PINK = (139, 92, 246), (255, 122, 198)

# (path, ttc index): Avenir Next gives the rounded, friendly-modern look; the rest are cross-platform fallbacks.
_SANS = [("/System/Library/Fonts/Avenir Next.ttc", 5), "/System/Library/Fonts/Helvetica.ttc", "/System/Library/Fonts/Supplemental/Arial.ttf",
         "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", "/usr/share/fonts/dejavu/DejaVuSans.ttf"]
_SANS_B = [("/System/Library/Fonts/Avenir Next.ttc", 8), "/System/Library/Fonts/Supplemental/Arial Bold.ttf", "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"]
_MONO = ["/System/Library/Fonts/Menlo.ttc", "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf", "/System/Library/Fonts/Courier.ttc"]


def font(size: int, mono=False, bold=False) -> ImageFont.FreeTypeFont:
    for p in (_MONO if mono else (_SANS_B + _SANS if bold else _SANS)):
        path, idx = p if isinstance(p, tuple) else (p, 0)
        if Path(path).exists():
            try:
                return ImageFont.truetype(path, size, index=idx)
            except OSError:
                continue
    return ImageFont.load_default(size)


def wrap(draw, text, fnt, max_w):
    lines = []
    for para in text.split("\n"):
        cur = ""
        for w in para.split(" "):
            t = (cur + " " + w).strip()
            if draw.textlength(t, font=fnt) <= max_w:
                cur = t
            else:
                lines.append(cur)
                cur = w
        lines.append(cur)
    return lines


def _aurora(w: int, h: int, blobs, base=(13, 11, 26), blur: float = 0.14, grain: int = 7) -> Image.Image:
    """Dark ink canvas with soft blurred colour blobs (aurora / mesh-gradient look) and a touch of film grain."""
    img = Image.new("RGB", (w, h), base)
    layer = Image.new("RGB", (w, h), base)
    d = ImageDraw.Draw(layer)
    for cx, cy, r, col in blobs:
        d.ellipse([w * cx - w * r, h * cy - w * r, w * cx + w * r, h * cy + w * r], fill=col)
    layer = layer.filter(ImageFilter.GaussianBlur(w * blur))
    img = Image.blend(img, layer, 0.9)
    noise = Image.effect_noise((w, h), grain).convert("RGB")
    return Image.blend(img, noise, 0.035)


@lru_cache(maxsize=1)
def _slide_background() -> Image.Image:
    """Aurora gradient: violet glow top-right, hot-pink bottom-left, a hint of blue in the middle, plus grain."""
    return _aurora(W, H, [(0.92, 0.02, 0.20, (96, 52, 200)), (0.04, 1.0, 0.18, (190, 50, 135)), (0.55, 0.55, 0.12, (40, 50, 140))])


def _fit_one_line(d, text: str, max_w: int, size: int = 68, floor: int = 40):
    text = " ".join(text.split())  # PIL cannot measure text containing a newline
    while size > floor and d.textlength(text, font=font(size, bold=True)) > max_w:
        size -= 2
    f = font(size, bold=True)
    while len(text) > 4 and d.textlength(text, font=f) > max_w:
        text = text[:-2].rstrip() + "…"
    return text, f


def _glass(img: Image.Image, box, radius: int, fill=(255, 255, 255, 18), outline=(255, 255, 255, 46), width: int = 2) -> None:
    """Frosted-glass panel: translucent white fill + hairline border, alpha-composited onto img in place."""
    layer = Image.new("RGBA", img.size, (0, 0, 0, 0))
    ImageDraw.Draw(layer).rounded_rectangle(box, radius, fill=fill, outline=outline, width=width)
    img.paste(Image.alpha_composite(img.convert("RGBA"), layer).convert("RGB"))


def _gradient_bar(img: Image.Image, box, radius: int = 5) -> None:
    """Violet -> pink pill (the signature accent), drawn onto img."""
    x0, y0, x1, y1 = (int(v) for v in box)
    w, h = max(x1 - x0, 1), max(y1 - y0, 1)
    grad = Image.linear_gradient("L").rotate(90).resize((w, h))
    fill = Image.composite(Image.new("RGB", (w, h), PINK), Image.new("RGB", (w, h), VIOLET), grad.transpose(Image.FLIP_LEFT_RIGHT))
    mask = Image.new("L", (w * 3, h * 3), 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, w * 3 - 1, h * 3 - 1], radius * 3, fill=255)
    img.paste(fill, (x0, y0), mask.resize((w, h), Image.LANCZOS))


def _base(title: str, footer: str, progress: tuple[int, int] | None = None) -> tuple[Image.Image, ImageDraw.ImageDraw]:
    img = _slide_background().copy()
    d = ImageDraw.Draw(img)
    chip_w = 0
    if progress:  # glass pill top-right: "03 / 08" with a lime dot
        i, n = progress
        label = f"{i:02d} / {n:02d}"
        cf = font(26, bold=True)
        chip_w = int(d.textlength(label, font=cf)) + 84
        _glass(img, [W - 90 - chip_w, 66, W - 90, 114], 24)
        d = ImageDraw.Draw(img)
        d.ellipse([W - 90 - chip_w + 24, 84, W - 90 - chip_w + 40, 100], fill=LIME)
        d.text((W - 90 - chip_w + 56, 91), label, font=cf, fill=FG, anchor="lm")
    text, f = _fit_one_line(d, title, W - 180 - (chip_w + 40 if chip_w else 0))
    d.text((90, 58), text, font=f, fill=FG)
    _gradient_bar(img, [90, 150, 270, 158])
    d = ImageDraw.Draw(img)
    d.text((90, H - 58), footer, font=font(23), fill=MUTED)
    if progress:  # thin gradient progress line
        i, n = progress
        d.rectangle([0, H - 6, W, H], fill=(24, 19, 46))
        _gradient_bar(img, [0, H - 6, max(int(W * i / max(n, 1)), 12), H], 0)
    return img, ImageDraw.Draw(img)


def _card(img: Image.Image, x: int, y: int, w: int, h: int, badge: str, text: str, size: int, *, hot: bool = False, check: bool = False) -> None:
    """One content row: frosted-glass pill, rounded-square badge (number / letter / tick), wrapped text."""
    edge = WARN if hot else ACCENT
    _glass(img, [x, y, x + w, y + h], 30, fill=(255, 255, 255, 26 if hot else 16), outline=(255, 122, 198, 140) if hot else (255, 255, 255, 40))
    d = ImageDraw.Draw(img)
    r = min(34, h // 2 - 12)
    cx, cy = x + 66, y + h // 2
    d.rounded_rectangle([cx - r, cy - r, cx + r, cy + r], int(r * .55), fill=LIME if check else edge)
    if check:
        d.line([(cx - r * .45, cy + r * .02), (cx - r * .1, cy + r * .38), (cx + r * .5, cy - r * .36)], fill=BG, width=max(5, r // 5), joint="curve")
    else:
        d.text((cx, cy), badge, font=font(int(r * 1.1), bold=True), fill=BG, anchor="mm")
    f = font(size, bold=hot)
    lines = wrap(d, text, f, w - 170)[:2]
    lh = int(size * 1.2)
    ty = cy - lh * (len(lines) - 1) / 2
    for i, ln in enumerate(lines):
        d.text((x + 128, ty + i * lh), ln, font=f, fill=WARN if hot else FG, anchor="lm")


def _is_placeholder(portrait: Path | None) -> bool:
    """True when the portrait is the auto-generated stand-in (so a branded graphic looks better than a grey silhouette)."""
    if not portrait or not portrait.exists():
        return True
    try:
        a = Image.open(portrait).convert("RGB")
        b = _default_portrait_image()
        return a.size == b.size and a.tobytes() == b.tobytes()
    except OSError:
        return False


def _shield(img: Image.Image, cx: int, cy: int, r: int, s: int = 1) -> None:
    """Brand graphic: glowing shield with keyhole and orbit rings, drawn on img (RGB) centred on (cx, cy), radius r."""
    glow = Image.new("RGBA", img.size, (0, 0, 0, 0))
    ImageDraw.Draw(glow).ellipse([cx - r * 1.25, cy - r * 1.25, cx + r * 1.25, cy + r * 1.25], fill=_ACCENT_RGB + (110,))
    img.paste(Image.alpha_composite(img.convert("RGBA"), glow.filter(ImageFilter.GaussianBlur(r * .28))).convert("RGB"))
    d = ImageDraw.Draw(img)
    for k, rr in enumerate((1.18, 1.42)):
        d.ellipse([cx - r * rr, cy - r * rr, cx + r * rr, cy + r * rr], outline=(110, 80, 190) if k == 0 else (62, 46, 112), width=2 * s)
    for ang, rr in ((-40, 1.18), (140, 1.18), (-125, 1.42), (35, 1.42)):
        import math
        x, y = cx + r * rr * math.cos(math.radians(ang)), cy + r * rr * math.sin(math.radians(ang))
        d.ellipse([x - 7 * s, y - 7 * s, x + 7 * s, y + 7 * s], fill=_WARN_RGB if ang in (-40, -125) else _ACCENT_RGB)
    pts = [(-.92, -.70), (0, -1.0), (.92, -.70), (.92, .12), (.66, .58), (0, 1.0), (-.66, .58), (-.92, .12)]
    def shield_pts(k): return [(cx + x * r * k, cy + y * r * k) for x, y in pts]
    mask = Image.new("L", img.size, 0)
    ImageDraw.Draw(mask).polygon(shield_pts(1), fill=255)
    grad = Image.linear_gradient("L").resize((img.width, int(r * 2))).rotate(180)
    layer = Image.new("L", img.size, 0)
    layer.paste(grad, (0, int(cy - r)))
    body = Image.composite(Image.new("RGB", img.size, (124, 58, 237)), Image.new("RGB", img.size, (38, 18, 84)), layer)
    img.paste(body, (0, 0), mask)
    d = ImageDraw.Draw(img)
    d.polygon(shield_pts(1), outline=_ACCENT_RGB, width=7 * s)
    d.polygon(shield_pts(.82), outline=_WARN_RGB, width=3 * s)
    kr = r * .17
    d.ellipse([cx - kr, cy - r * .22 - kr, cx + kr, cy - r * .22 + kr], fill=_WARN_RGB)
    d.polygon([(cx - kr * .55, cy - r * .12), (cx + kr * .55, cy - r * .12), (cx + kr * .95, cy + r * .42), (cx - kr * .95, cy + r * .42)], fill=_WARN_RGB)


_KW = re.compile(r"\b(def|return|import|from|if|else|for|while|class|SELECT|FROM|WHERE|const|let|var|function)\b")


def _code_block(d, code, x, y, w, h, size=30):
    d.rounded_rectangle([x, y, x + w, y + h], 28, fill="#0f0c20", outline="#3b2f6b", width=2)
    for i, c in enumerate(("#ff7ac6", "#fbbf24", "#bef264")):
        d.ellipse([x + 30 + i * 38, y + 26, x + 50 + i * 38, y + 46], fill=c)
    f = font(size, mono=True)
    yy = y + 80
    for ln in code.split("\n"):
        color = "#7c72a8" if ln.strip().startswith(("#", "//", "--")) else ("#ff9fd6" if "VULNERABLE" in ln else ("#c4b5fd" if _KW.search(ln) else FG))
        d.text((x + 30, yy), ln[:80], font=f, fill=color)
        yy += size + 12


def render_scene_png(scene: Scene, lesson_title: str, out: Path, idx: int, total: int, portrait: Path | None = None, brand: str = "Teaching Studio", draft: bool = False) -> Path:
    footer = f"{lesson_title}  ·  {idx}/{total}  ·  Educational content - authorized labs only"
    title = scene.on_screen_text or lesson_title
    img, d = _base(title if scene.type != "instructor" else lesson_title, footer, (idx, total))
    t = scene.type
    if t == "instructor":
        cx, cy, dia = W - 520, 520, 520
        if _is_placeholder(portrait):
            _shield(img, cx, cy, 250)
        else:
            c = _circle_portrait(portrait, dia)
            d.ellipse([cx - dia // 2 - 10, cy - dia // 2 - 10, cx + dia // 2 + 10, cy + dia // 2 + 10], fill=ACCENT)
            img.paste(c, (cx - dia // 2, cy - dia // 2), c)
        tf = font(84, bold=True)
        lines = wrap(d, (scene.on_screen_text or lesson_title).upper(), tf, W - 1000)[:4]
        y0 = 500 - len(lines) * 50
        for i, ln in enumerate(lines):
            d.text((90, y0 + i * 100), ln, font=tf, fill=WARN if i == len(lines) - 1 and len(lines) > 1 else FG)
        _gradient_bar(img, [90, y0 + len(lines) * 100 + 14, 270, y0 + len(lines) * 100 + 22])
        d = ImageDraw.Draw(img)
        d.text((90, y0 + len(lines) * 100 + 50), brand.upper(), font=font(36, bold=True), fill=LIME)
    elif t in ("slide", "summary", "quiz"):
        items = (scene.bullets or [])[:6]
        n = max(len(items), 1)
        top, bottom = 200, 770 if t != "quiz" else 720
        gap = 20
        size = 52 if n <= 4 else 44 if n == 5 else 40
        rh = min(130, (bottom - top - gap * (n - 1)) // n)
        used = n * rh + (n - 1) * gap
        y = top + max(0, (bottom - top - used) // 2) if n <= 4 else top
        for i, b in enumerate(items):
            _card(img, 90, y, W - 180, rh, "ABCDEF"[i] if t == "quiz" else str(i + 1), b, size, hot=False, check=(t == "summary"))
            y += rh + gap
        if t == "quiz":
            d.text((90, 745), "Pause the video and choose your answer", font=font(34, bold=True), fill=LIME)
    elif t == "diagram" and scene.mode3d == "stack":  # 2D fallback of the 3D layer stack (ffmpeg engine)
        layers = scene.bullets or []
        for i, b in enumerate(layers):
            y = 220 + i * 130
            hot = i == scene.highlight_layer
            _glass(img, [420, y, 1500, y + 100], 30, fill=(255, 122, 198, 46) if hot else (255, 255, 255, 18), outline=(255, 122, 198, 220) if hot else (167, 139, 250, 150), width=3)
            d = ImageDraw.Draw(img)
            d.text((960, y + 50), b, font=font(38, bold=hot), fill=WARN if hot else FG, anchor="mm")
    elif t == "diagram":
        svg_png = _diagram_png(scene.mermaid or "")
        box = svg_png.getbbox()  # crop to the drawn content, then enlarge it to fill the content area
        if box:
            pad = 30
            svg_png = svg_png.crop((max(box[0] - pad, 0), max(box[1] - pad, 0), min(box[2] + pad, svg_png.width), min(box[3] + pad, svg_png.height)))
        k = min(1700 / svg_png.width, 590 / svg_png.height, 1.9)
        fit = svg_png.resize((int(svg_png.width * k), int(svg_png.height * k)), Image.LANCZOS)
        img.paste(fit, ((W - fit.width) // 2, 180 + (600 - fit.height) // 2), fit)
    elif t == "code":
        _code_block(d, scene.code or "", 90, 190, W - 180, 590)
    elif t in ("terminal", "browser"):
        d.rounded_rectangle([90, 190, W - 90, 790], 28, fill="#09070f", outline="#3b2f6b", width=3)
        for i, c in enumerate(("#ff7ac6", "#fbbf24", "#bef264")):
            d.ellipse([120 + i * 40, 225, 144 + i * 40, 249], fill=c)
        f = font(32, mono=True)
        y = 290
        for ln in (scene.terminal_lines or [scene.visual_description]):
            d.text((130, y), ln[:95], font=f, fill=LIME if ln.startswith("$") else "#e9e5ff")
            y += 52
        d.text((130, 745), "Illustrative / lab demonstration - not evidence of real-world results", font=font(24), fill=MUTED)
    if draft:
        _draft_banner(d, W)
    out.parent.mkdir(parents=True, exist_ok=True)
    img.save(out)
    return out


DRAFT_TEXT = "UNREVIEWED DRAFT - NOT FACT-CHECKED - DO NOT PUBLISH"


def _draft_banner(d, width: int, y: int = 0, h: int = 54) -> None:
    """Red strip across the top: a quick draft is visibly not a finished lesson on every frame."""
    d.rectangle([0, y, width, y + h], fill="#b91c1c")
    d.text((width // 2, y + h // 2), DRAFT_TEXT, font=font(30, bold=True), fill="#ffffff", anchor="mm")


def _diagram_png(src: str) -> Image.Image:
    g = mermaid_lite.parse(src)
    w, h = 1500, 700
    pos, (bw, bh) = mermaid_lite.layout(g, w, h)
    img = Image.new("RGBA", (w, h), (0, 0, 0, 0))  # transparent: sits on the slide background
    d = ImageDraw.Draw(img)
    f = font(26)
    for a, b, lab in g.edges:
        (x1, y1), (x2, y2) = pos[a], pos[b]
        if g.direction == "LR":
            x1, x2 = x1 + bw / 2, x2 - bw / 2
        else:
            y1, y2 = y1 + bh / 2, y2 - bh / 2
        d.line([x1, y1, x2, y2], fill="#c4b5fd", width=4)
        d.polygon([(x2, y2), (x2 - 18, y2 - 9), (x2 - 18, y2 + 9)] if g.direction == "LR" else [(x2, y2), (x2 - 9, y2 - 18), (x2 + 9, y2 - 18)], fill="#c4b5fd")
        if lab:
            mx, my = (x1 + x2) / 2, (y1 + y2) / 2
            tw = d.textlength(lab, font=f)
            d.rounded_rectangle([mx - tw / 2 - 8, my - 18, mx + tw / 2 + 8, my + 18], 8, fill="#1a1433")  # opaque label plate over the line
            d.text((mx, my), lab, font=f, fill=WARN, anchor="mm")
    for n, (lbl, shape) in g.nodes.items():
        x, y = pos[n]
        if shape == "diamond":
            d.polygon([(x, y - bh / 2 - 15), (x + bw / 2, y), (x, y + bh / 2 + 15), (x - bw / 2, y)], fill="#2a1631", outline=WARN, width=4)
        else:
            d.rounded_rectangle([x - bw / 2, y - bh / 2, x + bw / 2, y + bh / 2], 22, fill="#1d1738", outline=ACCENT, width=4)
        lines = mermaid_lite.wrap(lbl)
        for i, ln in enumerate(lines):
            d.text((x, y + (i - (len(lines) - 1) / 2) * 30), ln, font=f, fill=FG, anchor="mm")
    return img


def _default_portrait_image() -> Image.Image:
    img = Image.new("RGB", (800, 900), "#13213f")
    d = ImageDraw.Draw(img)
    d.ellipse([260, 150, 540, 430], fill="#cbd5e1")
    d.rounded_rectangle([140, 470, 660, 900], 120, fill="#334155")
    d.text((400, 860), "Instructor (placeholder)", font=font(30), fill="#e2e8f0", anchor="mm")
    return img


def default_portrait(out: Path) -> Path:
    """Neutral placeholder instructor portrait. Replace avatar/assets/instructor.png with your own image."""
    out.parent.mkdir(parents=True, exist_ok=True)
    _default_portrait_image().save(out)
    return out


TW, TH, SS = 1280, 720, 2  # thumbnail size (YouTube standard) and supersampling factor for smooth edges
_ACCENT_RGB, _WARN_RGB = (167, 139, 250), (255, 122, 198)


def _thumb_background(w: int, h: int) -> Image.Image:
    """Same aurora as the slides, tuned for 16:9 thumbnails: violet behind the portrait, pink bottom-left."""
    return _aurora(w, h, [(0.95, 0.15, 0.30, (104, 58, 215)), (0.02, 1.0, 0.26, (200, 52, 140)), (0.6, 0.9, 0.16, (45, 55, 150))], blur=0.1)


def _circle_portrait(portrait: Path, diameter: int) -> Image.Image:
    """Square head-and-shoulders crop (biased to the top of the image) masked to a circle."""
    p = ImageOps.fit(Image.open(portrait).convert("RGB"), (diameter, diameter), Image.LANCZOS, centering=(0.5, 0.2))
    mask = Image.new("L", (diameter * 2, diameter * 2), 0)
    ImageDraw.Draw(mask).ellipse([0, 0, diameter * 2 - 1, diameter * 2 - 1], fill=255)
    out = p.convert("RGBA")
    out.putalpha(mask.resize((diameter, diameter), Image.LANCZOS))
    return out


def _fit_title(d, text: str, max_w: int, max_h: int, s: int):
    """Largest bold size (<=120px) where the wrapped uppercase title fits the box with every word whole, max 4 lines."""
    text = text.upper().strip()
    for size in range(120, 43, -4):
        f = font(size * s, bold=True)
        if max(d.textlength(w, font=f) for w in text.split()) > max_w * s:
            continue
        lines = wrap(d, text, f, max_w * s)
        if len(lines) <= 4 and len(lines) * size * 1.12 <= max_h:
            return f, size, lines
    f = font(44 * s, bold=True)
    return f, 44, wrap(d, text, f, max_w * s)[:4]


def render_thumbnail(text: str, subtitle: str, out: Path, portrait: Path | None = None, draft: bool = False, tag: str = "LESSON") -> Path:
    """1280x720 YouTube thumbnail: big high-contrast title (last line highlighted), studio badge, circular instructor
    portrait with an accent ring. Drawn at 2x and downsampled so text and curves are anti-aliased."""
    s = SS
    img = _thumb_background(TW * s, TH * s)
    has_portrait = bool(portrait and portrait.exists())
    motif = has_portrait and _is_placeholder(portrait)  # no real photo: draw the brand shield instead of a grey silhouette
    d = ImageDraw.Draw(img)
    pad = 70
    text_w = 700 if has_portrait else 1100

    # accent edge + top-left badge
    d.rectangle([0, 0, 18 * s, TH * s], fill=_ACCENT_RGB)
    bf = font(26 * s, bold=True)
    label = (subtitle or "").upper()
    bw = int(d.textlength(label, font=bf)) + 64 * s
    by = 54 * s
    d.rounded_rectangle([pad * s, by, pad * s + bw, by + 54 * s], 27 * s, fill=(36, 24, 70), outline=_ACCENT_RGB, width=2 * s)
    d.ellipse([pad * s + 22 * s, by + 21 * s, pad * s + 34 * s, by + 33 * s], fill=_ACCENT_RGB)
    d.text((pad * s + 46 * s, by + 27 * s), label, font=bf, fill=(243, 240, 255), anchor="lm")

    # title block, vertically centred in the space below the badge
    f, size, lines = _fit_title(d, text, text_w, 400, s)
    lh = int(size * 1.12 * s)
    block_h = lh * len(lines)
    y0 = 140 * s + (420 * s - block_h) // 2
    hl_from = len(lines) - 1 if len(lines) > 1 else len(lines)  # highlight the final line as the "hook"
    for i, ln in enumerate(lines):
        y = y0 + i * lh
        d.text((pad * s + 4 * s, y + 5 * s), ln, font=f, fill=(0, 0, 0))  # hard shadow for contrast on busy backgrounds
        d.text((pad * s, y), ln, font=f, fill=_WARN_RGB if i >= hl_from else (248, 250, 252))
    d.rounded_rectangle([pad * s, y0 + block_h + 14 * s, (pad + 150) * s, y0 + block_h + 22 * s], 4 * s, fill=_ACCENT_RGB)

    # portrait: glow, accent ring, circular crop (or the brand shield when there is no real portrait)
    if motif:
        _shield(img, 1045 * s, 372 * s, 185 * s, s)
    elif has_portrait:
        dia, cx, cy = 430 * s, 1005 * s, 372 * s
        ring = Image.new("RGBA", img.size, (0, 0, 0, 0))
        ImageDraw.Draw(ring).ellipse([cx - dia // 2 - 18 * s, cy - dia // 2 - 18 * s, cx + dia // 2 + 18 * s, cy + dia // 2 + 18 * s], fill=_ACCENT_RGB + (150,))
        img.paste(Image.alpha_composite(img.convert("RGBA"), ring.filter(ImageFilter.GaussianBlur(26 * s))).convert("RGB"))
        d = ImageDraw.Draw(img)
        d.ellipse([cx - dia // 2 - 9 * s, cy - dia // 2 - 9 * s, cx + dia // 2 + 9 * s, cy + dia // 2 + 9 * s], fill=_WARN_RGB)
        d.ellipse([cx - dia // 2 - 4 * s, cy - dia // 2 - 4 * s, cx + dia // 2 + 4 * s, cy + dia // 2 + 4 * s], fill=(13, 11, 26))
        img.paste(_circle_portrait(portrait, dia), (cx - dia // 2, cy - dia // 2), _circle_portrait(portrait, dia))

    # footer strip + tag
    d = ImageDraw.Draw(img)
    d.rectangle([0, (TH - 10) * s, TW * s, TH * s], fill=_ACCENT_RGB)
    tf = font(24 * s, bold=True)
    tw = int(d.textlength(tag, font=tf)) + 40 * s
    d.rounded_rectangle([(TW - 70) * s - tw, 54 * s, (TW - 70) * s, 100 * s], 10 * s, fill=_WARN_RGB)
    d.text(((TW - 70) * s - tw // 2, 77 * s), tag, font=tf, fill=(15, 23, 42), anchor="mm")

    img = img.resize((TW, TH), Image.LANCZOS)
    if draft:
        _draft_banner(ImageDraw.Draw(img), TW, h=48)
    out.parent.mkdir(parents=True, exist_ok=True)
    img.save(out, quality=92, subsampling=0)
    return out
