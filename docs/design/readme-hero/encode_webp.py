#!/usr/bin/env python3
"""Encode a PNG frame sequence into a README animated WebP that cannot ghost, and prove it.

libwebp's animation encoder (img2webp, gif2webp, Pillow) blends lossy partial frames and treats pixels that changed
only a little as unchanged. Soft shadows and fades change a little on every frame, so the decoder keeps showing an
earlier state there: the smears the old README animation had. This encoder never asks the decoder to keep a pixel
whose source changed. Each frame replaces (no blending) the bounding box of every pixel that differs from the
previous source frame; pixels outside it are identical in the source, so the canvas stays exact by induction.
Identical frames are merged into a longer duration.

Every non-camera-motion frame (holds, Watch meter ticks, morphs, and pointer motion) is encoded lossless so every
readable UI state is bit-exact; fast full-canvas camera moves use high-quality lossy VP8.

Every output is decoded and compared with its sources: no 16x16 block of any frame may differ from its source by
more than GATE, no frame may fall under MIN_PSNR, and every held frame must be bit-exact (0.0 luma error).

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
MOVING_Q = 78
GATE = 10.0      # max mean error (0-255) of any 16x16 block of any frame
HOLD_GATE = 0.0  # non-camera-motion frames are lossless, so every held pixel must match its source exactly
MIN_PSNR = 42.0


def load(path: pathlib.Path) -> np.ndarray:
    return np.asarray(Image.open(path).convert("RGB"))


def plan(frames: list[pathlib.Path]):
    """[(index, box (x0, y0, x1, y1), lossless, repeat)]: box is the region to replace (WebP offsets must be even).

    First collapse identical consecutive frames into runs, then assign quality:
    - Frame 0 and any static hold (repeat >= 2): full canvas, lossless (bit-exact while reading).
    - First small-patch frame right after a full-canvas camera move: full canvas, lossless (locks the settled stage).
    - Small local updates during a hold (Watch meter, morph, pointer): tight changed box, lossless.
    - Large camera-motion frames (>40% of canvas changed): changed box, lossy MOVING_Q.
    """
    first = load(frames[0])
    h, w = first.shape[:2]
    runs = [[0, (0, 0, w, h), 1]]
    prev = first
    for i in range(1, len(frames)):
        cur = load(frames[i])
        changed = np.any(cur != prev, axis=2)
        prev = cur
        if not changed.any():
            runs[-1][2] += 1
            continue
        ys, xs = np.nonzero(changed)
        box = (int(xs.min()) & ~1, int(ys.min()) & ~1, int(xs.max()) + 1, int(ys.max()) + 1)
        runs.append([i, box, 1])

    out = []
    moving = False
    for idx, (i, box, repeat) in enumerate(runs):
        big = (box[2] - box[0]) * (box[3] - box[1]) > 0.4 * w * h
        if idx == 0 or repeat >= 2:
            out.append((i, (0, 0, w, h), True, repeat))
            moving = False
        elif big:
            out.append((i, box, False, repeat))
            moving = True
        else:
            out.append((i, (0, 0, w, h) if moving else box, True, repeat))
            moving = False
    return out


def decoded_frames(webp: pathlib.Path, repeats: list[int]):
    """Every source frame's decoded picture (each merged WebP frame expanded back to its source frames)."""
    for frame, repeat in zip(ImageSequence.Iterator(Image.open(webp)), repeats, strict=True):
        rgb = np.asarray(frame.convert("RGB"), dtype=np.float32)
        for _ in range(repeat):
            yield rgb


def blocks(d: np.ndarray, n: int) -> np.ndarray:
    h, w = (d.shape[0] // n) * n, (d.shape[1] // n) * n
    return d[:h, :w].reshape(h // n, n, w // n, n).mean(axis=(1, 3))


def verify(webp: pathlib.Path, frames: list[pathlib.Path], repeats: list[int]):
    """Per frame: standard RGB PSNR, worst 16x16-block mean RGB error, and worst 2x2-block luma error (0-255)."""
    luma_w = np.array([0.2126, 0.7152, 0.0722], dtype=np.float32)
    out = []
    for a, src in zip(decoded_frames(webp, repeats), frames, strict=True):
        d = a - load(src).astype(np.float32)
        mse = float((d ** 2).mean())
        e = np.abs(d).mean(axis=2)
        luma = np.abs(d @ luma_w)
        out.append((99.0 if mse == 0 else 10 * np.log10(255 ** 2 / mse), float(blocks(e, 16).max()), float(blocks(luma, 2).max())))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("frames", type=pathlib.Path)
    ap.add_argument("out", type=pathlib.Path)
    a = ap.parse_args()
    frames = sorted(a.frames.glob("*.png"))
    if not frames:
        sys.exit(f"no PNG frames in {a.frames}")
    steps = plan(frames)
    with tempfile.TemporaryDirectory() as tmp:
        tmp = pathlib.Path(tmp)

        def encode(step):
            i, (x0, y0, x1, y1), lossless, _ = step
            png, webp = tmp / f"{i:05d}.png", tmp / f"{i:05d}.webp"
            Image.open(frames[i]).convert("RGB").crop((x0, y0, x1, y1)).save(png)
            if lossless:
                cmd = ["cwebp", "-quiet", "-lossless", "-z", "9", str(png), "-o", str(webp)]
            else:
                cmd = ["cwebp", "-quiet", "-q", str(MOVING_Q), "-m", "6", "-sharp_yuv", str(png), "-o", str(webp)]
            subprocess.run(cmd, check=True)
            return webp

        with concurrent.futures.ThreadPoolExecutor() as pool:
            files = list(pool.map(encode, steps))
        cmd = ["webpmux"]
        for (i, (x0, y0, _, _), _, repeat), f in zip(steps, files):
            ms = round((i + repeat) * 1000 / FPS) - round(i * 1000 / FPS)
            cmd += ["-frame", str(f), f"+{ms}+{x0}+{y0}+0-b"]
        a.out.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(cmd + ["-loop", "0", "-bgcolor", "255,255,255,255", "-o", str(a.out)], check=True, capture_output=True)

    errs = verify(a.out, frames, [repeat for *_, repeat in steps])
    is_hold = [lossless for _, _, lossless, repeat in steps for _ in range(repeat)]
    psnr = min(e[0] for e in errs)
    worst = max(range(len(errs)), key=lambda i: errs[i][1])
    held = max((i for i in range(len(errs)) if is_hold[i]), key=lambda i: errs[i][2])
    lossless_n = sum(1 for _, _, lossless, _ in steps if lossless)
    print(f"{a.out}: {len(frames)} frames in {len(steps)} WebP frames ({lossless_n} lossless), "
          f"{a.out.stat().st_size / 1e6:.2f} MB, min PSNR {psnr:.1f} dB, "
          f"worst block {errs[worst][1]:.2f} at frame {worst}, "
          f"worst held 2x2 luma {errs[held][2]:.1f} at frame {held}")
    if errs[worst][1] > GATE or psnr < MIN_PSNR or errs[held][2] > HOLD_GATE:
        sys.exit("verification failed")


if __name__ == "__main__":
    main()
