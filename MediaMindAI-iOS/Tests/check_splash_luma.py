"""在工程根目录用 Python 3 和 FFmpeg 运行 python3 Tests/check_splash_luma.py。"""
from pathlib import Path
import subprocess
import sys
import re

resources = Path(__file__).resolve().parents[1] / "Resources"
video = Path(sys.argv[1]) if len(sys.argv) > 1 else resources / "splash_dark.mp4"
light = Path(sys.argv[2]) if len(sys.argv) > 2 else resources / "splash_light.mp4"


def sample(x, y, width, height):
    # 1920 × 1200、60 fps，首帧至 1.5 秒扶正结束。仅取采样区的亮度平面。
    data = subprocess.check_output([
        "ffmpeg", "-v", "error", "-xerror", "-i", str(video),
        "-vf", f"trim=end_frame=91,crop={width}:{height}:{x}:{y},extractplanes=y",
        "-fps_mode", "passthrough", "-f", "rawvideo", "-"
    ])
    size = width * height
    if len(data) != 91 * size:
        sys.exit("采样帧数或像素格式异常")
    return [data[i:i+size] for i in range(0, len(data), size)]


# 三个采样框始终位于白色笔画内。柔白 RGB 242 对应视频范围 Y 224。
for x, y in [(716, 502), (1018, 508), (860, 672)]:
    levels = [sum(frame) / len(frame) for frame in sample(x, y, 60, 60)]
    low, high = min(levels), max(levels)
    print(f"({x}, {y})  Y {low:.3f} – {high:.3f}")
    if low < 223 or high > 225 or high - low > 0.5:
        sys.exit("M 的亮度偏离柔白目标或出现闪烁")

# 跟踪左侧外轮廓，跳过紧邻笔画的抗锯齿像素，测外侧第 2 至 5 像素的额外亮度。
spill = []
for frame in sample(510, 550, 270, 64):
    for i in range(0, len(frame), 270):
        row = frame[i:i+270]
        edge = next((x for x, value in enumerate(row) if value > 135), 0)
        if edge < 6:
            sys.exit("未检出预期轮廓")
        spill.extend(max(0, y - 43) for y in row[edge-5:edge-1])
mean = sum(spill) / len(spill)
print(f"外缘平均增亮 {mean:.3f}")
if mean > 0.18:
    sys.exit("外缘亮度超出阈值")

# 逐帧检查首个 M 的两条腿和中央尖角。取接近半亮度的边缘交点，测量偏离直线的最大距离。
def line_error(xs):
    mid = (len(xs) - 1) / 2
    mean = sum(xs) / len(xs)
    slope = sum((i-mid)*x for i, x in enumerate(xs)) / sum((i-mid)**2 for i in range(len(xs)))
    return max(abs(x-mean-slope*(i-mid)) for i, x in enumerate(xs))


threshold = bytes([0]*137 + [1]*119)


def contour(rows):
    edges = []
    for row in rows:
        spans = list(re.finditer(b'\x01+', row.translate(threshold)))
        if len(spans) < 3 or spans[0].start() == 0 or spans[2].end() == len(row):
            sys.exit("首个 M 笔画缺失")
        pts = []
        for span in spans[:3]:
            for x in span.span():
                pts.append(x + (137-row[x-1])/(row[x]-row[x-1]))
        edges.append(pts)
    return max(map(line_error, zip(*edges)))


# 从扶正到转场前，M 在视频左侧。按可见高度取下半部，避开折角。
def check_mark(path):
    tail = subprocess.check_output([
        "ffmpeg", "-v", "error", "-xerror", "-i", str(path),
        "-vf", "trim=start_frame=90,crop=920:600:390:340,extractplanes=y",
        "-fps_mode", "passthrough", "-f", "rawvideo", "-"
    ])
    if len(tail) != 114 * 920 * 600:
        sys.exit("退行帧数异常")
    # 翻转浅色亮度，使两种主题能共用轮廓检测和差值判定。
    invert = bytes(min(255, 274-y) for y in range(256))
    errors = []
    for offset in range(0, len(tail), 920 * 600):
        rows = [tail[j:j+920] for j in range(offset, offset+920*600, 920)]
        if path == light:
            rows = [row.translate(invert) for row in rows]
        cols = bytes(map(max, zip(*rows)))
        left = next(i for i, v in enumerate(cols) if v >= 137)
        end = next(i for i in range(left+5, len(cols)) if cols[i] < 137)
        ys = [i for i, row in enumerate(rows) if max(row[left:end]) >= 137]
        h = len(ys)
        errors.append(contour(rows[ys[0]+round(.55*h):ys[0]+round(.90*h)]))
    print(f"{path.name} M 退行最大边缘偏差 {max(errors[1:]):.3f} px，末帧 {errors[-1]:.3f} px")
    last = rows[260]
    # 同一行分别取左腿和 e 的横画，避免把轮廓的抗锯齿算进笔画颜色。
    gap = (sum(last[76:86]) - sum(last[214:224])) / 10
    print(f"片尾 M 与 e 的亮度差 {gap:.1f} Y")
    if errors[0] > 1 or max(errors[1:]) > 0.5:
        sys.exit("M 笔画边缘不平直")
    if not 23 <= gap <= 30:
        sys.exit("M 与相邻文字的亮度差偏离目标")


check_mark(video)
check_mark(light)
