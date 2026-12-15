"""深色开屏亮度回归。使用 Python 3 和 FFmpeg，在工程目录运行 python3 Tests/check_splash_luma.py。"""
from pathlib import Path
import subprocess
import sys

video = sys.argv[1] if len(sys.argv) > 1 else Path(__file__).resolve().parents[1] / "Resources/splash_dark.mp4"
# 1920 × 1200、60 fps。第 48 至 90 帧覆盖扶正前后，三个采样框始终位于白色笔画内部。
for x, y in [(716, 502), (1018, 508), (860, 672)]:
    data = subprocess.check_output([
        "ffmpeg", "-v", "error", "-xerror", "-i", str(video),
        "-vf", f"trim=start_frame=48:end_frame=91,crop=60:60:{x}:{y},extractplanes=y",
        "-fps_mode", "passthrough", "-f", "rawvideo", "-"
    ])
    if len(data) != 43 * 3600:
        sys.exit("采样帧数或像素格式异常")
    levels = [sum(data[i:i+3600]) / 3600 for i in range(0, len(data), 3600)]
    low, high = min(levels), max(levels)
    print(f"({x}, {y})  Y {low:.3f} – {high:.3f}")
    if low < 234 or high - low > 0.5:
        sys.exit("白色 M 亮度过低或帧间波动超出阈值")
