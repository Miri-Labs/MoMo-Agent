#!/usr/bin/env python3
"""Render App Store screenshots (iPhone 6.9" 1320x2868 + Apple Watch 416x496) for zh-Hans, en-US, ja, ko.

Usage:
  python3 docs/release/render-app-store-screenshots.py \
      --bezels <path-to-WatchMyLife-web>/assets/devices \
      --watch-ready-dir <path-to-WatchMyLife-web>/assets/guide \
      --out /path/to/output-dir
"""
import argparse
import os
import pathlib
import subprocess
import tempfile
from PIL import Image

HERE = pathlib.Path(__file__).resolve().parent
REPO = HERE.parents[1]
SCREENS = REPO / "docs/design/readme-showcase/screens"
DEFAULT_CHROME = os.environ.get(
    "MOMO_CHROME_BIN",
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
)

# CSS viewport 660x1434 at 2x scale => exact 1320x2868 px (Apple APP_IPHONE_67 6.9" spec).
CSS_W = 660
CSS_H = 1434

LOCALES = {
    "zh-Hans": {
        "lang": "zh-CN",
        "screen_loc": "zh",
        "watch_pills": ["Apple Watch", "iPhone", "Mac 本地转写"],
        "slides": [
            ("01-chat", "phone", "chat", "MoMo Agent", "问 MoMo，无需重述背景", "结合全天对话与记录，直接帮你推进事项"),
            ("02-today", "phone", "today", "今日专刊", "每天醒来的专属简报", "睡眠节律、今日脉络与待办，一页清晰呈现"),
            ("03-transcripts", "phone", "transcripts", "转录时间轴", "每一刻，有迹可循", "生活手账贴纸、说话人转写与一键原音回听"),
            ("04-memories", "phone", "memories", "长期记忆库", "自己生长的多级记忆", "人物、项目与习惯自动归档，完全留在自有设备"),
            ("05-watch", "watch_hero", "transcripts", "本地优先 · 三端协同", "抬腕无感录音，隐私属于你", "Apple Watch 离线录制，配对 Mac 本地转写"),
        ],
    },
    "en-US": {
        "lang": "en",
        "screen_loc": "en",
        "watch_pills": ["Apple Watch", "iPhone", "Local Mac CoreML"],
        "slides": [
            ("01-chat", "phone", "chat", "MoMo Agent", "Ask MoMo Anything", "Real answers from your day—no need to repeat context"),
            ("02-today", "phone", "today", "Today Digest", "Your Calm Daily Briefing", "Sleep rhythm, daily pulse, and action items in one view"),
            ("03-transcripts", "phone", "transcripts", "Transcripts", "Every Moment, Searchable", "Illustrated timeline, speaker transcripts, instant audio"),
            ("04-memories", "phone", "memories", "Memory Vault", "Memory That Organizes Itself", "Editable Markdown notes on your devices—zero cloud"),
            ("05-watch", "watch_hero", "transcripts", "Local-First Companion", "Captured on Wrist. Private on Mac.", "All-day Apple Watch capture with local macOS transcription"),
        ],
    },
    "ja": {
        "lang": "ja",
        "screen_loc": "en",
        "watch_pills": ["Apple Watch", "iPhone", "Mac ローカル文字起こし"],
        "slides": [
            ("01-chat", "phone", "chat", "MoMo Agent", "MoMo にそのまま相談", "日々の会話と記録をもとに、背景を説明し直さず次の一手へ"),
            ("02-today", "phone", "today", "今日ダイジェスト", "毎朝のパーソナル簡報", "睡眠リズム・予定・やることを 1 画面で整理"),
            ("03-transcripts", "phone", "transcripts", "文字起こし", "すべての瞬間を振り返る", "イラスト付きタイムライン、話者別記録、原音再生"),
            ("04-memories", "phone", "memories", "長期メモリ", "自動で育つ Markdown メモリ", "人物やプロジェクトを整理。データはすべて自分のデバイスに"),
            ("05-watch", "watch_hero", "transcripts", "ローカル優先", "手首で録音、<br>ローカルで完結", "Apple Watch の常時録音と<br>Mac ローカル処理で安心のプライバシー"),
        ],
    },
    "ko": {
        "lang": "ko",
        "screen_loc": "en",
        "watch_pills": ["Apple Watch", "iPhone", "Mac 로컬 전사"],
        "slides": [
            ("01-chat", "phone", "chat", "MoMo Agent", "배경 설명 없이 바로 질문", "하루의 대화와 기록을 바탕으로 자연스럽게 이어갑니다"),
            ("02-today", "phone", "today", "오늘 브리핑", "매일 아침 맞춤형 요약", "수면 리듬, 핵심 맥락, 오늘의 할 일을 한 화면에"),
            ("03-transcripts", "phone", "transcripts", "전사 타임라인", "모든 순간을 생생하게 회고", "일러스트 타임라인, 화자별 전사, 원음 즉시 재생"),
            ("04-memories", "phone", "memories", "장기 메모리", "스스로 정리되는 메모리 볼트", "인물·프로젝트별 Markdown 노트, 데이터는 내 기기에만 보관"),
            ("05-watch", "watch_hero", "transcripts", "로컬 우선 연동", "손목에서 녹음, 내 Mac에서 완성", "Apple Watch 상시 녹음과 Mac 로컬 전사로 완벽한 프라이버시"),
        ],
    },
}

