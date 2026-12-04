#!/usr/bin/env python3
"""Render the README product showcase images (EN + ZH).

Usage:
  python3 docs/design/readme-showcase/render.py --bezels /path/to/apple-bezels

The bezel directory must contain `iphone-17-pro-silver.png` (1350x2760, screen
1206x2622 at 72,69) and `watch-s11-slate.png` (560x880, screen 416x496 at
72,192) from Apple Design Resources. Bezels are not committed; see README.md.
Writes docs/assets/watch-and-iphone-{en,zh}.png and mac-agent-{en,zh}.png.
"""
import argparse
import pathlib
import subprocess
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
REPO = HERE.parents[2]
SCREENS = HERE / "screens"
ASSETS = REPO / "docs/assets"
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

COPY = {
    "en": {
        "lang": "en",
        "mobile_title": "Captured on your wrist. Remembered on your iPhone.",
        "mobile_sub": "Record all day. MoMo turns what matters into reminders, a journal, and lasting memory.",
        "watch": ("Capture", "All-day recording, one-tap mark"),
        "chat": ("Ask MoMo", "Turns what you said into reminders"),
        "transcripts": ("Look back", "Transcripts with daily stickers"),
        "memories": ("Remember", "Memory that organizes itself"),
        "mac_title": "Your Mac runs the agent. Your life stays home.",
        "mac_sub": "Speech, memory, and agent work run on your own Mac, with the AI plan you already have.",
        "mac_chat": ("Chat that gets things done", "Commitments become Apple Reminders"),
        "mac_memories": ("A memory vault", "Linked notes that cite the original audio"),
    },
    "zh": {
        "lang": "zh-CN",
        "mobile_title": "手表负责记录，iPhone 帮你记住。",
        "mobile_sub": "全天录音，MoMo 把要紧的事变成提醒、手账和长期记忆。",
        "watch": ("记录", "全天候录音，一键标记"),
        "chat": ("问 MoMo", "说过的事，自动变成提醒"),
        "transcripts": ("回看", "转录时间线与当日贴纸"),
        "memories": ("记住", "自己整理的多级记忆"),
        "mac_title": "Agent 跑在你的 Mac 上，生活数据留在家里。",
        "mac_sub": "语音识别、记忆整理和 Agent 任务都在你的 Mac 上运行，复用已有的 AI 订阅。",
        "mac_chat": ("会办事的对话", "答应的事，写进提醒事项"),
        "mac_memories": ("记忆库", "双向链接，引用原声"),
    },
}

BASE_CSS = """
* { margin: 0; padding: 0; box-sizing: border-box; }
html, body { width: 1000px; height: %(h)dpx; overflow: hidden; background: #f5f5f7; }
body { font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "PingFang SC", sans-serif;
       color: #1d1d1f; -webkit-font-smoothing: antialiased; position: relative; }
header { position: absolute; top: 48px; left: 0; right: 0; text-align: center; }
h1 { font-size: 34px; font-weight: 600; letter-spacing: -0.022em; line-height: 1.15; }
header p { margin: 12px auto 0; max-width: 820px; text-wrap: balance; font-size: 16px; line-height: 1.45;
           color: #6e6e73; letter-spacing: -0.01em; }
.cap { position: absolute; text-align: center; width: 240px; margin-left: -120px; }
.cap b { display: block; font-size: 16px; font-weight: 600; letter-spacing: -0.015em; }
.cap span { display: block; margin-top: 4px; font-size: 12.5px; color: #6e6e73; letter-spacing: -0.005em; }
"""


def caption(cx, top, pair):
    return f'<div class="cap" style="left:{cx}px;top:{top}px"><b>{pair[0]}</b><span>{pair[1]}</span></div>'


