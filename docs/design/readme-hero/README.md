# README hero animation

`docs/assets/lunch-pr-{en,zh}.webp` (1280 × 720, 30 fps, 15.0 s loop) and their reduced-motion stills `lunch-pr-{en,zh}.png` tell the lunch-to-PR launch story at the top of the READMEs. Everything product-facing in them is the real app with fictional demo data:

- **Mac:** two real `820 × 620` captures of the chat per language (MoMo's proactive PR message and the confirmed `Proceeded` card), taken from the app in isolated `MOMO_UI_PREVIEW` mode against the loopback demo server (`../readme-showcase/demo`, `--chat lunch-pr [--decided]`).
- **Watch:** the README showcase recording screenshot with lunchtime `12:18` and its meter redrawn from `CaptureDotsFrame` and `CaptureMeter` (29 × 15 dots, 10 Hz stepped clock, 0.72 decay) synchronized to the four lunch turns, plus `MoMoWatchMark` behind it. The bezel is Apple Design Resources' `watch-s11-slate.png`, which may be used in mock-ups but is not redistributed here.
- **Scenes:** original daylight backdrops in `scenes/lunch-table.jpg` (sunlit cafe table) and `scenes/mac-wallpaper.jpg` (airy macOS desktop wallpaper).
- **Motion:** [Film.tsx](Film.tsx), a Remotion film built on the Cinetic kit in three acts (no zoom whooshes, no crossfade text overprints):
  1. **Lunch (`12:18`)**: on a sunlit cafe table while Apple Watch records, Sam raises the signup drop-off and you explicitly promise to cut it to email and a code after lunch while keeping the template picker for the first project.
  2. **The turn (`12:18 → 14:48`)**: the clock rolls forward onto one calm daylight headline (*"Back at your desk. MoMo beat you to it."* / *"回到工位，MoMo 已经替你写好了。"*) with the ready branch pill.
  3. **Back at Mac (`Today, 2:48 PM`)**: a lifelike macOS desktop with menu bar, proactive top-right notification banner, and the full `820 × 620` real MoMo Mac window already waiting with zero user prompt; the pointer presses **Open draft PR**, the card re-renders as **Proceeded**, and a soft daylight breath loops seamlessly to `f = 0` (exact 150-tick Watch waveform period).

## Why a custom encoder

The previous animation smeared old shadows, bands, and faded cards because libwebp's lossy animation encoder blends partial frames and marks slightly-changed pixels as unchanged. [encode_webp.py](encode_webp.py) never blends across frames: each frame replaces the bounding box of every pixel that changed since the previous source frame (`dispose=none, blend=no`), so pixels outside that box remain exact by induction. Every UI patch (Watch meter ticks, Act 2 headline, Mac clicks and `Proceeded` swap) stays **lossless** (`-lossless -z 9`, bit-exact `0` RGB error inside the patch); full-canvas transitions and large photographic wood/wallpaper patches use high-quality non-blending VP8 (`q=91`, `-sharp_yuv`) to keep total size compact with zero ghosting. After encoding to a temp file, it decodes every frame back and fails without overwriting the target if any 16 × 16 block strays by more than `10/255`, any frame drops under `42 dB` PSNR, or any lossless patch has non-zero RGB error (`0`).

## Rebuild

Needs `MoMoAgentMacBeta` built as in [the showcase guide](../readme-showcase/README.md) (the Beta bundle keeps its preferences apart from a daily install), `uv`, Node 22, `cwebp` / `webpmux` (`brew install webp`) and the Cinetic kit (built with kit `5b945a01ed71`).

```sh
# 1. a Cinetic film project with this film
node <cinetic>/kit/scripts/new-film.mjs /tmp/momo-hero --name MoMo
cp docs/design/readme-hero/Film.tsx /tmp/momo-hero/src/films/main/Film.tsx
#    in /tmp/momo-hero/src/films.ts: import { Film, FilmZh, duration, FPS } and register
#    main: { component: Film, duration, fps: FPS }, 'main-zh': { component: FilmZh, duration, fps: FPS }

# 2. stage the 820x620 Mac captures, scene backdrops, Watch screen and bezel (keep the mouse off the app window)
docs/design/readme-hero/capture.sh /tmp/momo-hero \
  "/path/to/MoMo Agent Beta.app/Contents/MacOS/MoMoAgentMac" /path/to/bezels

# 3. render PNG frames and encode
cd /tmp/momo-hero
for c in main:en main-zh:zh; do
  npx remotion render src/index.ts ${c%%:*} out/frames-${c##*:} --sequence --image-format=png --scale=0.6666666667
  uv run --with pillow --with numpy python3 <repo>/docs/design/readme-hero/encode_webp.py \
    out/frames-${c##*:} <repo>/docs/assets/lunch-pr-${c##*:}.webp
done
#    reduced-motion stills: frame 300 of each sequence (settled notification + Mac app), saved as docs/assets/lunch-pr-{en,zh}.png
```
