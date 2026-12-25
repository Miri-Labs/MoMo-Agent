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

  python3 encode_webp.py out/frames-en docs/assets/lunch-pr-en.webp
"""
import argparse
import concurrent.futures
import pathlib
import subprocess
import sys
import tempfile

import numpy as np
from PIL import Image, ImageSequence

FPS = 30
GATE = 10.0  # max mean error (0-255) of any 16x16 block of any frame
MIN_PSNR = 40.0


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


def decoded_frames(webp: pathlib.Path, repeats: list[int]):
    """Every source frame's decoded picture (each merged WebP frame expanded back to its source frames)."""
    for frame, repeat in zip(ImageSequence.Iterator(Image.open(webp)), repeats, strict=True):
        rgb = np.asarray(frame.convert("RGB"), dtype=np.float32)
        for _ in range(repeat):
            yield rgb


def blocks(d: np.ndarray) -> np.ndarray:
    h, w = (d.shape[0] // 16) * 16, (d.shape[1] // 16) * 16
    return d[:h, :w].reshape(h // 16, 16, w // 16, 16).mean(axis=(1, 3))


def verify(webp: pathlib.Path, frames: list[pathlib.Path], repeats: list[int]):
    """Per frame: PSNR and the worst mean error (0-255) of any 16x16 block. Compression alone stays in single digits
    on this footage; a ghost (a stale shadow, card or text) puts a block in the tens."""
    out = []
    for a, src in zip(decoded_frames(webp, repeats), frames, strict=True):
        d = a - load(src).astype(np.float32)
        mse = float((d ** 2).mean())
        out.append((99.0 if mse == 0 else 10 * np.log10(255 ** 2 / mse), float(blocks(np.abs(d).mean(axis=2)).max())))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("frames", type=pathlib.Path)
    ap.add_argument("out", type=pathlib.Path)
    ap.add_argument("-q", type=int, default=75)
    a = ap.parse_args()
    frames = sorted(a.frames.glob("*.png"))
    if not frames:
        sys.exit(f"no PNG frames in {a.frames}")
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
            ms = round((i + repeat) * 1000 / FPS) - round(i * 1000 / FPS)  # 33/34 ms: the loop keeps its exact length
            cmd += ["-frame", str(f), f"+{ms}+{x0}+{y0}+0-b"]
        a.out.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(cmd + ["-loop", "0", "-bgcolor", "255,255,255,255", "-o", str(a.out)], check=True, capture_output=True)
    errs = verify(a.out, frames, [repeat for _, _, repeat in steps])
    psnr = min(e[0] for e in errs)
    worst = max(range(len(errs)), key=lambda i: errs[i][1])
    print(f"{a.out}: {len(frames)} frames in {len(steps)} WebP frames, {a.out.stat().st_size / 1e6:.2f} MB, "
          f"min PSNR {psnr:.1f} dB, worst block {errs[worst][1]:.2f} at frame {worst}")
    if errs[worst][1] > GATE or psnr < MIN_PSNR:
        sys.exit("verification failed")


if __name__ == "__main__":
    main()
