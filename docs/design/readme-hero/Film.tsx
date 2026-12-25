// MoMo README hero: an 11 s silent loop. The Watch records the lunch decision, MoMo on the Mac wakes with a
// PR draft and a decision card, the person confirms, the camera swings back to the Watch (the loop seam).
// Every pixel of UI is the real product: Mac captures from the isolated demo server, the Watch screen from its
// screenshot, the Watch meter redrawn from CaptureDotsFrame / CaptureMeter.
import React from 'react';
import { AbsoluteFill, Img, staticFile, useCurrentFrame } from 'remotion';
import { approach, at, chain, clamp, ease, logScale, mix, Pointer, rand } from '../../kit';

export type Lang = 'en' | 'zh';
export const FPS = 30;
const N = 312; // 10.4 s; the Watch meter's 10 Hz scroll repeats every 104 ticks

const T = {
  travel: 42, // leave the Watch close-up
  twoShot: 90,
  morph: 96, // empty-chat MoMo travels into the header
  morphEnd: 112,
  rise: 106, // timestamp + message rise
  push: 126,
  read: 164,
  ptrIn: 178,
  ptrAt: 202,
  click: 208,
  swap: 210, // card re-renders as "Proceeded"
  ptrOut: 238,
  back: 264, // the swing back to the Watch
} as const;
export const JOINS = [
  { at: T.travel, len: T.twoShot - T.travel },
  { at: T.morph, len: 30 },
  { at: T.push, len: T.read - T.push },
  { at: T.click - 3, len: 12 },
  { at: T.back, len: N - T.back },
];

// ---- world (1920 x 1080 units) ---------------------------------------------------------------------------
const GROUND = '#F5F5F7';
const WATCH = { scale: 700 / 880, left: 320 - (560 * 700) / 880 / 2, top: 190 }; // bezel 560 x 880, screen 416 x 496 at 72,192
const MAC = { scale: 1160 / 2120, left: 970, top: 128 }; // capture 2120 x 1504 px (1060 x 752 pt @2x)
const PARALLAX = 0.06; // the Watch sits on a nearer plane and travels a little more on every pan

// ---- camera ----------------------------------------------------------------------------------------------
type Cam = { x: number; y: number; zoom: number };
const BUBBLE = { x: MAC.left + 1057 * MAC.scale };
const C0: Cam = { x: 320, y: 540, zoom: 1.75 }; // the Watch face (loop seam)
const C1: Cam = { x: 1190, y: 540, zoom: 0.93 }; // the Mac, the Watch in the foreground at the left edge
const C2: Cam = { x: BUBBLE.x, y: MAC.top + 552 * MAC.scale, zoom: 2.2 }; // the header MoMo and the message

const between = (f: number, f0: number, f1: number, a: Cam, b: Cam): Cam => {
  const p = ease.glide(clamp((f - f0) / (f1 - f0)));
  return { x: mix(p, a.x, b.x), y: mix(p, a.y, b.y), zoom: logScale(a.zoom, b.zoom, p) };
};
const camAtFrame = (f: number): Cam => {
  let c: Cam;
  if (f < T.travel) c = C0;
  else if (f < T.twoShot) c = between(f, T.travel, T.twoShot, C0, C1);
  else if (f < T.push) c = C1;
  else if (f < T.read) c = between(f, T.push, T.read, C1, C2);
  else if (f < T.back) c = C2;
  else {
    // one gesture: pull back while swinging left, then land on the Watch face
    const p = ease.glide(clamp((f - T.back) / (N - T.back)));
    const lz = chain(f, [[T.back, Math.log(C2.zoom)], [T.back + 22, Math.log(0.95)], [N, Math.log(C0.zoom)]]);
    c = { x: mix(p, C2.x, C0.x), y: mix(p, C2.y, C0.y), zoom: Math.exp(lz) };
  }
  // Holds stay exactly still apart from the product's own motion (the meter, the pointer): an animated WebP only
  // stores what changes, and a slow sub-pixel drift is what lossy frame blending smears into ghosts.
  return c;
};
/** The Mac content resets once the window (and its shadow) has left the frame on the swing back. */
const RESET = (() => {
  const off = (f: number) => {
    const c = camAtFrame(f);
    return 960 + (MAC.left - 60 - c.x) * c.zoom > 1920;
  };
  let f = N - 1;
  while (f > T.back && off(f - 1)) f--;
  if (!off(N - 1)) throw new Error('the Mac never leaves the frame before the seam');
  return f;
})();

// ---- Watch -----------------------------------------------------------------------------------------------
const INK = 'rgb(243,238,229)'; // MoMoPalette.ink on watchOS
const TICKS = (N / FPS) * 10; // CaptureMeter scrolls at 10 Hz: 110 ticks a loop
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
  const a = SAMPLES[((i % TICKS) + TICKS) % TICKS];
  const b = SAMPLES[(((i + 1) % TICKS) + TICKS) % TICKS];
  return mix(t - i, a, b);
};

