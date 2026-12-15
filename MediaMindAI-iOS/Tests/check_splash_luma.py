"""在工程根目录用 Python 3 和 FFmpeg 运行 python3 Tests/check_splash_luma.py。"""
from pathlib import Path
import subprocess
import sys

video = sys.argv[1] if len(sys.argv) > 1 else Path(__file__).resolve().parents[1] / "Resources/splash_dark.mp4"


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
