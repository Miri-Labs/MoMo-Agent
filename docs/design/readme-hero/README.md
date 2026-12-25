# README hero animations

16.0 s silent launch stories (1280 × 720, 30 fps) and their reduced-motion stills, built from [Film.tsx](Film.tsx) with real MoMo Watch and Mac captures plus fictional demo data:

- **Shipped README hero (`docs/assets/lunch-followup-{en,zh}.{webp,png}`):** coffee with Alex (`陈总`) → explicit promise to email the Q4 proposal PDF and book Tuesday, adjusted on the spot to **Thursday 10:00 AM** with **Claire (`林总监`) CC'd** → proactive Mac draft → one-click **Send & invite** → Apple Mail (Sent with PDF & CC) and the rescheduled Thursday 10:00 AM Apple Calendar invite appear on the desktop.
- **Optional developer variant (`main` / `main-zh` compositions in [Film.tsx](Film.tsx)):** lunch talk with Sam (`阿哲`) → explicit promise to cut signup to two steps while keeping the template picker for the first project → proactive Mac draft PR → one-click **Open draft PR** → MoMo confirms `studio/web#142` and the GitHub Draft PR opens with both code diffs and passing checks (renderable via the rebuild command below; binary assets are not checked in while the README features `lunch-followup`).

## Sources

- **Mac:** real `820 × 620` captures per scenario and language (proactive proposal card and confirmed `Proceeded` + follow-up reply), taken from the app in isolated `MOMO_UI_PREVIEW` mode against the loopback demo server (`../readme-showcase/demo`, `--chat lunch-pr|lunch-followup [--decided]`).
- **Watch:** the README showcase recording screenshot with lunchtime `12:18` and its meter redrawn from `CaptureDotsFrame` and `CaptureMeter` (29 × 15 dots, 10 Hz stepped clock, 0.72 decay) synchronized to the four spoken turns, plus `MoMoWatchMark` behind it. The bezel is Apple Design Resources' `watch-s11-slate.png`, which may be used in mock-ups but is not redistributed here.
- **Scenes:** original daylight backdrops in `scenes/lunch-table.jpg` (sunlit cafe table) and `scenes/mac-wallpaper.jpg` (airy macOS desktop wallpaper).

## Why a custom encoder

The previous animation smeared old shadows, bands, and faded cards because libwebp's lossy animation encoder blends partial frames and marks slightly-changed pixels as unchanged. [encode_webp.py](encode_webp.py) never blends across frames: each frame replaces the bounding box of every pixel that changed since the previous source frame (`dispose=none, blend=no`), so pixels outside that box remain exact by induction. Crisp UI patches stay **lossless** (`-lossless -z 9`, bit-exact `0` RGB error inside the patch); full-canvas transitions and large photographic wood/wallpaper patches use high-quality non-blending VP8 (`q=89`, `-sharp_yuv`), with automatic per-frame rescue (`q=92 → q=95 → lossless`) for any individual frame that needs extra headroom. Output is assembled into a temp file, decoded back frame-by-frame, and verified (`max 16×16 block <= 10/255`, `PSNR >= 42 dB`, `0` RGB error inside lossless patches) before atomically replacing the destination.

## Rebuild

Needs `MoMoAgentMacBeta` built as in [the showcase guide](../readme-showcase/README.md), `uv`, Node 22, `cwebp` / `webpmux` (`brew install webp`) and the Cinetic kit (built with kit `5b945a01ed71`).

```sh
# 1. a Cinetic film project with this film
node <cinetic>/kit/scripts/new-film.mjs /tmp/momo-hero --name MoMo
cp docs/design/readme-hero/Film.tsx /tmp/momo-hero/src/films/main/Film.tsx
#    in /tmp/momo-hero/src/films.ts: import { Film, FilmZh, FollowupEn, FollowupZh, duration, FPS }
#    and register main, main-zh, followup, followup-zh

# 2. stage the 820x620 Mac captures (both scenarios), scene backdrops, Watch screen and bezel
docs/design/readme-hero/capture.sh /tmp/momo-hero \
  "/path/to/MoMo Agent Beta.app/Contents/MacOS/MoMoAgentMac" /path/to/bezels

# 3. render PNG frames and encode the shipped README hero (swap in main:lunch-pr-en / main-zh:lunch-pr-zh for the developer variant)
cd /tmp/momo-hero
for spec in followup:lunch-followup-en followup-zh:lunch-followup-zh; do
  comp=${spec%%:*}; out=${spec##*:}
  npx remotion render src/index.ts $comp out/frames-$out --sequence --image-format=png --scale=0.6666666667
  uv run --with pillow --with numpy python3 <repo>/docs/design/readme-hero/encode_webp.py \
    out/frames-$out <repo>/docs/assets/$out.webp
  cp out/frames-$out/element-280.png <repo>/docs/assets/$out.png
done
```
