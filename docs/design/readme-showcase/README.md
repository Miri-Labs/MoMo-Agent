# README product showcase

`docs/assets/watch-and-iphone-{en,zh}.png` and `docs/assets/mac-agent-{en,zh}.png` are rendered by [render.py](render.py) from real app screenshots in [screens/](screens/), captured against the isolated fictional demo server in [demo/](demo/).

## Style

- Light `#F5F5F7` background, SF Pro / PingFang type, one headline and one short subhead.
- Mobile image: Apple Watch + four iPhones (Chat, Today, Transcripts, Memories) in one row with one shared caption baseline. No numbering or `·` lists.
- Mac image: two overlapping Retina windows (Today in front, Memory Vault behind), with native macOS traffic lights and soft window shadows. The front window hides only the back window's duplicate icon rail.
- All source screens are captured at native Retina resolution (`1206×2622` iPhone, `416×496` Watch, `2120×1504` Mac) so rendering always downsamples cleanly without upscaling.

## Capturing fresh screens

The demo dataset in `demo/content.py` and `demo/images/` is 100% fictional (invented people, projects, places, and generated artwork) and never reads real user data.

1. Start the loopback demo server (`zh` or `en`):
   ```sh
   python3 docs/design/readme-showcase/demo/server.py --lang en --port 19410 --dir /tmp/momo-readme-demo-en
   ```
2. **iPhone (`1206×2622`)**: Build `MoMoAgent` (Debug, iOS Simulator), boot an iPhone 18 Pro simulator with `simctl status_bar ... --time 9:41 --batteryState discharging --batteryLevel 100`, and launch each tab via `demo/launch-phone.sh <udid> <demo-dir> <chat|today|transcripts|memory> <zh|en>`.
3. **Apple Watch (`416×496`)**: Build `MoMoAgentWatch` (Debug, watchOS Simulator) and launch with `MOMO_WATCH_TEST_RUN_ID=<uuid>` and `MOMO_WATCH_TEST_AUTOSTART=1`.
4. **Mac (`2120×1504`)**: Build `MoMoAgentMacBeta` (Beta) and run in isolated live-preview mode with `--snapshot`:
   ```sh
   MOMO_UI_PREVIEW=1 MOMO_PREVIEW_MEMORY_ID=n0 MOMO_PREVIEW_OPEN_DETAIL=1 \
     "/path/to/MoMo Agent Beta.app/Contents/MacOS/MoMoAgentMac" \
     --data-dir /tmp/momo-readme-demo-en/mac --selection memory \
     --snapshot docs/design/readme-showcase/screens/mac-memories-en.png \
     -AppleLanguages "(en)" -AppleLocale en_US
   ```

## Render

The iPhone 17 Pro and Apple Watch bezels come from [Apple Design Resources](https://developer.apple.com/design/resources/) and are **not** committed: the license allows showing them in mock-ups of Apple-platform apps but not redistributing them. Download them yourself and put `iphone-17-pro-silver.png` (1350 × 2760) and `watch-s11-slate.png` (560 × 880) in one folder.

```sh
python3 docs/design/readme-showcase/render.py --bezels /path/to/bezels
```

Requires Google Chrome (headless screenshot) and Pillow. Copy lives in `COPY` at the top of the script.
