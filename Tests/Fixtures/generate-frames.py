"""UI テスト用の無音の格子を再生成する。実行には libx264 を含む ffmpeg が必要。"""

import base64
import json
import re
import subprocess
from pathlib import Path


def encode(data):
    return base64.b64encode(data).decode("ascii")


def frame(width, height):
    pattern = (
        f"color=c=0x142c44:size={width}x{height},"
        "drawgrid=w=iw/4:h=ih/4:t=1:c=0x275066,"
        "drawbox=x=iw/10:y=ih*0.76:w=iw*0.8:h=ih*0.08:c=0x46cfaf:t=fill"
    )
    stream = subprocess.check_output([
        "ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", pattern,
        "-vcodec", "libx264", "-tune", "zerolatency", "-preset", "veryfast",
        "-qp", "20", "-x264-params", "threads=1", "-frames:v", "1", "-an", "-f", "h264", "-",
    ])
    # Annex B の開始コードを 4 バイトの長さに置き換え、SPS と PPS は映像の形式として別に渡す。
    units = [part for part in re.split(b"\x00\x00\x00?\x01", stream) if part]
    sps = next(unit for unit in units if unit[0] & 31 == 7)
    pps = next(unit for unit in units if unit[0] & 31 == 8)
    data = b"".join(len(unit).to_bytes(4, "big") + unit for unit in units if unit[0] & 31 == 5)
    if not data:
        raise ValueError("IDR が見つかりません")
    return dict(width=width, height=height, sps=encode(sps), pps=encode(pps), frame=encode(data))


if __name__ == "__main__":
    sizes = {"mirror": (320, 200), "portrait": (200, 356), "landscape": (380, 160), "pad": (256, 324)}
    frames = {name: frame(*size) for name, size in sizes.items()}
    target = Path(__file__).resolve().parents[1] / "PadBridgeUITests" / "TestFrames.json"
    target.write_text(json.dumps(frames, indent=2) + "\n", encoding="utf-8")
