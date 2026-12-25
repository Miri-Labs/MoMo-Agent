# README hero animation

`docs/assets/lunch-pr-{en,zh}.webp` (1280 × 720, 30 fps, 12.0 s loop) and their reduced-motion stills `lunch-pr-{en,zh}.png` show the lunch-to-PR scenario at the top of the READMEs. Everything in them is the real product with fictional demo data:

- **Mac:** two real `820 × 620` captures of the chat per language (the prepared PR message and the confirmed card), taken from the app in isolated `MOMO_UI_PREVIEW` mode against the loopback demo server (`../readme-showcase/demo`, `--chat lunch-pr [--decided]`).
- **Watch:** the README showcase recording screenshot with lunchtime `12:18` and its meter redrawn from `CaptureDotsFrame` and `CaptureMeter` (29 × 15 dots, 10 Hz scroll, 0.72 decay) synchronized to the three spoken lunch turns, plus `MoMoWatchMark` behind it. The bezel is Apple Design Resources' `watch-s11-slate.png`, which may be used in mock-ups but is not redistributed here.
- **Motion:** [Film.tsx](Film.tsx), a Remotion film built on the Cinetic kit — two acts connected by calm horizontal pushes (no zoom whooshes):
  1. **Lunch (`12:18`)**: two people talk through cutting signup to two steps and keeping the template picker for the first project while Apple Watch records in sync; subtle highlights catch both spoken decisions.
  2. **Back at Mac (`Today, 2:48 PM`)**: the full `820 × 620` Mac window arrives at native readable scale with the PR draft already prepared; the pointer presses **Open draft PR**, the card re-renders as **Proceeded**, and the stage glides back to the Watch (exact 120-tick loop seam).

## Why a custom encoder

The previous animation smeared old shadows, bands, and faded cards because libwebp's lossy animation encoder blends partial frames and marks slightly-changed pixels as unchanged. [encode_webp.py](encode_webp.py) never blends across frames: each frame replaces the bounding box of every pixel that changed since the previous source frame (`dispose=none, blend=no`), so pixels outside that box remain exact by induction. Every non-push frame (all of Act 1 and Act 2: Watch meter ticks, dialogue turns, highlights, holds, and pointer frames) is encoded **lossless** (`-lossless -z 9`) so every readable UI state is bit-exact; only the two 0.8 s horizontal pushes use high-quality lossy VP8 (`q=78`). After encoding, it decodes every frame back and fails if any 16 × 16 block strays by more than `10/255`, any frame drops under `42 dB` PSNR, or any lossless frame has non-zero RGB error (`0`).

## Rebuild

Needs `MoMoAgentMacBeta` built as in [the showcase guide](../readme-showcase/README.md) (the Beta bundle keeps its preferences apart from a daily install), `uv`, Node 22, `cwebp` / `webpmux` (`brew install webp`) and the Cinetic kit (built with kit `5b945a01ed71`).

```sh
# 1. a Cinetic film project with this film
node <cinetic>/kit/scripts/new-film.mjs /tmp/momo-hero --name MoMo
cp docs/design/readme-hero/Film.tsx /tmp/momo-hero/src/films/main/Film.tsx
#    in /tmp/momo-hero/src/films.ts: import { Film, FilmZh, duration, FPS } and register
#    main: { component: Film, duration, fps: FPS }, 'main-zh': { component: FilmZh, duration, fps: FPS }

# 2. stage the 820x620 Mac captures, the Watch screen and the bezel (keep the mouse off the app window so hover
#    feedback icons stay hidden)
docs/design/readme-hero/capture.sh /tmp/momo-hero \
  "/path/to/MoMo Agent Beta.app/Contents/MacOS/MoMoAgentMac" /path/to/bezels

# 3. render PNG frames and encode
cd /tmp/momo-hero
for c in main:en main-zh:zh; do
  npx remotion render src/index.ts ${c%%:*} out/frames-${c##*:} --sequence --image-format=png --scale=0.6666667
  uv run --with pillow --with numpy python3 <repo>/docs/design/readme-hero/encode_webp.py \
    out/frames-${c##*:} <repo>/docs/assets/lunch-pr-${c##*:}.webp
done
#    reduced-motion stills: frame 200 of each sequence, saved as docs/assets/lunch-pr-{en,zh}.png
```
