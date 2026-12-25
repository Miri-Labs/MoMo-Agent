# README hero animation

`docs/assets/lunch-pr-{en,zh}.webp` (1280 × 720, 30 fps, 10.4 s loop) and their reduced-motion stills `lunch-pr-{en,zh}.png` show the lunch-to-PR scenario at the top of the READMEs. Everything in them is the real product with fictional demo data:

- **Mac:** three real captures of the chat per language (empty, the PR message, the confirmed card), taken from the app in isolated `MOMO_UI_PREVIEW` mode against the loopback demo server (`../readme-showcase/demo`, `--chat lunch-pr [--decided]` / `--chat empty`).
- **Watch:** the README showcase recording screenshot; the film redraws its meter from `CaptureDotsFrame` and `CaptureMeter` (29 × 15 dots, 10 Hz scroll, 0.72 decay) and the `MoMoWatchMark` behind it. The bezel is Apple Design Resources' `watch-s11-slate.png`, which may be used in mock-ups but is not redistributed here.
- **Motion:** [Film.tsx](Film.tsx), a Remotion film built on the Cinetic kit: Watch close-up, travel to the Mac, the empty-chat MoMo moves into the header as the message arrives, push into the card, the pointer presses **Open draft PR**, the card re-renders as **Proceeded**, the camera swings back to the Watch (the loop seam; the Mac resets while it is off screen).

## Why a custom encoder

The previous animation smeared old shadows and cards (most visibly a grey card left on the Mac after it faded). libwebp's animation encoder blends lossy partial frames and treats pixels that changed only slightly as unchanged, so soft shadows, fades and slow drifts keep an earlier state on screen. [encode_webp.py](encode_webp.py) never asks the decoder to keep a pixel whose source changed: each frame replaces the bounding box of every changed pixel without blending, so everything outside it is identical by construction. It then decodes the result and fails if any 16 × 16 block of any frame strays from its source (gate 10/255) or any frame drops under 40 dB PSNR. The film's holds are also exactly still apart from the meter and the pointer, which keeps the file small.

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
  python3 <repo>/docs/design/readme-hero/encode_webp.py out/frames-${c##*:} <repo>/docs/assets/lunch-pr-${c##*:}.webp
done
#    reduced-motion stills: frame 196 of each sequence, saved as docs/assets/lunch-pr-{en,zh}.png
```
