// MoMo README hero: a 10 s silent loop on one stage. The Watch records on the left the whole time; on the Mac,
// MoMo wakes with a PR draft, the camera leans in to read it, the person presses Open draft PR, the card turns to
// Proceeded, the camera leans back and the message folds back into MoMo (the loop seam).
// Every pixel of UI is the real product: Mac captures from the isolated demo server, the Watch screen from its
// screenshot, the Watch meter redrawn from CaptureDotsFrame / CaptureMeter.
import React from 'react';
import { AbsoluteFill, Img, staticFile, useCurrentFrame } from 'remotion';
import { approach, at, clamp, ease, logScale, mix, Pointer, rand } from '../../kit';

type Lang = 'en' | 'zh';
export const FPS = 30;
const N = 300; // 10 s; the Watch meter's 10 Hz scroll repeats every 100 ticks

const T = {
  morph: 18, // the empty-chat MoMo glides into the header
  morphDur: 18,
  rise: 30, // the message rises once MoMo has cleared the timestamp (no text overlap)
  push: 50, // lean in to the message
  read: 84,
  ptrIn: 124, // enters in the last 0.8 s of the read window
  ptrAt: 148,
  click: 152,
  swap: 154, // the card re-renders as "Proceeded"
  ptrOut: 154, // begins easing out on release so it never lingers under the shorter card
  pull: 206, // lean back
  wide: 240,
  fold: 248, // the message tucks away
  unmorph: 254, // MoMo returns to the middle of the empty chat
  rest: 274,
} as const;
// read by the Cinetic kit's `frames.mjs joins` review tool
export const JOINS = [
  { at: T.morph, len: 24 },
  { at: T.push, len: T.read - T.push },
  { at: T.click - 3, len: 14 },
  { at: T.pull, len: T.wide - T.pull },
  { at: T.fold, len: T.rest - T.fold },
];

// ---- stage (1920 x 1080 units) ---------------------------------------------------------------------------
// Side-by-side with symmetric outer margins (~133 px) and a clean 67 px gap so the Watch never clips the Mac sidebar.
const GROUND = '#F5F5F7';
const MAC = { scale: 1220 / 2120, left: 568, top: 107 }; // capture 2120 x 1504 px (1060 x 752 pt @2x)
const WATCH = { scale: 620 / 880, left: 112, top: 230 }; // bezel 560 x 880, screen 416 x 496 at 72,192
const mac = (x: number, y: number) => ({ x: MAC.left + x * MAC.scale, y: MAC.top + y * MAC.scale });

// ---- camera: wide, lean in on the message, lean back. Holds are exactly still apart from the meter and the
// pointer: an animated WebP stores only what changes, and slow sub-pixel drift is what lossy frames smear.
// At zoom 2.26 centered on Mac y=510, viewport spans Mac y=95..925 — safely below the gray titlebar (y<=89)
// so all four edges of the close-up are pure white #FFFFFF with ~8% horizontal margins around the bubble.
type Cam = { x: number; y: number; zoom: number };
const WIDE: Cam = { x: 960, y: 540, zoom: 1 };
const CLOSE: Cam = { ...mac(1057.5, 510), zoom: 2.26 };
const camAt = (f: number): Cam => {
  const p = f < T.pull ? ease.glide(clamp((f - T.push) / (T.read - T.push))) : 1 - ease.glide(clamp((f - T.pull) / (T.wide - T.pull)));
  return { x: mix(p, WIDE.x, CLOSE.x), y: mix(p, WIDE.y, CLOSE.y), zoom: logScale(WIDE.zoom, CLOSE.zoom, p) };
};

// ---- Watch -----------------------------------------------------------------------------------------------
const INK = 'rgb(243,238,229)'; // MoMoPalette.ink on watchOS
const TICKS = (N / FPS) * 10;
const COLS = 29;
const ROWS = 15;
// a lunch conversation as the meter sees it: phrases of syllables, short pauses, CaptureMeter's 0.72 decay
const SAMPLES = (() => {
  const raw: number[] = [];
  let seed = 7;
  while (raw.length < TICKS * 2) {
    const phrase = 6 + Math.floor(rand(seed++) * 9);
    for (let i = 0; i < phrase; i++) raw.push(i % 2 === 0 ? 0.35 + 0.6 * rand(seed++) : 0.1 + 0.3 * rand(seed++));
    const pause = 2 + Math.floor(rand(seed++) * 4);
    for (let i = 0; i < pause; i++) raw.push(0);
  }
  const out: number[] = [];
  let last = 0;
  for (const v of raw.slice(0, TICKS * 2)) {
    const decayed = last * 0.72;
    last = Math.max(v, decayed > 0.02 ? decayed : 0);
    out.push(last);
  }
  return out.slice(TICKS); // the second period, with the decay carried in from the first
})();
const sampleAt = (t: number) => {
  const i = Math.floor(t);
  return mix(t - i, SAMPLES[((i % TICKS) + TICKS) % TICKS], SAMPLES[(((i + 1) % TICKS) + TICKS) % TICKS]);
};

