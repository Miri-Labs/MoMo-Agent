#!/bin/zsh
# Stage every picture the README hero film uses into a Cinetic film project's public/ folder.
#   docs/design/readme-hero/capture.sh <film-project> "<path>/MoMo Agent Beta.app/Contents/MacOS/MoMoAgentMac" <bezels-dir>
# Mac: the real app in isolated MOMO_UI_PREVIEW mode (820x620) against the fictional loopback demo server.
# Watch: the README showcase screenshot with its clock and meter areas cleared; the film draws 12:18 and the meter.
set -eu
FILM=${1:?film project}; APP=${2:?MoMoAgentMac binary}; BEZELS=${3:?folder with watch-s11-slate.png}
REPO=${0:A:h:h:h:h}
DEMO=$REPO/docs/design/readme-showcase/demo
srv=""; dir=""
cleanup() { [[ -n $srv ]] && kill $srv 2>/dev/null || true; [[ -n $dir ]] && rm -rf "$dir"; }
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM
mkdir -p "$FILM/public/mac" "$FILM/public/watch" "$FILM/public/scenes"
port=19470
snap() {
  local scenario=$1 lang=$2 out=$3 extra=${4:-}
  port=$((port + 10)); dir=$(mktemp -d)
  local args=(--lang "$lang" --port "$port" --dir "$dir" --chat "$scenario")
  [[ -n $extra ]] && args+=("$extra")
  uv run --quiet --with aiohttp python3 "$DEMO/server.py" "${args[@]}" >"$dir/server.log" 2>&1 &
  srv=$!
  for _ in {1..50}; do [ -f "$dir/mac/connection.json" ] && break; sleep 0.2; done
  if [ ! -f "$dir/mac/connection.json" ] || ! kill -0 $srv 2>/dev/null; then
    echo "demo server failed on port $port ($scenario $lang $extra):" >&2
    cat "$dir/server.log" >&2
    exit 1
  fi
  local applang=zh-Hans locale=zh_CN
  [ "$lang" = en ] && applang=en locale=en_US
  rm -f "$out"
  TZ=Asia/Shanghai MOMO_UI_PREVIEW=1 MOMO_PREVIEW_SIZE=820x620 "$APP" --data-dir "$dir/mac" --selection chat --snapshot "$out" \
    -AppleLanguages "($applang)" -AppleLocale "$locale" >/dev/null 2>&1 || true
  kill $srv 2>/dev/null || true; wait $srv 2>/dev/null || true; srv=""
  rm -rf "$dir"; dir=""
  [ -s "$out" ] || { echo "capture failed: $scenario $lang $extra" >&2; exit 1; }
}
for lang in en zh; do
  snap empty "$lang" "$FILM/public/mac/mac-$lang-empty.png"
done
for scenario in lunch-pr lunch-followup; do
  [ "$scenario" = lunch-pr ] && prefix="mac" || prefix="mac-followup"
  for lang in en zh; do
    snap "$scenario" "$lang" "$FILM/public/mac/$prefix-$lang-card.png"
    snap "$scenario" "$lang" "$FILM/public/mac/$prefix-$lang-decided.png" --decided
  done
done
cp "$BEZELS/watch-s11-slate.png" "$FILM/public/watch/bezel.png"
cp "$REPO/Apps/WatchApp/Resources/Assets.xcassets/MoMoWatchMark.imageset/MoMoWatchMark.svg" "$FILM/public/watch/mark.svg"
cp "$REPO/docs/design/readme-hero/scenes/lunch-table.jpg" "$FILM/public/scenes/lunch-table.jpg"
cp "$REPO/docs/design/readme-hero/scenes/mac-wallpaper.jpg" "$FILM/public/scenes/mac-wallpaper.jpg"
uv run --quiet --with pillow python3 - "$REPO/docs/design/readme-showcase/screens" "$FILM/public/watch" <<'EOF'
import sys
from PIL import Image, ImageDraw
src, out = sys.argv[1:]
for lang in ("en", "zh"):
    im = Image.open(f"{src}/watch-recording-{lang}.png").convert("RGB")
    d = ImageDraw.Draw(im)
    d.rectangle((140, 28, 276, 76), fill=(22, 21, 18))   # clock replaced with 12:18 in Film.tsx
    d.rectangle((0, 157, 416, 425), fill=(22, 21, 18))  # CaptureDotsFrame and the mark
    im.save(f"{out}/screen-{lang}.png")
EOF
echo "staged into $FILM/public"
