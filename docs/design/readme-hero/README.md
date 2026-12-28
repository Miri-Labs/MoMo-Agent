# README hero animations

Two 16.0 s silent launch stories (30 fps) rendered from the same responsive Remotion source [Film.tsx](Film.tsx) with real MoMo Watch and Mac captures plus fictional demo data — supporting both **16:9 landscape** (`1280 × 720` WebP + reduced-motion PNG for GitHub README) and **9:16 portrait** (`1080 × 1920` MP4 for mobile/social):

- **Everyday workplace scenario (`docs/assets/lunch-followup-{en,zh}.{webp,png}`):** coffee with Alex (`陈总`) → explicit promise to email the Q4 proposal PDF and book Tuesday, adjusted on the spot to **Thursday 10:00 AM** with **Claire (`林总监`) CC'd** → Mac opens on empty Chat and MoMo proactively pops up the prepared draft → one-click **Send & invite** → confirmation reply pops in, then Apple Mail (Sent with PDF & CC) and the rescheduled Thursday 10:00 AM Apple Calendar invite open on the desktop.
- **Developer scenario (`docs/assets/lunch-pr-{en,zh}.{webp,png}`):** lunch talk with Sam (`阿哲`) → explicit promise to cut signup to two steps while keeping the template picker for the first project → Mac opens on empty Chat and MoMo proactively pops up the draft PR card → one-click **Open draft PR** → confirmation reply pops in (`studio/web#142`), then Safari opens the GitHub Draft PR with both code diffs and passing checks.

## Sources

- **Mac:** real `820 × 620` captures per language and scenario (`empty` chat state, proactive proposal card, and confirmed `Proceeded` + follow-up reply), taken from the app in isolated `MOMO_UI_PREVIEW` mode against the loopback demo server (`../readme-showcase/demo`, `--chat empty|lunch-pr|lunch-followup [--decided]`).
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
#    and register main, main-zh, followup, followup-zh (plus *-vertical with width: 1080, height: 1920)

# 2. stage the 820x620 Mac captures (empty + both scenarios), scene backdrops, Watch screen and bezel
docs/design/readme-hero/capture.sh /tmp/momo-hero \
  "/path/to/MoMo Agent Beta.app/Contents/MacOS/MoMoAgentMac" /path/to/bezels

# 3. render 16:9 PNG frames and encode README WebPs + reduced-motion stills
cd /tmp/momo-hero
for spec in followup:lunch-followup-en followup-zh:lunch-followup-zh main:lunch-pr-en main-zh:lunch-pr-zh; do
  comp=${spec%%:*}; out=${spec##*:}
  npx remotion render src/index.ts $comp out/frames-$out --sequence --image-format=png --scale=0.6666666667
  uv run --with pillow --with numpy python3 <repo>/docs/design/readme-hero/encode_webp.py \
    out/frames-$out <repo>/docs/assets/$out.webp
  cp out/frames-$out/element-288.png <repo>/docs/assets/$out.png
done

# 4. (optional) render 9:16 portrait MP4s (1080x1920) for mobile/social sharing
for spec in followup-vertical:momo-followup-en-9x16 followup-zh-vertical:momo-followup-zh-9x16 main-vertical:momo-pr-en-9x16 main-zh-vertical:momo-pr-zh-9x16; do
  comp=${spec%%:*}; out=${spec##*:}
  npx remotion render src/index.ts $comp out/vertical/$out.mp4 --codec=h264 --crf=17 --pixel-format=yuv420p
done
```
