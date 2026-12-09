"""生成轨迹公里标记 PNG（1~80 km）。

依赖 Pillow（python -m pip install pillow），用系统字体渲染后降采样，
比手写的点阵字体更清晰。生成的图片放在 assets/markers/km/，
由 RideTrackMapState 直接引用。调整标签样式后重新运行本脚本即可。
"""

from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

OUT_DIR = Path(__file__).resolve().parent.parent / "assets" / "markers" / "km"

# 目标尺寸（逻辑像素）：比原来的 96x48 更紧凑。
WIDTH, HEIGHT = 64, 28
# 超采样倍率：先大图渲染再 LANCZOS 缩小，得到平滑的抗锯齿边缘。
SCALE = 4

FONT_CANDIDATES = (
    r"C:\Windows\Fonts\segoeui.ttf",
    r"C:\Windows\Fonts\arial.ttf",
    r"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
)
FONT_SIZE = 16 * SCALE
TEXT_COLOR = (34, 34, 34, 255)
BUBBLE_FILL = (255, 255, 255, 178)  # 半透明白底
BUBBLE_OUTLINE = (70, 70, 70, 110)


def load_font() -> ImageFont.FreeTypeFont:
    for candidate in FONT_CANDIDATES:
        if Path(candidate).exists():
            return ImageFont.truetype(candidate, FONT_SIZE)
    return ImageFont.load_default(size=FONT_SIZE)


def render(km: int, font: ImageFont.FreeTypeFont) -> Image.Image:
    w, h = WIDTH * SCALE, HEIGHT * SCALE
    image = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    draw = ImageDraw.Draw(image)

    # 圆角胶囊背景，四周留白比原版窄。
    draw.rounded_rectangle(
        (2 * SCALE, 2 * SCALE, w - 3 * SCALE, h - 3 * SCALE),
        radius=8 * SCALE,
        fill=BUBBLE_FILL,
        outline=BUBBLE_OUTLINE,
        width=SCALE,
    )

    number = str(km)
    number_box = draw.textbbox((0, 0), number, font=font, anchor="mm")
    km_box = draw.textbbox((0, 0), "km", font=font, anchor="mm")
    number_width = number_box[2] - number_box[0]
    km_width = km_box[2] - km_box[0]
    gap = 2 * SCALE  # 数字与 km 之间只留很小的间隔

    total_width = number_width + gap + km_width
    center_y = h / 2
    number_center_x = (w - total_width) / 2 + number_width / 2
    km_center_x = (w + total_width) / 2 - km_width / 2

    draw.text(
        (number_center_x, center_y),
        number,
        font=font,
        fill=TEXT_COLOR,
        anchor="mm",
    )
    draw.text(
        (km_center_x, center_y),
        "km",
        font=font,
        fill=TEXT_COLOR,
        anchor="mm",
    )

    return image.resize((WIDTH, HEIGHT), Image.Resampling.LANCZOS)


def main() -> None:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    font = load_font()
    for km in range(1, 81):
        render(km, font).save(OUT_DIR / f"km_{km}.png")
    print(f"generated {len(list(OUT_DIR.glob('km_*.png')))} markers in {OUT_DIR}")


if __name__ == "__main__":
    main()
