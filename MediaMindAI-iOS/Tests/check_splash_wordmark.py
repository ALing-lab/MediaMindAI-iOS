"""用 Python 3 和 FFmpeg 检查开屏末尾各字母是否在淡出前发生二次位移。"""
from pathlib import Path
import subprocess

# 1920 × 1200 视频的片尾 28 帧。分隔点取在相邻字符的空隙中。
cuts = [14, 163, 256, 355, 391, 482, 638, 674, 768, 881, 1017, 1058]
for theme in ("dark", "light"):
    path = Path(__file__).resolve().parents[1] / "Resources" / f"splash_{theme}.mp4"
    data = subprocess.check_output([
        "ffmpeg", "-v", "error", "-xerror", "-i", str(path),
        "-vf", "trim=start_frame=176,crop=1060:160:430:520,extractplanes=y",
        "-fps_mode", "passthrough", "-f", "rawvideo", "-"
    ])
    if len(data) != 28 * 1060 * 160:
        raise SystemExit("片尾帧数或格式异常")
    # 减去背景亮度并忽略轻微的编码噪声，按笔画亮度加权计算重心。
    lut = bytes(max(0, v - 47 if theme == "dark" else 231 - v) for v in range(256))
    ink = data.translate(lut)
    for letter, left, right in zip("MediaMindAI", cuts, cuts[1:]):
        xs, ys = [], []
        for frame in range(28):
            sx = sy = total = 0
            for y in range(160):
                start = (frame * 160 + y) * 1060
                row = ink[start + left:start + right]
                weight = sum(row)
                sx += sum(i * v for i, v in enumerate(row))
                sy += y * weight
                total += weight
            if not total:
                raise SystemExit(f"{theme} 缺少字符 {letter}")
            xs.append(sx / total)
            ys.append(sy / total)
        drift = max(max(xs) - min(xs), max(ys) - min(ys))
        print(f"{theme} {letter}  {drift:.3f} px")
        if drift > 0.1:
            raise SystemExit(f"{theme} 字母 {letter} 位置变化超过 0.1 像素")
