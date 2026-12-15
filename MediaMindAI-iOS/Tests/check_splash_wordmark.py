"""用 Python 3 和 FFmpeg 检查退行减速、落位及淡出前的相对位置。"""
from pathlib import Path
import subprocess
import re


def center(rows, left, right):
    sx = sy = total = 0
    for y, row in enumerate(rows):
        segment = row[left:right]
        weight = sum(segment)
        sx += sum(i * v for i, v in enumerate(segment))
        sy += y * weight
        total += weight
    if not total:
        raise SystemExit("采样区内缺少字符")
    return left + sx / total, sy / total


def check(label, samples, limit):
    drift = max(max(axis) - min(axis) for axis in zip(*samples))
    print(f"{label}  {drift:.3f} px")
    if drift > limit:
        raise SystemExit(f"{label} 位置变化超过 {limit} 像素")


for theme in ("dark", "light"):
    path = Path(__file__).resolve().parents[1] / "Resources" / f"splash_{theme}.mp4"
    data = subprocess.check_output([
        "ffmpeg", "-v", "error", "-xerror", "-i", str(path),
        "-vf", "trim=start_frame=124,crop=1060:240:430:480,extractplanes=y",
        "-fps_mode", "passthrough", "-f", "rawvideo", "-"
    ])
    if len(data) != 80 * 1060 * 240:
        raise SystemExit("片尾帧数或格式异常")
    lut = bytes(max(0, v - 47 if theme == "dark" else 231 - v) for v in range(256))
    ink = data.translate(lut)
    # 减速中按字间空隙定位 M、e、d。用 M 到 d 的间距去掉整行缩放的影响。
    relative = []
    locked = []
    cuts = [14, 163, 256, 355, 391, 482, 638, 674, 768, 881, 1017, 1058]
    for n in range(124, 204):
        start = (n - 124) * 240 * 1060
        rows = [ink[i:i+1060] for i in range(start, start + 240 * 1060, 1060)]
        if n <= 158:
            columns = bytes(max(col) for col in zip(*rows))
            spans = [m.span() for m in re.finditer(rb'[\x30-\xff]{50,}', columns)]
            if len(spans) < 3:
                raise SystemExit(f"第 {n} 帧无法分离 M、e、d")
            (mx, my), (ex, ey), (dx, dy) = (center(rows, l-2, r+2) for l,r in spans[:3])
            scale = (dx - mx) / 223
            relative.append(((ex - mx) / scale, (ey - my) / scale, (dy - my) / scale))
        if n >= 158:
            locked.append([center(rows, l, r) if n >= 176 or l < 881 else None for l, r in zip(cuts, cuts[1:])])
    check(f"{theme} M/e/d", relative, 0.25)
    for letter, positions in zip("MediaMindAI", zip(*locked)):
        # A 和 I 刚显现时亮度不足，沿用末尾 28 帧的检查范围。
        check(f"{theme} {letter}", filter(None, positions), 0.1)
