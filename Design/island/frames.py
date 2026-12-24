# The Dynamic Island's bird, from the app's own: a wingbeat (Beat) and a dive (Dive). Run in this folder:
#   uv run --with pillow --with numpy python frames.py
import glob, json, math, os, subprocess, tempfile
import numpy as np
from PIL import Image, ImageDraw
work = tempfile.mkdtemp(); subprocess.run(["swiftc", "-O", "../../iOS/App/KestrelBird.swift", "main.swift", "-o", work + "/draw"], check=True)

def streaks(size, t):
    """Air rushing past, against the dive. Each line comes round once a loop, so the loop has no seam."""
    k = 3; im = Image.new("RGBA", (size * k, size * k), (0, 0, 0, 0)); pen = ImageDraw.Draw(im)
    dx, dy = math.cos(.895), math.sin(.895)
    for side, start, long, alpha in ((-.36, .1, .30, 200), (.33, .55, .34, 215), (-.17, .72, .2, 150), (.45, .3, .2, 130), (-.47, .85, .22, 130)):
        s = .75 - ((t + start) % 1) * 1.5; fade = max(0, 1 - abs(s / .7)) ** .6
        x, y = .5 + dx * s - dy * side, .5 + dy * s + dx * side
        pen.line([v * size * k for v in (x, y, x - dx * long, y - dy * long)], fill=(120, 196, 255, int(alpha * fade)), width=round(size * k * .028))
    return im.resize((size, size), Image.LANCZOS)

def make(name, wide, dive=False):
    out = f"{work}/{name}"; os.makedirs(out); subprocess.run([work + "/draw", out] + ["dive"] * dive, check=True)
    shots = [np.asarray(Image.open(f).convert("RGBa")).astype(float) for f in sorted(glob.glob(out + "/*.png"))]
    # Five moments in each frame, like a camera's shutter. iOS draws the Island at 15
    # to 30 pictures a second, and sharp ones would look like a slideshow.
    frames = [Image.fromarray(np.mean(shots[i:i + 5], 0).round().astype(np.uint8), "RGBa").convert("RGBA") for i in range(0, len(shots), 5)]
    boxes = np.array([f.getchannel("A").point(lambda a: 255 * (a > 24)).getbbox() for f in frames])
    # The same crop for all of them, or the bird would jump about.
    box = [*boxes[:, :2].min(0), *boxes[:, 2:].max(0)]
    if dive:
        side = max(box[2] - box[0], box[3] - box[1]); x, y = (box[0] + box[2]) / 2, (box[1] + box[3]) / 2
        box = [round(v) for v in (x - side / 2, y - side / 2, x + side / 2, y + side / 2)]
    w, h = box[2] - box[0], box[3] - box[1]; tall = round(wide * h / w)
    print(name, "crop", box, "shape", round(w / h, 3)); sheet = Image.new("RGBA", (wide * 8, tall * 3), (0, 0, 0, 255))
    for i, f in enumerate(frames):
        f = f.crop(box).resize((wide, tall), Image.LANCZOS); a = np.asarray(f).astype(float)
        # Dark feathers on the black Island need more light than in the sky.
        a[..., :3] = 255 * np.clip(a[..., :3] / 255 * 1.12, 0, 1) ** 0.72; f = Image.fromarray(a.astype(np.uint8))
        if dive: air = streaks(wide, i / len(frames)); air.alpha_composite(f); f = air
        d = f"../../iOS/Controls/Assets.xcassets/{name}{i:02d}.imageset"; os.makedirs(d, exist_ok=True); f.save(f"{d}/{name}{i:02d}@3x.png", optimize=True)
        json.dump({"images": [{"idiom": "universal", "filename": f"{name}{i:02d}@3x.png", "scale": "3x"}], "info": {"author": "xcode", "version": 1}}, open(d + "/Contents.json", "w"))
        sheet.alpha_composite(f, (i % 8 * wide, i // 8 * tall))
    sheet.convert("RGB").save(f"/tmp/{name.lower()}.png")
make("Beat", 156)
make("Dive", 132, dive=True)