const Meter: React.FC = () => {
  const u = (useCurrentFrame() * 10) / FPS;
  // CaptureDotsFrame in the screenshot's pixels: columns 416 / 29 wide from x -4.07, rows 17 high from y 160.5
  const hp = 416 / COLS;
  const pitch = Math.min(hp, 17);
  const dots: React.ReactNode[] = [];
  for (let c = 0; c < COLS; c++) {
    const s = sampleAt(u - (COLS - 1) + c);
    for (let r = 0; r < ROWS; r++) {
      const i = s > 0.02 ? Math.max(0, 1 - Math.abs(r - 7) / (0.75 + s * 7)) : 0;
      dots.push(<circle key={`${c}-${r}`} cx={-4.07 + hp * (c + 0.5)} cy={160.5 + 17 * (r + 0.5)} r={pitch * (0.085 + i * 0.255)} fill={INK} fillOpacity={0.16 + i * 0.84} />);
    }
  }
  return (
    <svg width={416} height={496} style={{ position: 'absolute', left: 0, top: 0 }}>
      {dots}
    </svg>
  );
};

const Watch: React.FC<{ lang: Lang }> = ({ lang }) => (
  <div
    style={{
      position: 'absolute',
      left: 0,
      top: 0,
      width: 560,
      height: 880,
      transformOrigin: '0 0',
      transform: `translate(${WATCH.left}px, ${WATCH.top}px) scale(${WATCH.scale})`,
      filter: 'drop-shadow(0 24px 34px rgba(0,0,0,.15)) drop-shadow(0 4px 8px rgba(0,0,0,.07))',
    }}
  >
    <div style={{ position: 'absolute', left: 72, top: 192, width: 416, height: 496, borderRadius: 20, overflow: 'hidden', background: 'rgb(22,21,18)' }}>
      <Img src={staticFile(`watch/screen-${lang}.png`)} style={{ position: 'absolute', width: 416, height: 496 }} />
      {/* MoMoWatchMark: 82 pt, ink at 0.22, centred on the meter */}
      <div
        style={{
          position: 'absolute',
          left: 204 - 82,
          top: 288 - 82,
          width: 164,
          height: 164,
          background: INK,
          opacity: 0.22,
          WebkitMaskImage: `url(${staticFile('watch/mark.svg')})`,
          WebkitMaskSize: 'contain',
          WebkitMaskRepeat: 'no-repeat',
          WebkitMaskPosition: 'center',
        }}
      />
      <Meter />
    </div>
    <Img src={staticFile('watch/bezel.png')} style={{ position: 'absolute', width: 560, height: 880 }} />
  </div>
);

// ---- Mac -------------------------------------------------------------------------------------------------
type Box = { x: number; y: number; w: number; h: number };
const Crop: React.FC<{ src: string; box: Box; style?: React.CSSProperties }> = ({ src, box, style }) => (
  <div style={{ position: 'absolute', left: box.x, top: box.y, width: box.w, height: box.h, overflow: 'hidden', ...style }}>
    <Img src={src} style={{ position: 'absolute', left: -box.x, top: -box.y, width: 2120, height: 1504, maxWidth: 'none' }} />
  </div>
);
const Blank: React.FC<{ box: Box }> = ({ box }) => <div style={{ position: 'absolute', left: box.x, top: box.y, width: box.w, height: box.h, background: '#fff' }} />;
const HEADER: Box = { x: 436, y: 120, w: 1244, h: 170 }; // MoMo in the chat header
const MESSAGE: Box = { x: 436, y: 295, w: 1244, h: 595 }; // timestamp + bubble
const AVATAR_CLEAR: Box = { x: 1020, y: 555, w: 212, h: 350 };
// Mascot (size 136 -> 54, k=0.4055) and wordmark (size 22 -> 12, k=0.579) scale at different ratios in DesktopChat,
// so morph them independently to land pixel-exact on the header with zero snap.
const MASCOT: Box = { x: 1030, y: 560, w: 192, h: 202 };
const WORDMARK: Box = { x: 1055, y: 848, w: 142, h: 48 };
const M_MORPH = { from: { cx: 1126, cy: 660.5 }, to: { cx: 1128, cy: 174 }, k: 0.4055 };
const W_MORPH = { from: { cx: 1126, cy: 871.5 }, to: { cx: 1125.5, cy: 258.5 }, k: 0.579 };
const BUTTON: Record<Lang, Box> = { en: { x: 494, y: 747, w: 240, h: 66 }, zh: { x: 494, y: 747, w: 184, h: 66 } };

