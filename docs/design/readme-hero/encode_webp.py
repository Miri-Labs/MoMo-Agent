#!/usr/bin/env python3
"""Encode a PNG frame sequence into a README animated WebP that cannot ghost, and prove it.

libwebp's animation encoder (img2webp, gif2webp, Pillow) blends lossy partial frames and treats pixels that changed
only a little as unchanged. Soft shadows and fades change a little on every frame, so the decoder keeps showing an
earlier state there: the smears the old README animation had. This encoder never asks the decoder to keep a pixel
whose source changed. Each frame replaces (no blending) the bounding box of every pixel that differs from the
previous source frame; pixels outside it are identical in the source, so the canvas stays exact by induction.
Identical frames are merged into a longer duration.

Crisp UI patches (Watch meter ticks, Act 2 headline, and Mac clicks) stay lossless (-lossless -z 9) with 0 RGB error
inside the replaced patch; full-canvas transitions and large photographic wood/wallpaper patches fall back to
high-quality non-blending VP8 (LOSSY_Q, -sharp_yuv) so total file size stays compact with zero ghosting.

Output is assembled into a temp file, decoded back frame-by-frame, and verified before atomically replacing `out`:
no 16x16 block of any frame may stray by more than GATE, no frame may fall under MIN_PSNR, and every lossless patch
must match its source bit-for-bit (0).

  uv run --with pillow --with numpy python3 encode_webp.py out/frames-en docs/assets/lunch-pr-en.webp
"""
import argparse
import concurrent.futures
import pathlib
import shutil
import subprocess
import sys
import tempfile

import numpy as np
from PIL import Image, ImageSequence

FPS = 30
LOSSY_Q = 91
PHOTO_LOSSLESS_LIMIT = 18_000  # lossless patches larger than this are photographic; use LOSSY_Q if <40% size
GATE = 10.0  # max mean error (0-255) of any 16x16 block of any frame
MIN_PSNR = 42.0


def load(path: pathlib.Path) -> np.ndarray:
    return np.asarray(Image.open(path).convert("RGB"))


def plan(frames: list[pathlib.Path]):
    """[(index, box (x0, y0, x1, y1), prefer_lossless, repeat)]: box is the region to replace (even WebP offsets).

    Collapse identical consecutive frames into runs, then flag single-frame >40% canvas moves as lossy and redraw the
    full canvas on the first settled frame after a move so any transition noise is cleared cleanly.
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
        if idx > 0 and repeat == 1 and big:
            out.append((i, box, False, repeat))
            moving = True
        else:
            out.append((i, (0, 0, w, h) if moving else box, True, repeat))
            moving = False
    return out


def cwebp_lossy(src: pathlib.Path, dst: pathlib.Path):
    subprocess.run(["cwebp", "-quiet", "-q", str(LOSSY_Q), "-m", "6", "-sharp_yuv", str(src), "-o", str(dst)], check=True)


def decoded_frames(webp: pathlib.Path, repeats: list[int]):
    """Every source frame's decoded picture (each merged WebP frame expanded back to its source frames)."""
    for frame, repeat in zip(ImageSequence.Iterator(Image.open(webp)), repeats, strict=True):
        rgb = np.asarray(frame.convert("RGB"), dtype=np.float32)
        for _ in range(repeat):
            yield rgb


def blocks16(d: np.ndarray) -> np.ndarray:
    h, w = (d.shape[0] // 16) * 16, (d.shape[1] // 16) * 16
    return d[:h, :w].reshape(h // 16, 16, w // 16, 16).mean(axis=(1, 3))


def verify(webp: pathlib.Path, frames: list[pathlib.Path], steps, actual_lossless: list[bool]):
    """Per frame: standard RGB PSNR, worst 16x16-block mean RGB error, and max RGB error inside lossless patches."""
    repeats = [repeat for *_, repeat in steps]
    boxes = [box for _, box, _, repeat in steps for _ in range(repeat)]
    ll_flags = [ll for ll, (_, _, _, repeat) in zip(actual_lossless, steps, strict=True) for _ in range(repeat)]
    out = []
    for a, src, (x0, y0, x1, y1), ll in zip(decoded_frames(webp, repeats), frames, boxes, ll_flags, strict=True):
        d = a - load(src).astype(np.float32)
        mse = float((d ** 2).mean())
        abs_d = np.abs(d)
        patch_err = float(abs_d[y0:y1, x0:x1].max()) if ll else 0.0
        out.append((99.0 if mse == 0 else 10 * np.log10(255 ** 2 / mse), float(blocks16(abs_d.mean(axis=2)).max()), patch_err))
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
            i, (x0, y0, x1, y1), prefer_ll, _ = step
            png, webp = tmp / f"{i:05d}.png", tmp / f"{i:05d}.webp"
            Image.open(frames[i]).convert("RGB").crop((x0, y0, x1, y1)).save(png)
            if prefer_ll:
                subprocess.run(["cwebp", "-quiet", "-lossless", "-z", "9", str(png), "-o", str(webp)], check=True)
                if webp.stat().st_size > PHOTO_LOSSLESS_LIMIT:
                    alt = tmp / f"{i:05d}.q.webp"
                    cwebp_lossy(png, alt)
                    if alt.stat().st_size < webp.stat().st_size * 0.40:
                        alt.replace(webp)
                        return webp, False
                return webp, True
            cwebp_lossy(png, webp)
            return webp, False

        with concurrent.futures.ThreadPoolExecutor() as pool:
            encoded = list(pool.map(encode, steps))
        files = [f for f, _ in encoded]
        actual_lossless = [ll for _, ll in encoded]
        cmd = ["webpmux"]
        for (i, (x0, y0, _, _), _, repeat), f in zip(steps, files, strict=True):
            ms = round((i + repeat) * 1000 / FPS) - round(i * 1000 / FPS)
            cmd += ["-frame", str(f), f"+{ms}+{x0}+{y0}+0-b"]
        staged = tmp / "out.webp"
        subprocess.run(cmd + ["-loop", "0", "-bgcolor", "255,255,255,255", "-o", str(staged)], check=True, capture_output=True)

        errs = verify(staged, frames, steps, actual_lossless)
        psnr = min(e[0] for e in errs)
        worst = max(range(len(errs)), key=lambda i: errs[i][1])
        worst_ll_err = max(e[2] for e in errs)
        lossless_n = sum(actual_lossless)
        lossy_n = len(steps) - lossless_n
        ll_note = f"max lossless patch RGB err {worst_ll_err:.0f}" if lossless_n else "no lossless patches"
        print(f"{a.out}: {len(frames)} frames in {len(steps)} WebP frames ({lossless_n} lossless, {lossy_n} lossy), "
              f"{staged.stat().st_size / 1e6:.2f} MB, min PSNR {psnr:.1f} dB, "
              f"worst block {errs[worst][1]:.2f} at frame {worst}, {ll_note}")
        if errs[worst][1] > GATE or psnr < MIN_PSNR or worst_ll_err > 0:
            sys.exit("verification failed")
        a.out.parent.mkdir(parents=True, exist_ok=True)
        shutil.move(str(staged), str(a.out))


if __name__ == "__main__":
    main()