const Meter: React.FC = () => {
  const f = useCurrentFrame();
  const u = (f * 10) / FPS;
  // CaptureDotsFrame in the screenshot's pixels: columns 416 / 29 wide from x -4.07, rows 17 high from y 160.5
  const hp = 416 / COLS;
  const vp = 17;
  const pitch = Math.min(hp, vp);
  const dots: React.ReactNode[] = [];
  for (let c = 0; c < COLS; c++) {
    const s = sampleAt(u - (COLS - 1) + c);
    for (let r = 0; r < ROWS; r++) {
      const i = s > 0.02 ? Math.max(0, 1 - Math.abs(r - 7) / (0.75 + s * 7)) : 0;
      dots.push(
        <circle key={`${c}-${r}`} cx={-4.07 + hp * (c + 0.5)} cy={160.5 + vp * (r + 0.5)} r={pitch * (0.085 + i * 0.255)} fill={INK} fillOpacity={0.16 + i * 0.84} />,
      );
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
      filter: 'drop-shadow(0 20px 30px rgba(0,0,0,.14)) drop-shadow(0 3px 6px rgba(0,0,0,.08))',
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
const HEADER: Box = { x: 436, y: 120, w: 1244, h: 170 }; // MoMo in the chat header
const MESSAGE: Box = { x: 436, y: 290, w: 1244, h: 600 }; // timestamp + bubble
const ANSWER: Box = { x: 436, y: 600, w: 1244, h: 290 }; // the card's lower half, which re-renders
const AVATAR: Box = { x: 1020, y: 555, w: 212, h: 350 }; // the empty-chat MoMo and its name
const BUTTON: Record<Lang, Box> = { en: { x: 494, y: 731, w: 240, h: 66 }, zh: { x: 494, y: 731, w: 184, h: 66 } };
// the empty-chat mark (content 1042..1210 x 571..887) lands on the header mark (1091..1160 x 137..265)
const MORPH = { from: { cx: 1126, cy: 729 }, to: { cx: 1125.5, cy: 201 }, k: 0.408 };

const MacWindow: React.FC<{ lang: Lang }> = ({ lang }) => {
  const f = useCurrentFrame();
  const img = (state: string) => staticFile(`mac/mac-${lang}-${state}.png`);
  const live = f >= T.morph && f < RESET; // the message exists
  const m = ease.inOut(clamp((f - T.morph) / (T.morphEnd - T.morph)));
  const r = approach(f, T.rise, 5);
  const press = at(f, T.click - 3, 3, ease.out) - at(f, T.click, 6, ease.out); // the app's :active scale(.96)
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
        boxShadow: '0 0 0 1px rgba(0,0,0,.16), 0 44px 96px rgba(0,0,0,.14), 0 8px 24px rgba(0,0,0,.06)',
      }}
    >
      <Img src={img('empty')} style={{ position: 'absolute', width: 2120, height: 1504 }} />
      {live && f < T.morphEnd && (
        <>
          <div style={{ position: 'absolute', left: AVATAR.x, top: AVATAR.y, width: AVATAR.w, height: AVATAR.h, background: '#fff' }} />
          <Crop
            src={img('empty')}
            box={AVATAR}
            style={{
              transformOrigin: `${MORPH.from.cx - AVATAR.x}px ${MORPH.from.cy - AVATAR.y}px`,
              transform: `translate(${mix(m, 0, MORPH.to.cx - MORPH.from.cx)}px, ${mix(m, 0, MORPH.to.cy - MORPH.from.cy)}px) scale(${logScale(1, MORPH.k, m)})`,
            }}
          />
        </>
      )}
      {live && f >= T.morphEnd && <Crop src={img('card')} box={HEADER} />}
      {live && <Crop src={img('card')} box={MESSAGE} style={{ opacity: at(f, T.rise, 7, ease.out), transform: `translateY(${mix(r, 48, 0)}px)` }} />}
      {live && f >= T.click - 3 && f < T.swap && (
        <>
          <div style={{ position: 'absolute', left: b.x, top: b.y, width: b.w, height: b.h, background: '#fff' }} />
          <Crop src={img('card')} box={b} style={{ transform: `scale(${mix(press, 1, 0.96)})` }} />
        </>
      )}
      {/* the app re-renders the card on the release, with no transition */}
      {live && f >= T.swap && <Crop src={img('decided')} box={ANSWER} />}
      {live && (
        <Pointer
          keys={[
            { f: T.ptrIn, x: 1560, y: 1120 },
            { f: T.ptrAt, x: b.x + b.w * 0.46, y: b.y + b.h * 0.58 },
          ]}
          clicks={[T.click]}
          size={42}
          ring="rgba(17,18,22,0.28)"
          exitAt={T.ptrOut}
          exitDur={16}
        />
      )}
    </div>
  );
};

// ---- film ------------------------------------------------------------------------------------------------
export const Film: React.FC<{ lang?: Lang }> = ({ lang = 'en' }) => {
  const f = useCurrentFrame();
  const c = camAtFrame(f);
  return (
    <AbsoluteFill style={{ background: GROUND, overflow: 'hidden' }}>
      <AbsoluteFill style={{ transformOrigin: '50% 50%', transform: `scale(${c.zoom}) translate(${960 - c.x}px, ${540 - c.y}px)` }}>
        <MacWindow lang={lang} />
        <div style={{ position: 'absolute', inset: 0, transform: `translate(${(C0.x - c.x) * PARALLAX}px, 0px)` }}>
          <Watch lang={lang} />
        </div>
      </AbsoluteFill>
    </AbsoluteFill>
  );
};
export const FilmZh: React.FC = () => <Film lang="zh" />;
export const duration = N;
