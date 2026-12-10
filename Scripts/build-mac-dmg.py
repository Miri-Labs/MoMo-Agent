#!/usr/bin/env python3
"""Package a built and signed MoMo Agent.app into a polished Retina macOS .dmg installer.

Generates a HiDPI multi-resolution TIFF background (640x420 @1x + 1280x840 @2x)
using native CoreGraphics/AppKit typography, configures Finder icon layout and
custom volume icon, compresses to UDZO, verifies the disk image, and optionally
signs/notarizes the DMG and emits a companion .zip archive.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time

WINDOW_WIDTH = 640
WINDOW_HEIGHT = 420
TITLEBAR_HEIGHT = 28
ICON_SIZE = 112
APP_ICON_POS = (182, 186)
APPLICATIONS_ICON_POS = (458, 186)

BACKGROUND_RENDERER_SWIFT = r'''
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 4 else {
    fputs("Usage: render <version> <out1x> <out2x>\n", stderr)
    exit(2)
}

let version = CommandLine.arguments[1]
let out1x = CommandLine.arguments[2]
let out2x = CommandLine.arguments[3]

let width: CGFloat = 640
let height: CGFloat = 420

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> NSColor {
    NSColor(srgbRed: r / 255.0, green: g / 255.0, blue: b / 255.0, alpha: a)
}

// Convert top-left rect coordinates (matching Finder layout) to AppKit bottom-left coordinates.
func topRect(_ x: CGFloat, _ topY: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
    CGRect(x: x, y: height - topY - h, width: w, height: h)
}

func topPoint(_ x: CGFloat, _ topY: CGFloat) -> CGPoint {
    CGPoint(x: x, y: height - topY)
}

func render(scale: Int, to path: String) throws {
    let pxW = Int(width) * scale
    let pxH = Int(height) * scale
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pxW,
        pixelsHigh: pxH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw NSError(domain: "DMGBackground", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate bitmap"])
    }
    rep.size = NSSize(width: width, height: height)

    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
        throw NSError(domain: "DMGBackground", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create graphics context"])
    }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    let cg = nsCtx.cgContext
    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)
    cg.setAllowsFontSmoothing(true)
    cg.setShouldSmoothFonts(true)

    let colorSpace = CGColorSpaceCreateDeviceRGB()

    // 1. Warm minimalist paper base gradient (top -> bottom).
    let bgColors = [
        rgba(250, 250, 248).cgColor,
        rgba(243, 243, 239).cgColor,
    ] as CFArray
    if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
        cg.drawLinearGradient(
            bgGrad,
            start: topPoint(width / 2, 0),
            end: topPoint(width / 2, height),
            options: []
        )
    }

    // 2. Soft centered radial studio light behind the drop stage.
    let glowColors = [
        rgba(255, 255, 255, 0.92).cgColor,
        rgba(255, 255, 255, 0.0).cgColor,
    ] as CFArray
    if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
        let glowCenter = topPoint(width / 2, 200)
        cg.drawRadialGradient(
            glow,
            startCenter: glowCenter,
            startRadius: 10,
            endCenter: glowCenter,
            endRadius: 340,
            options: []
        )
    }

    // 3. Header: wordmark + version metadata.
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center

    let titleFont = NSFont.systemFont(ofSize: 22, weight: .medium)
    let titleAttrs: [NSAttributedString.Key: Any] = [
        .font: titleFont,
        .foregroundColor: rgba(24, 24, 27),
        .kern: -0.5,
        .paragraphStyle: paragraph,
    ]
    NSAttributedString(string: "MoMo Agent", attributes: titleAttrs)
        .draw(in: topRect(0, 26, width, 30))

    let metaFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
    let metaText = "v\(version)  ·  macOS Apple Silicon"
    let metaAttrs: [NSAttributedString.Key: Any] = [
        .font: metaFont,
        .foregroundColor: rgba(113, 113, 122),
        .kern: 0.15,
        .paragraphStyle: paragraph,
    ]
    NSAttributedString(string: metaText, attributes: metaAttrs)
        .draw(in: topRect(0, 58, width, 18))

    // 4. Unified soft-white stage card framing both icons and Finder labels cleanly.
    let stageRect = topRect(54, 96, width - 108, 218)
    let stagePath = CGPath(roundedRect: stageRect, cornerWidth: 26, cornerHeight: 26, transform: nil)

    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -4), blur: 20, color: rgba(0, 0, 0, 0.045).cgColor)
    cg.addPath(stagePath)
    cg.setFillColor(rgba(255, 255, 255, 0.86).cgColor)
    cg.fillPath()
    cg.restoreGState()

    cg.addPath(stagePath)
    cg.setStrokeColor(rgba(24, 24, 27, 0.075).cgColor)
    cg.setLineWidth(1.0)
    cg.strokePath()

    // Subtle dashed drop zone centered behind the Applications folder icon (top y=186, size 132x132).
    let targetBox = topRect(458 - 66, 186 - 66, 132, 132)
    let targetPath = CGPath(roundedRect: targetBox, cornerWidth: 28, cornerHeight: 28, transform: nil)
    cg.saveGState()
    cg.addPath(targetPath)
    cg.setFillColor(rgba(245, 245, 243, 0.52).cgColor)
    cg.fillPath()
    cg.addPath(targetPath)
    cg.setLineDash(phase: 0, lengths: [4.5, 4.5])
    cg.setStrokeColor(rgba(24, 24, 27, 0.14).cgColor)
    cg.setLineWidth(1.1)
    cg.strokePath()
    cg.restoreGState()

    // 5. Minimalist centered directional arrow pill (App -> Applications).
    let arrowTopY: CGFloat = 186
    let pillRect = topRect(288, arrowTopY - 22, 64, 44)
    let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 22, cornerHeight: 22, transform: nil)
    cg.addPath(pillPath)
    cg.setFillColor(rgba(244, 244, 241, 0.96).cgColor)
    cg.fillPath()
    cg.addPath(pillPath)
    cg.setStrokeColor(rgba(24, 24, 27, 0.075).cgColor)
    cg.setLineWidth(1.0)
    cg.strokePath()

    cg.saveGState()
    cg.setLineCap(.round)
    cg.setLineJoin(.round)
    cg.setLineWidth(2.1)
    cg.setStrokeColor(rgba(39, 39, 42, 0.72).cgColor)
    cg.move(to: topPoint(306, arrowTopY))
    cg.addLine(to: topPoint(333, arrowTopY))
    cg.strokePath()

    cg.move(to: topPoint(325.5, arrowTopY - 7.5))
    cg.addLine(to: topPoint(333.5, arrowTopY))
    cg.addLine(to: topPoint(325.5, arrowTopY + 7.5))
    cg.strokePath()
    cg.restoreGState()

    // 6. Bilingual bottom install caption.
    let zhHintFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    let zhHintAttrs: [NSAttributedString.Key: Any] = [
        .font: zhHintFont,
        .foregroundColor: rgba(39, 39, 42),
        .paragraphStyle: paragraph,
    ]
    NSAttributedString(string: "将 MoMo Agent 拖入 Applications 即可安装", attributes: zhHintAttrs)
        .draw(in: topRect(0, 334, width, 20))

    let enHintFont = NSFont.systemFont(ofSize: 11, weight: .regular)
    let enHintAttrs: [NSAttributedString.Key: Any] = [
        .font: enHintFont,
        .foregroundColor: rgba(113, 113, 122),
        .paragraphStyle: paragraph,
    ]
    NSAttributedString(string: "Drag MoMo Agent into Applications to install", attributes: enHintAttrs)
        .draw(in: topRect(0, 356, width, 18))

    let footFont = NSFont.systemFont(ofSize: 10, weight: .regular)
    let footAttrs: [NSAttributedString.Key: Any] = [
        .font: footFont,
        .foregroundColor: rgba(161, 161, 170),
        .kern: 0.25,
        .paragraphStyle: paragraph,
    ]
    NSAttributedString(string: "Local-First  ·  Self-Hosted  ·  momoagent.im", attributes: footAttrs)
        .draw(in: topRect(0, 382, width, 16))

    NSGraphicsContext.restoreGraphicsState()

    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "DMGBackground", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }
    try pngData.write(to: URL(fileURLWithPath: path))
}

try render(scale: 1, to: out1x)
try render(scale: 2, to: out2x)
'''


def run(*args, **kwargs):
    return subprocess.run([str(a) for a in args], check=True, **kwargs)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def read_app_version(app: Path) -> str:
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    return str(info.get('CFBundleShortVersionString') or '0.0.0')


def render_background_tiff(version: str, work_dir: Path, preview_bg: Path | None = None) -> Path:
    swift_file = work_dir / 'render_dmg_bg.swift'
    swift_file.write_text(BACKGROUND_RENDERER_SWIFT)
    bg_1x = work_dir / 'background@1x.png'
    bg_2x = work_dir / 'background@2x.png'
    bg_tiff = work_dir / 'background.tiff'
    run('swift', swift_file, version, bg_1x, bg_2x)
    run('tiffutil', '-cathidpicheck', bg_1x, bg_2x, '-out', bg_tiff)
    if preview_bg is not None:
        preview_bg.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(bg_2x, preview_bg)
    return bg_tiff


def detach_volume(device: str | None, mount_point: Path) -> None:
    targets = [t for t in (device, str(mount_point)) if t]
    for _ in range(4):
        if not mount_point.exists():
            return
        for target in targets:
            res = subprocess.run(['hdiutil', 'detach', target], capture_output=True, text=True)
            if res.returncode == 0:
                time.sleep(0.5)
                if not mount_point.exists():
                    return
        time.sleep(1.0)
    if mount_point.exists():
        for target in targets:
            subprocess.run(['hdiutil', 'detach', '-force', target], capture_output=True, text=True)
        time.sleep(0.5)


def configure_finder_window(volume_name: str, app_name: str, mount_point: Path) -> None:
    left = 200
    top = 140
    right = left + WINDOW_WIDTH
    bottom = top + WINDOW_HEIGHT + TITLEBAR_HEIGHT
    script = f'''
tell application "Finder"
    tell disk "{volume_name}"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {{{left}, {top}, {right}, {bottom}}}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to {ICON_SIZE}
        set text size of viewOptions to 13
        set background picture of viewOptions to file ".background:background.tiff"
        set position of item "{app_name}" of container window to {{{APP_ICON_POS[0]}, {APP_ICON_POS[1]}}}
        set position of item "Applications" of container window to {{{APPLICATIONS_ICON_POS[0]}, {APPLICATIONS_ICON_POS[1]}}}
        update without registering applications
        delay 2
        close
        open
        delay 1
        close
    end tell
end tell
'''
    run('osascript', '-e', script)
    ds_store = mount_point / '.DS_Store'
    deadline = time.time() + 8.0
    while time.time() < deadline:
        if ds_store.exists() and ds_store.stat().st_size > 0:
            break
        time.sleep(0.4)
    if not ds_store.exists() or ds_store.stat().st_size == 0:
        raise RuntimeError(f'Finder did not write {ds_store}')
    run('sync')


def build_dmg(
    app: Path,
    dmg_out: Path,
    volume_name: str,
    version: str | None,
    sign_identity: str | None,
    notarize_profile: str | None,
    zip_out: Path | None,
    preview_bg: Path | None,
) -> dict:
    app = app.resolve()
    if not (app / 'Contents/Info.plist').is_file():
        raise FileNotFoundError(f'Not a valid macOS .app bundle: {app}')

    resolved_version = version or read_app_version(app)
    dmg_out = dmg_out.resolve()
    dmg_out.parent.mkdir(parents=True, exist_ok=True)
    if dmg_out.exists():
        dmg_out.unlink()

    existing_mount = Path('/Volumes') / volume_name
    if existing_mount.exists():
        detach_volume(None, existing_mount)
        if existing_mount.exists():
            raise RuntimeError(f'Volume path already mounted and could not be detached: {existing_mount}')

    with tempfile.TemporaryDirectory(prefix='momo-dmg-build-') as temp:
        work = Path(temp)
        stage = work / 'stage'
        stage.mkdir()

        # Copy app preserving signatures, symlinks, and extended attributes.
        staged_app = stage / app.name
        run('ditto', app, staged_app)
        os.symlink('/Applications', stage / 'Applications')

        # Render multi-resolution Retina TIFF background.
        bg_dir = stage / '.background'
        bg_dir.mkdir()
        bg_tiff = render_background_tiff(resolved_version, work, preview_bg=preview_bg)
        shutil.copy2(bg_tiff, bg_dir / 'background.tiff')

        # Copy custom volume icon from app resources if present.
        icns_candidates = [
            app / 'Contents/Resources/MacAppIcon.icns',
            app / 'Contents/Resources/AppIcon.icns',
        ]
        icns_source = next((p for p in icns_candidates if p.is_file()), None)
        if icns_source is not None:
            shutil.copy2(icns_source, stage / '.VolumeIcon.icns')

        # Compute staging size with generous HFS+ headroom for .DS_Store and Finder metadata.
        stage_bytes = sum(p.stat().st_size for p in stage.rglob('*') if p.is_file() and not p.is_symlink())
        size_mb = max(64, int(stage_bytes / (1024 * 1024) * 1.25) + 40)

        rw_dmg = work / 'rw.dmg'
        run(
            'hdiutil', 'create',
            '-srcfolder', stage,
            '-volname', volume_name,
            '-fs', 'HFS+',
            '-fsargs', '-c c=64,a=16,e=16',
            '-format', 'UDRW',
            '-size', f'{size_mb}m',
            rw_dmg,
        )

        attach_xml = run(
            'hdiutil', 'attach',
            '-readwrite', '-noverify', '-noautoopen', '-plist',
            rw_dmg,
            capture_output=True,
        ).stdout
        attach_info = plistlib.loads(attach_xml)
        mount_point: Path | None = None
        device: str | None = None
        for entity in attach_info.get('system-entities', []):
            if entity.get('mount-point'):
                mount_point = Path(entity['mount-point'])
                device = entity.get('dev-entry')
                break
        if mount_point is None:
            raise RuntimeError('Failed to determine mounted DMG path')

        try:
            setfile = shutil.which('SetFile')
            if setfile:
                if (mount_point / '.VolumeIcon.icns').exists():
                    run(setfile, '-a', 'C', mount_point)
                    run(setfile, '-a', 'V', mount_point / '.VolumeIcon.icns')
                run(setfile, '-a', 'V', mount_point / '.background')

            configure_finder_window(volume_name, app.name, mount_point)

            # Remove Spotlight indexing folder if created during mount.
            fsevents = mount_point / '.fseventsd'
            if fsevents.exists():
                shutil.rmtree(fsevents, ignore_errors=True)
            run('sync')
        finally:
            detach_volume(device, mount_point)

        run(
            'hdiutil', 'convert', rw_dmg,
            '-format', 'UDZO',
            '-imagekey', 'zlib-level=9',
            '-o', dmg_out,
        )
        run('hdiutil', 'verify', dmg_out)

    if sign_identity:
        run('codesign', '--force', '--sign', sign_identity, dmg_out)
        run('codesign', '--verify', '--verbose=2', dmg_out)

    if notarize_profile:
        run('xcrun', 'notarytool', 'submit', dmg_out, '--keychain-profile', notarize_profile, '--wait')
        run('xcrun', 'stapler', 'staple', dmg_out)
        run('xcrun', 'stapler', 'validate', dmg_out)

    result: dict[str, object] = {
        'version': resolved_version,
        'dmg': {
            'path': str(dmg_out),
            'bytes': dmg_out.stat().st_size,
            'sha256': sha256_file(dmg_out),
        },
    }

    if zip_out is not None:
        zip_out = zip_out.resolve()
        zip_out.parent.mkdir(parents=True, exist_ok=True)
        if zip_out.exists():
            zip_out.unlink()
        run('ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', app, zip_out)
        result['zip'] = {
            'path': str(zip_out),
            'bytes': zip_out.stat().st_size,
            'sha256': sha256_file(zip_out),
        }

    return result


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', required=True, type=Path, help='Path to signed MoMo Agent.app')
    parser.add_argument('--dmg-out', required=True, type=Path, help='Output .dmg file path')
    parser.add_argument('--zip-out', type=Path, help='Optional companion .zip archive path')
    parser.add_argument('--volume-name', default='MoMo Agent', help='Mounted DMG volume name')
    parser.add_argument('--version', help='Override displayed version string (defaults to Info.plist)')
    parser.add_argument('--sign', help='Optional codesign identity for the final .dmg')
    parser.add_argument('--notarize-profile', help='Optional notarytool keychain profile for Developer ID notarization')
    parser.add_argument('--preview-bg', type=Path, help='Optional path to save rendered @2x background PNG for visual inspection')
    parser.add_argument('--render-bg-only', action='store_true', help='Only render --preview-bg and exit')
    args = parser.parse_args()

    if args.render_bg_only:
        if not args.preview_bg:
            parser.error('--render-bg-only requires --preview-bg')
        with tempfile.TemporaryDirectory(prefix='momo-dmg-bg-') as temp:
            ver = args.version or (read_app_version(args.app) if args.app.exists() else '0.8.34')
            render_background_tiff(ver, Path(temp), preview_bg=args.preview_bg)
        print(json.dumps({'preview_bg': str(args.preview_bg.resolve())}))
        return

    summary = build_dmg(
        app=args.app,
        dmg_out=args.dmg_out,
        volume_name=args.volume_name,
        version=args.version,
        sign_identity=args.sign,
        notarize_profile=args.notarize_profile,
        zip_out=args.zip_out,
        preview_bg=args.preview_bg,
    )
    print(json.dumps(summary, indent=2))


if __name__ == '__main__':
    main()