const morphStyle = (box: Box, spec: { from: { cx: number; cy: number }; to: { cx: number; cy: number }; k: number }, m: number): React.CSSProperties => ({
  transformOrigin: `${spec.from.cx - box.x}px ${spec.from.cy - box.y}px`,
  transform: `translate(${mix(m, 0, spec.to.cx - spec.from.cx)}px, ${mix(m, 0, spec.to.cy - spec.from.cy)}px) scale(${logScale(1, spec.k, m)})`,
});

const MacWindow: React.FC<{ lang: Lang }> = ({ lang }) => {
  const f = useCurrentFrame();
  const img = (state: string) => staticFile(`mac/mac-${lang}-${state}.png`);
  // m: 0 = MoMo in the middle of the empty chat, 1 = MoMo in the header
  const m = f < T.unmorph ? ease.inOut(clamp((f - T.morph) / T.morphDur)) : 1 - ease.inOut(clamp((f - T.unmorph) / (T.rest - T.unmorph)));
  const fold = ease.inOut(clamp((f - T.fold) / 12));
  const hasMessage = f >= T.rise && fold < 1;
  const moving = m > 0 && m < 1;
  const press = at(f, T.click - 3, 3, ease.out) - at(f, T.click, 6, ease.out); // the app's :active scale(.96)
  const rise = approach(f, T.rise, 5);
  const b = BUTTON[lang];
  return (
    <div
      style={{
        position: 'absolute',
        left: 0,
        top: 0,
        width: 2120,
        height: 1504,
        transformOrigin: '0 0',
        transform: `translate(${MAC.left}px, ${MAC.top}px) scale(${MAC.scale})`,
        borderRadius: 20,
        overflow: 'hidden',
        background: '#fff',
        boxShadow: '0 0 0 1px rgba(0,0,0,.14), 0 44px 96px rgba(0,0,0,.13), 0 8px 24px rgba(0,0,0,.06)',
      }}
    >
      <Img src={img('empty')} style={{ position: 'absolute', width: 2120, height: 1504 }} />
      {m > 0 && <Blank box={AVATAR_CLEAR} />}
      {hasMessage && (
        <Crop
          src={img(f < T.swap ? 'card' : 'decided')} // the app re-renders the card on release with no crossfade
          box={MESSAGE}
          style={{
            opacity: at(f, T.rise, 7, ease.out) * (1 - fold),
            transformOrigin: '50% 0%',
            transform: `translateY(${mix(rise, 44, 0) - mix(fold, 0, 26)}px) scale(${mix(fold, 1, 0.96)})`,
          }}
        />
      )}
      {hasMessage && f >= T.click - 3 && f < T.swap && (
        <>
          <Blank box={b} />
          <Crop src={img('card')} box={b} style={{ transform: `scale(${mix(press, 1, 0.96)})` }} />
        </>
      )}
      {m === 1 && <Crop src={img('card')} box={HEADER} />}
      {moving && (
        <>
          <Crop src={img('empty')} box={MASCOT} style={morphStyle(MASCOT, M_MORPH, m)} />
          <Crop src={img('empty')} box={WORDMARK} style={morphStyle(WORDMARK, W_MORPH, m)} />
        </>
      )}
      {hasMessage && (
        <Pointer
          keys={[
            { f: T.ptrIn, x: 1180, y: 1140 },
            { f: T.ptrAt, x: b.x + b.w * 0.46, y: b.y + b.h * 0.56 },
          ]}
          clicks={[T.click]}
          size={38}
          ring="rgba(17,18,22,0.28)"
          exitAt={T.ptrOut}
          exitDur={14}
        />
      )}
    </div>
  );
};

// ---- film ------------------------------------------------------------------------------------------------
export const Film: React.FC<{ lang?: Lang }> = ({ lang = 'en' }) => {
  const c = camAt(useCurrentFrame());
  return (
    <AbsoluteFill style={{ background: GROUND, overflow: 'hidden' }}>
      <AbsoluteFill style={{ transformOrigin: '50% 50%', transform: `scale(${c.zoom}) translate(${960 - c.x}px, ${540 - c.y}px)` }}>
        <MacWindow lang={lang} />
        <Watch lang={lang} />
      </AbsoluteFill>
    </AbsoluteFill>
  );
};
export const FilmZh: React.FC = () => <Film lang="zh" />;
export const duration = N;