CSS = f"""
* {{ margin: 0; padding: 0; box-sizing: border-box; }}
html, body {{
  width: {CSS_W}px;
  height: {CSS_H}px;
  overflow: hidden;
  background: linear-gradient(180deg, #F7F5F0 0%, #F2EFE8 100%);
}}
body {{
  font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "PingFang SC", "Hiragino Sans", "Apple SD Gothic Neo", sans-serif;
  color: #1A1A18;
  -webkit-font-smoothing: antialiased;
  position: relative;
}}
header {{
  position: absolute;
  top: 78px;
  left: 44px;
  right: 44px;
  text-align: center;
}}
.eyebrow {{
  display: inline-block;
  font-size: 16px;
  font-weight: 600;
  letter-spacing: 0.04em;
  color: #6B675E;
  padding: 6px 16px;
  border-radius: 999px;
  background: rgba(26, 26, 24, 0.06);
  margin-bottom: 20px;
}}
h1 {{
  font-size: 46px;
  font-weight: 700;
  letter-spacing: -0.025em;
  line-height: 1.16;
  color: #151513;
  text-wrap: balance;
}}
.sub {{
  margin: 16px auto 0;
  max-width: 550px;
  font-size: 22px;
  font-weight: 400;
  line-height: 1.42;
  color: #5C5952;
  text-wrap: balance;
}}
.dev {{ position: absolute; }}
.dev img, .dev .under {{ position: absolute; }}
.dev .bez {{ left: 0; top: 0; width: 100%; height: 100%; }}
.phone {{
  filter: drop-shadow(0 30px 44px rgba(24,22,18,.14)) drop-shadow(0 4px 10px rgba(24,22,18,.07));
}}
.watch {{
  filter: drop-shadow(0 28px 40px rgba(24,22,18,.18)) drop-shadow(0 4px 10px rgba(24,22,18,.08));
}}
.under {{ background: #000; }}
.badge-row {{
  position: absolute;
  bottom: 44px;
  left: 44px;
  right: 44px;
  display: flex;
  justify-content: center;
  gap: 12px;
}}
.pill {{
  font-size: 15px;
  font-weight: 500;
  color: #4A4741;
  background: rgba(255,255,255,0.82);
  border: 1px solid rgba(26,26,24,0.08);
  padding: 9px 16px;
  border-radius: 999px;
}}
"""


def phone_markup(screen_path, bezels, left, top, width):
    height = width * 2760 / 1350
    sx = width / 1350
    return f"""
<div class="dev phone" style="left:{left:.2f}px;top:{top:.2f}px;width:{width:.2f}px;height:{height:.2f}px">
  <div class="under" style="left:{66*sx:.2f}px;top:{63*sx:.2f}px;width:{1218*sx:.2f}px;height:{2634*sx:.2f}px;border-radius:{230*sx:.2f}px"></div>
  <img class="scr" src="{screen_path.as_uri()}"
       style="left:{72*sx:.2f}px;top:{69*sx:.2f}px;width:{1206*sx:.2f}px;height:{2622*sx:.2f}px;border-radius:{220*sx:.2f}px">
  <img class="bez" src="{(bezels / 'iphone-17-pro-silver.png').as_uri()}">
</div>"""


def watch_markup(screen_path, bezels, left, top, width):
    scale = width / 560.0
    height = 880.0 * scale
    return f"""
<div class="dev watch" style="left:{left:.2f}px;top:{top:.2f}px;width:{width:.2f}px;height:{height:.2f}px">
  <img class="scr" src="{screen_path.as_uri()}"
       style="left:{72*scale:.2f}px;top:{192*scale:.2f}px;width:{416*scale:.2f}px;height:{496*scale:.2f}px;border-radius:{20*scale:.2f}px">
  <img class="bez" src="{(bezels / 'watch-s11-slate.png').as_uri()}">
</div>"""


