# Makes what the iPhone app needs from the approved photo and the site's logo:
#   uv run --with pillow --with numpy --with fonttools --with brotli --with cairosvg python app-assets.py
import io, json, os
import numpy as np
from PIL import Image, ImageDraw, ImageFilter
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont

app, controls = "../iOS/App/", "../iOS/Controls/Assets.xcassets/"
info = {"author": "xcode", "version": 1}
def image_set(folder, name, files, **props):
    d = f"{folder}{name}.imageset"; os.makedirs(d, exist_ok=True); out = []
    for scale, im, kind, opts in files:
        f = f"{name}@{scale}x.{kind}"; im.save(f"{d}/{f}", **opts)
        out.append({"idiom": "universal", "filename": f, "scale": f"{scale}x"})
    json.dump({"images": out, "info": info, **({"properties": props} if props else {})}, open(f"{d}/Contents.json", "w"))

# The bird sheet: body on top, whole bird below, as bird.js has it.
b = Image.open("art/bird.png").convert("RGBA"); w, h = b.size; k = w / 1500
poly = [(700,100),(735,80),(742,45),(785,8),(850,-4),(915,14),(960,60),(945,100),(914,140),(905,165),(899,232),(884,282),(862,345),(850,388),(815,435),(795,480),(775,530),(750,600),(735,670),(575,670),(590,590),(628,500),(640,440),(646,372),(645,312),(650,250),(670,196),(692,165),(699,130)]
m = Image.new("L", b.size, 0); ImageDraw.Draw(m).polygon([(x*k, y*k) for x, y in poly], fill=255); m = m.filter(ImageFilter.GaussianBlur(3))
whole = np.asarray(b).copy(); body = whole.copy(); body[..., 3] = (whole[..., 3] * (np.asarray(m) / 255.)).astype(np.uint8)
sheet = Image.new("RGBA", (w, h * 2), (0, 0, 0, 0))
for i, part in enumerate((body, whole)): sheet.paste(Image.fromarray(part), (0, i * h))
os.makedirs(app + "Art", exist_ok=True)
sheet.save(app + "Art/bird.webp", quality=90, alpha_quality=96, method=6)
Image.open("art/grass.png").convert("RGBA").save(app + "Art/grass.webp", quality=84, alpha_quality=92, method=6)
Image.open("art/sky.jpg").convert("RGB").save(app + "Art/sky.jpg", quality=88)

# The resting Island pose, cropped to the bird. The wingbeat is made by island/frames.py.
for name in ("fold",):
    im = Image.open(f"art/pose-{name}-lit.png").convert("RGBA"); im = im.crop(im.getchannel("A").point(lambda a: 255 * (a > 24)).getbbox())
    side = max(im.size); box = Image.new("RGBA", (side, side), (0, 0, 0, 0)); box.paste(im, ((side - im.width) // 2, (side - im.height) // 2))
    image_set(controls, "Bird" + name.capitalize(), [(3, box.resize((132, 132), Image.LANCZOS), "png", {})])

# Echo K. iOS rounds the corners itself.
import cairosvg
mark = '<circle cx="13.5" cy="15" r="2.1"/><circle cx="13.5" cy="24" r="2.1"/><circle cx="13.5" cy="33" r="2.1"/><g opacity=".62"><circle cx="8.6" cy="19.5" r="1.7"/><circle cx="8.6" cy="28.5" r="1.7"/></g><circle cx="4.5" cy="24" r="1.3" opacity=".34"/><path d="M18 9h7v13L35 9h8L30.5 23.5 43 39h-9l-9-12v12h-7Z"/>'
sky = '<defs><linearGradient id="g" x1="0" y1="0" x2="0" y2="1"><stop stop-color="#064ed8"/><stop offset="1" stop-color="#2a93f3"/></linearGradient></defs><rect width="48" height="48" fill="url(#g)"/>'
def draw(inner, size): return Image.open(io.BytesIO(cairosvg.svg2png(f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48" fill="#fff">{inner}</svg>'.encode(), output_width=size, output_height=size)))
# The K sits a little right of the middle on its own, so it is centred with its echo.
draw(sky + f'<g transform="translate(24 24) scale(.86) translate(-23.2 -24)">{mark}</g>', 1024).convert("RGB").save(app + "Assets.xcassets/AppIcon.appiconset/Icon.png")
for scale in (1, 2, 3): draw(mark, 116 * scale).save(f"{app}Assets.xcassets/LaunchMark.imageset/Art@{scale}x.png")

os.makedirs(app + "Fonts", exist_ok=True)
for file, name, style, weight in (("serif", "RobotoSerif", "Regular", 400), ("inter", "Inter", "Bold", 700), ("inter", "Inter", "SemiBold", 600)):
    f = instantiateVariableFont(TTFont(f"art/{file}.woff2"), {"wght": weight}); f.flavor = None
    ps, family = f"Kestrel{name}-{style}", f"Kestrel {name}"
    for i, v in ((1, family + " " + style), (2, "Regular"), (4, family + " " + style), (6, ps), (16, family), (17, style)): f["name"].setName(v, i, 3, 1, 0x409); f["name"].setName(v, i, 1, 0, 0)
    f.save(f"{app}Fonts/{ps}.ttf")
