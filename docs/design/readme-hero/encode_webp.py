#!/usr/bin/env python3
"""Encode a PNG frame sequence into a README animated WebP that cannot ghost, and prove it.

libwebp's animation encoder (img2webp, gif2webp, Pillow) blends lossy partial frames and treats pixels that changed
only a little as unchanged. Soft shadows and fades change a little on every frame, so the decoder keeps showing an
earlier state there: the smears the old README animation had. This encoder never asks the decoder to keep a pixel
whose source changed. Each frame replaces (no blending) the bounding box of every pixel that differs from the
previous source frame; pixels outside it are identical in the source, so the canvas stays exact by induction.
Identical frames are merged into a longer duration.

Every output is decoded and compared with its sources: no 16x16 block of any frame may differ from its source by
more than the gate, and no frame may fall under the PSNR floor.

  python3 encode_webp.py out/frames-en docs/assets/lunch-pr-en.webp --fps 30
"""
import argparse
import concurrent.futures
import pathlib
import subprocess
import sys
import tempfile

import numpy as np
from PIL import Image, ImageSequence


def load(path: pathlib.Path) -> np.ndarray:
    return np.asarray(Image.open(path).convert("RGB"))


def plan(frames: list[pathlib.Path]):
    """[(index, box (x0, y0, x1, y1), repeat)] where box is the region to replace; WebP offsets must be even."""
    first = load(frames[0])
    h, w = first.shape[:2]
    out = [[0, (0, 0, w, h), 1]]
    prev = first
    for i in range(1, len(frames)):
        cur = load(frames[i])
        changed = np.any(cur != prev, axis=2)
        prev = cur
        if not changed.any():
            out[-1][2] += 1
            continue
        ys, xs = np.nonzero(changed)
        x0, y0 = xs.min() & ~1, ys.min() & ~1
        out.append([i, (int(x0), int(y0), int(xs.max()) + 1, int(ys.max()) + 1), 1])
    return out


def decoded_frames(webp: pathlib.Path, delay: int):
    """Every source frame's decoded picture (merged frames are expanded back by their duration)."""
    for frame in ImageSequence.Iterator(Image.open(webp)):
        rgb = np.asarray(frame.convert("RGB"), dtype=np.float32)
        for _ in range(max(1, round(frame.info["duration"] / delay))):
            yield rgb


def blocks(d: np.ndarray) -> np.ndarray:
    h, w = (d.shape[0] // 16) * 16, (d.shape[1] // 16) * 16
    return d[:h, :w].reshape(h // 16, 16, w // 16, 16).mean(axis=(1, 3))


def verify(webp: pathlib.Path, frames: list[pathlib.Path], delay: int):
    """Per frame: PSNR and the worst mean error (0-255) of any 16x16 block. Compression alone stays in single digits
    on this footage; a ghost (a stale shadow, card or text) puts a block in the tens."""
    out = []
    for i, a in enumerate(decoded_frames(webp, delay)):
        err = np.abs(a - load(frames[i]).astype(np.float32)).mean(axis=2)
        mse = float((err ** 2).mean())
        out.append((99.0 if mse == 0 else 10 * np.log10(255 ** 2 / mse), float(blocks(err).max())))
    if len(out) != len(frames):
        sys.exit(f"decoded {len(out)} frames, expected {len(frames)}")
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("frames", type=pathlib.Path)
    ap.add_argument("out", type=pathlib.Path)
    ap.add_argument("--fps", type=float, default=30)
    ap.add_argument("-q", type=int, default=80)
    ap.add_argument("--gate", type=float, default=10.0, help="max mean error (0-255) of any 16x16 block")
    ap.add_argument("--psnr", type=float, default=40.0, help="min PSNR of any frame")
    a = ap.parse_args()
    frames = sorted(a.frames.glob("*.png"))
    if not frames:
        sys.exit(f"no PNG frames in {a.frames}")
    delay = round(1000 / a.fps)
    steps = plan(frames)
    with tempfile.TemporaryDirectory() as tmp:
        tmp = pathlib.Path(tmp)

        def encode(step):
            i, (x0, y0, x1, y1), _ = step
            png, webp = tmp / f"{i:05d}.png", tmp / f"{i:05d}.webp"
            Image.open(frames[i]).convert("RGB").crop((x0, y0, x1, y1)).save(png)
            subprocess.run(["cwebp", "-quiet", "-q", str(a.q), "-m", "6", "-sharp_yuv", str(png), "-o", str(webp)], check=True)
            return webp

        with concurrent.futures.ThreadPoolExecutor() as pool:
            files = list(pool.map(encode, steps))
        cmd = ["webpmux"]
        for (i, (x0, y0, _, _), repeat), f in zip(steps, files):
            cmd += ["-frame", str(f), f"+{delay * repeat}+{x0}+{y0}+0-b"]
        a.out.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(cmd + ["-loop", "0", "-bgcolor", "255,255,255,255", "-o", str(a.out)], check=True, capture_output=True)
    errs = verify(a.out, frames, delay)
    psnr = min(e[0] for e in errs)
    worst = max(range(len(errs)), key=lambda i: errs[i][1])
    print(f"{a.out}: {len(frames)} frames in {len(steps)} WebP frames, {a.out.stat().st_size / 1e6:.2f} MB, "
          f"min PSNR {psnr:.1f} dB, worst block {errs[worst][1]:.2f} at frame {worst}")
    if errs[worst][1] > a.gate or psnr < a.psnr:
        sys.exit("verification failed")


if __name__ == "__main__":
    main()