def build_slide_html(lang, screen_loc, kind, screen_key, eyebrow, title, sub, bezels, watch_pills=None):
    if kind == "phone":
        phone_w = 510.0
        left = (CSS_W - phone_w) / 2
        top = 342.0
        stage = phone_markup(SCREENS / f"iphone-{screen_key}-{screen_loc}.png", bezels, left, top, phone_w)
    else:
        # Watch + iPhone side-by-side with clean gap so neither device obscures UI text
        watch_w = 236.0
        watch_left = 24.0
        watch_top = 602.0
        phone_w = 356.0
        phone_left = 280.0
        phone_top = 428.0
        stage = (
            watch_markup(SCREENS / f"watch-recording-{screen_loc}.png", bezels, watch_left, watch_top, watch_w)
            + phone_markup(SCREENS / f"iphone-{screen_key}-{screen_loc}.png", bezels, phone_left, phone_top, phone_w)
        )
        pills = watch_pills or (
            ["Apple Watch", "iPhone", "Mac 本地转写"]
            if screen_loc == "zh"
            else ["Apple Watch", "iPhone", "Local Mac CoreML"]
        )
        stage += '<div class="badge-row">' + "".join(f'<span class="pill">{p}</span>' for p in pills) + "</div>"

    body = f"""
<header>
  <div class="eyebrow">{eyebrow}</div>
  <h1>{title}</h1>
  <p class="sub">{sub}</p>
</header>
{stage}
"""
    return f'<!doctype html><html lang="{lang}"><head><meta charset="utf-8"><style>{CSS}</style></head><body>{body}</body></html>'


def render_png(html, out_path, chrome_bin=DEFAULT_CHROME):
    with tempfile.TemporaryDirectory() as tmp:
        src = pathlib.Path(tmp) / "slide.html"
        shot = pathlib.Path(tmp) / "shot.png"
        src.write_text(html, encoding="utf-8")
        subprocess.run([
            chrome_bin,
            "--headless=new",
            "--disable-gpu",
            "--hide-scrollbars",
            "--allow-file-access-from-files",
            f"--user-data-dir={tmp}/profile",
            "--force-device-scale-factor=2",
            f"--window-size={CSS_W},{CSS_H}",
            f"--screenshot={shot}",
            src.as_uri(),
        ], check=True, capture_output=True)
        img = Image.open(shot).convert("RGB")
        assert img.size == (CSS_W * 2, CSS_H * 2), f"Unexpected size {img.size}"
        out_path.parent.mkdir(parents=True, exist_ok=True)
        img.save(out_path, format="PNG", optimize=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bezels", required=True, type=pathlib.Path)
    ap.add_argument("--watch-ready-dir", type=pathlib.Path, default=None)
    ap.add_argument("--chrome", default=DEFAULT_CHROME, help="Path to Chrome/Chromium executable (or set MOMO_CHROME_BIN)")
    ap.add_argument("--out", required=True, type=pathlib.Path)
    args = ap.parse_args()
    bezels = args.bezels.resolve()

    for locale, cfg in LOCALES.items():
        sloc = cfg["screen_loc"]
        iphone_dir = args.out / locale / "APP_IPHONE_67"
        for slug, kind, screen_key, eyebrow, title, sub in cfg["slides"]:
            html = build_slide_html(
                cfg["lang"], sloc, kind, screen_key, eyebrow, title, sub, bezels,
                watch_pills=cfg.get("watch_pills"),
            )
            out_file = iphone_dir / f"{slug}.png"
            render_png(html, out_file, chrome_bin=args.chrome)
            print("rendered", out_file)

        watch_dir = args.out / locale / "APP_WATCH_SERIES_10"
        watch_dir.mkdir(parents=True, exist_ok=True)
        w1 = Image.open(SCREENS / f"watch-recording-{sloc}.png").convert("RGB")
        assert w1.size == (416, 496), w1.size
        w1.save(watch_dir / "01-watch-recording.png", format="PNG", optimize=True)
        print("exported", watch_dir / "01-watch-recording.png")

        if args.watch_ready_dir:
            ready_src = args.watch_ready_dir / f"guide-watch-ready-{sloc}.webp"
            if ready_src.exists():
                w2 = Image.open(ready_src).convert("RGB")
                assert w2.size == (416, 496), w2.size
                w2.save(watch_dir / "02-watch-ready.png", format="PNG", optimize=True)
                print("exported", watch_dir / "02-watch-ready.png")


if __name__ == "__main__":
    main()
