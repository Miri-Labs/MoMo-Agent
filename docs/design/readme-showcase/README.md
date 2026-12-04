# README product showcase

`docs/assets/watch-and-iphone-{en,zh}.png` and `docs/assets/mac-agent-{en,zh}.png` are rendered by [render.py](render.py) from the real app screenshots in [screens/](screens/).

## Style

- Light `#F5F5F7` background, SF Pro / PingFang type, one headline and one short subhead.
- Devices share one row and one caption baseline. Each caption is a short title and one gray line; no numbering or `·` lists.
- Mac windows keep their own chrome, with colored traffic lights and a soft window shadow. The front window covers only the back window's duplicate sidebar.
- Screenshots are placed without upscaling beyond about 1.05×. Re-capture a screen before making it larger.

## Sources

| File | Origin |
| --- | --- |
| `screens/iphone-*-{en,zh}.png` | Simulator screens cropped from the 2026-11-11 README artwork (340 × 738, 0.28× of 1206 × 2622). |
| `screens/mac-*-{en,zh}.png` | Mac window captures cropped from the same artwork (1136 × 806). |
| `screens/watch-recording-{en,zh}.png` | Native 46 mm Watch screenshots (416 × 496). |

The English screens still contain some Chinese demo content. Replace them with fresh English captures at native resolution when a demo dataset is available, then re-run the script.

## Render

The iPhone 17 Pro and Apple Watch bezels come from [Apple Design Resources](https://developer.apple.com/design/resources/) and are **not** committed: the license allows showing them in mock-ups of Apple-platform apps but not redistributing them. Download them yourself and put `iphone-17-pro-silver.png` (1350 × 2760) and `watch-s11-slate.png` (560 × 880) in one folder.

```sh
python3 docs/design/readme-showcase/render.py --bezels /path/to/bezels
```

Requires Google Chrome (headless screenshot) and Pillow. Copy lives in `COPY` at the top of the script.