def mobile_html(loc, bezels):
    c = COPY[loc]
    phone_w = 198.0
    phone_h = phone_w * 2760 / 1350
    sx = phone_w / 1350
    watch_scale = 140 / 416  # watch screen 140 CSS px wide
    watch_w, watch_h = 560 * watch_scale, 880 * watch_scale
    row_top = 150
    gap = 34
    total = watch_w + 3 * phone_w + 3 * gap
    x = (1000 - total) / 2
    parts, caps = [], []
    cap_top = row_top + phone_h + 30
    # Watch, vertically centred on the phones.
    wy = row_top + (phone_h - watch_h) / 2
    parts.append(f"""
<div class="dev watch" style="left:{x}px;top:{wy}px;width:{watch_w}px;height:{watch_h}px">
  <img class="scr" src="{SCREENS}/watch-recording-{loc}.png"
       style="left:{72*watch_scale}px;top:{192*watch_scale}px;width:{416*watch_scale}px;height:{496*watch_scale}px;border-radius:{20*watch_scale}px">
  <img class="bez" src="{bezels}/watch-s11-slate.png">
</div>""")
    caps.append(caption(x + watch_w / 2, cap_top, c["watch"]))
    x += watch_w + gap
    for key in ("chat", "transcripts", "memories"):
        parts.append(f"""
<div class="dev phone" style="left:{x}px;top:{row_top}px;width:{phone_w}px;height:{phone_h}px">
  <div class="under" style="left:{66*sx}px;top:{63*sx}px;width:{1218*sx}px;height:{2634*sx}px;border-radius:{230*sx}px"></div>
  <img class="scr" src="{SCREENS}/iphone-{key}-{loc}.png"
       style="left:{72*sx}px;top:{69*sx}px;width:{1206*sx}px;height:{2622*sx}px;border-radius:{220*sx}px">
  <img class="bez" src="{bezels}/iphone-17-pro-silver.png">
</div>""")
        caps.append(caption(x + phone_w / 2, cap_top, c[key]))
        x += phone_w + gap
    height = int(cap_top + 44 + 44)
    css = BASE_CSS % {"h": height} + """
.dev { position: absolute; }
.dev img, .dev .under { position: absolute; }
.dev .bez { left: 0; top: 0; width: 100%; height: 100%; }
.phone { filter: drop-shadow(0 18px 28px rgba(0,0,0,.10)) drop-shadow(0 2px 4px rgba(0,0,0,.06)); }
.watch { filter: drop-shadow(0 16px 24px rgba(0,0,0,.14)); }
.under { background: #000; }
"""
    body = f"<header><h1>{c['mobile_title']}</h1><p>{c['mobile_sub']}</p></header>" + "".join(parts) + "".join(caps)
    return page(c["lang"], css, body), height


def mac_html(loc):
    c = COPY[loc]
    scale = 0.85
    w, h = 1136 / 2 * scale, 806 / 2 * scale  # source is 2x
    overlap = round(w * 0.238)  # front window covers only the back window's sidebar
    total = 2 * w - overlap
    left_x = (1000 - total) / 2
    right_x = left_x + w - overlap
    back_top = front_top = 152
    k = w / 1136  # source px -> CSS px

    def lights():
        dots = []
        for cx, color in ((16, "#ff5f57"), (43, "#febc2e"), (69.5, "#28c840")):
            d = 15 * k
            dots.append(f'<i style="left:{cx*k - d/2}px;top:{15*k - d/2}px;width:{d}px;height:{d}px;background:{color}"></i>')
        return "".join(dots)

    win = """
<div class="win" style="left:{x}px;top:{y}px;width:{w}px;height:{h}px">
  <img src="{src}">{lights}
</div>"""
    body = f"<header><h1>{c['mac_title']}</h1><p>{c['mac_sub']}</p></header>"
    body += win.format(x=right_x, y=back_top, w=w, h=h, src=f"{SCREENS}/mac-memories-{loc}.png", lights=lights())
    body += win.format(x=left_x, y=front_top, w=w, h=h, src=f"{SCREENS}/mac-chat-{loc}.png", lights=lights())
    cap_top = front_top + h + 30
    body += caption(left_x + w / 2, cap_top, c["mac_chat"])
    body += caption(right_x + overlap + (w - overlap) / 2, cap_top, c["mac_memories"])
    height = int(cap_top + 44 + 44)
    css = BASE_CSS % {"h": height} + f"""
.win {{ position: absolute; border-radius: {14*k*2:.2f}px; overflow: hidden; background: #fff;
       box-shadow: 0 0 0 0.5px rgba(0,0,0,.18), 0 22px 48px rgba(0,0,0,.16), 0 4px 12px rgba(0,0,0,.06); }}
.win img {{ display: block; width: 100%; height: 100%; }}
.win i {{ position: absolute; border-radius: 50%; box-shadow: inset 0 0 0 0.5px rgba(0,0,0,.12); }}
"""
    return page(c["lang"], css, body), height


def page(lang, css, body):
    return f'<!doctype html><html lang="{lang}"><head><meta charset="utf-8"><style>{css}</style></head><body>{body}</body></html>'


def render(html, height, out):
    with tempfile.TemporaryDirectory() as tmp:
        src = pathlib.Path(tmp) / "page.html"
        src.write_text(html, encoding="utf-8")
        shot = pathlib.Path(tmp) / "shot.png"
        subprocess.run([
            CHROME, "--headless=new", "--disable-gpu", "--hide-scrollbars", "--allow-file-access-from-files",
            f"--user-data-dir={tmp}/profile", "--force-device-scale-factor=2",
            f"--window-size=1000,{height}", f"--screenshot={shot}", src.as_uri(),
        ], check=True, capture_output=True)
        # Re-encode as an optimized palette-free PNG.
        from PIL import Image
        Image.open(shot).convert("RGB").save(out, optimize=True)
    print("wrote", out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bezels", required=True, type=pathlib.Path)
    ap.add_argument("--out", type=pathlib.Path, default=ASSETS)
    a = ap.parse_args()
    for loc in ("en", "zh"):
        render(*mobile_html(loc, a.bezels.resolve()), a.out / f"watch-and-iphone-{loc}.png")
        render(*mac_html(loc), a.out / f"mac-agent-{loc}.png")


if __name__ == "__main__":
    main()
