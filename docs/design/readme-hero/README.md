# README hero animation

`docs/assets/lunch-pr-{en,zh}.webp` (1280 × 720, 30 fps, 10.0 s loop) and their reduced-motion stills `lunch-pr-{en,zh}.png` show the lunch-to-PR scenario at the top of the READMEs. Everything in them is the real product with fictional demo data:

- **Mac:** three real captures of the chat per language (empty, the PR message, the confirmed card), taken from the app in isolated `MOMO_UI_PREVIEW` mode against the loopback demo server (`../readme-showcase/demo`, `--chat lunch-pr [--decided]` / `--chat empty`).
- **Watch:** the README showcase recording screenshot; the film redraws its meter from `CaptureDotsFrame` and `CaptureMeter` (29 × 15 dots, 10 Hz scroll, 0.72 decay) and the `MoMoWatchMark` behind it. The bezel is Apple Design Resources' `watch-s11-slate.png`, which may be used in mock-ups but is not redistributed here.
- **Motion:** [Film.tsx](Film.tsx), a Remotion film built on the Cinetic kit: Watch and Mac side-by-side on one `#F5F5F7` stage → empty-chat MoMo mascot and wordmark glide into the header as the PR message rises → camera leans in to frame the message and decision card cleanly on white → pointer presses **Open draft PR** → card re-renders as **Proceeded** and pointer exits → camera leans back and the message tucks away as MoMo returns to the center (exact 100-tick loop seam).

## Why a custom encoder

The previous animation smeared old shadows, bands, and faded cards because libwebp's lossy animation encoder blends partial frames and marks slightly-changed pixels as unchanged. [encode_webp.py](encode_webp.py) never blends across frames: each frame replaces the bounding box of every pixel that changed since the previous source frame (`dispose=none, blend=no`), so pixels outside that box remain exact by induction. Every non-camera-motion frame (static holds, Watch meter updates, morphs, and pointer frames) is encoded **lossless** (`-lossless -z 9`) so every readable UI state is bit-exact; fast camera-zoom frames use high-quality lossy VP8 (`q=78`). After encoding, it decodes every frame back and fails if any 16 × 16 block strays by more than `10/255`, any frame drops under `42 dB` PSNR, or any lossless frame has non-zero RGB error (`0`).

## Rebuild

Needs `MoMoAgentMacBeta` built as in [the showcase guide](../readme-showcase/README.md) (the Beta bundle keeps its preferences apart from a daily install), `uv`, Node 22, `cwebp` / `webpmux` (`brew install webp`) and the Cinetic kit (built with kit `5b945a01ed71`).

```sh
# 1. a Cinetic film project with this film
node <cinetic>/kit/scripts/new-film.mjs /tmp/momo-hero --name MoMo
cp docs/design/readme-hero/Film.tsx /tmp/momo-hero/src/films/main/Film.tsx
#    in /tmp/momo-hero/src/films.ts: import { Film, FilmZh, duration, FPS } and register
#    main: { component: Film, duration, fps: FPS }, 'main-zh': { component: FilmZh, duration, fps: FPS }

# 2. stage the captures, the Watch screen and the bezel (keep the mouse off the app window: a hover shows the
#    message's feedback button; the empty-chat MoMo idles, so its eyes can differ between runs)
docs/design/readme-hero/capture.sh /tmp/momo-hero \
  "/path/to/MoMo Agent Beta.app/Contents/MacOS/MoMoAgentMac" /path/to/bezels

# 3. render PNG frames and encode
cd /tmp/momo-hero
for c in main:en main-zh:zh; do
  npx remotion render src/index.ts ${c%%:*} out/frames-${c##*:} --sequence --image-format=png --scale=0.6666667
  uv run --with pillow --with numpy python3 <repo>/docs/design/readme-hero/encode_webp.py out/frames-${c##*:} <repo>/docs/assets/lunch-pr-${c##*:}.webp
done
#    reduced-motion stills: frame 100 of each sequence, saved as docs/assets/lunch-pr-{en,zh}.png
```
