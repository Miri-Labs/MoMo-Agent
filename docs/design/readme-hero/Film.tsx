// MoMo README hero: a 12 s silent two-act loop (no zoom whooshes).
// Act 1 (12:18, lunch): two people talk through the signup change while Apple Watch quietly records — its real
// CaptureDotsFrame waveform bursts in sync with each speaker, and subtle ink highlights catch both spoken
// decisions (two steps + "Wait, keep it" for the first project).
// Handoff: a calm horizontal stage push onto the real MoMo Mac window (Today, 2:48 PM) — the PR draft is already
// waiting for review. The pointer presses Open draft PR, the card flips to Proceeded, and the stage pushes back
// to the Watch for an exact loop seam.
import React from 'react';
import { AbsoluteFill, Img, staticFile, useCurrentFrame } from 'remotion';
import { at, clamp, ease, mix, Pointer, rand } from '../../kit';

type Lang = 'en' | 'zh';
export const FPS = 30;
const N = 360; // 12.0 s; Watch meter's 10 Hz scroll repeats every 120 ticks

const T = {
  t2: 42, // Speaker 2: drop template picker too? (Speaker 1 opens already on screen at f=0)
  t3: 78, // Speaker 1: wait, keep it for first project
  mark1: 114, // subtle highlight catches decision 1
  mark2: 122, // subtle highlight catches the "wait, keep it" twist
  push1: 162, // horizontal glide from lunch -> Mac
  act2: 186,
  ptrIn: 234,
  ptrAt: 258,
  click: 262,
  swap: 264, // real app re-render to "Proceeded"
  ptrOut: 264, // begins easing out on release so it never lingers under the shorter card
  push2: 336, // horizontal glide from Mac -> fresh lunch Watch + Turn 1 (loop seam at 360 == 0)
} as const;
// read by the Cinetic kit's `frames.mjs joins` review tool
export const JOINS = [
  { at: T.push1, len: T.act2 - T.push1 },
  { at: T.click - 3, len: 18 },
  { at: T.push2, len: N - T.push2 },
];

const GROUND = '#F5F5F7';
const SANS = '-apple-system, BlinkMacSystemFont, "SF Pro Display", "SF Pro Text", "PingFang SC", "Hiragino Sans GB", sans-serif';

// ---- Watch (real screen + CaptureDotsFrame / CaptureMeter) ------------------------------------------------
const WATCH = { scale: 620 / 880, left: 156, top: 230 }; // bezel 560 x 880, screen 416 x 496 at 72,192
const INK = 'rgb(243,238,229)'; // MoMoPalette.ink on watchOS
const TICKS = (N / FPS) * 10; // 120 ticks at 10 Hz
const COLS = 29;
const ROWS = 15;

// Build a 120-tick periodic speech envelope synced to the three spoken turns (t1: 2..34, t2: 42..68, t3: 78..108),
// with soft ambient room ripples outside speech so frame 0 is alive and wraps seamlessly at tick 120 == 0.
const SAMPLES = (() => {
  const raw = new Array<number>(TICKS * 2).fill(0);
  const windows: [number, number, number][] = [
    [2, 34, 0.92],
    [T.t2, 68, 0.78],
    [T.t3, 108, 0.98],
  ];
  let seed = 17;
  for (let k = 0; k < TICKS; k++) {
    const f = (k * FPS) / 10;
    const hit = windows.find(([a, b]) => f >= a && f <= b);
    let v = 0.08 + 0.09 * Math.sin((2 * Math.PI * k) / 20) ** 2; // quiet ambient baseline
    if (hit) {
      const [a, b, peak] = hit;
      const env = Math.sin(clamp((f - a) / (b - a)) * Math.PI);
      const syll = k % 2 === 0 ? 0.55 + 0.45 * rand(seed++) : 0.22 + 0.38 * rand(seed++);
      v = Math.max(v, peak * (0.35 + 0.65 * env) * syll);
    }
    raw[k] = v;
    raw[k + TICKS] = v;
  }
  const out: number[] = [];
  let last = 0;
  for (const v of raw) {
    const decayed = last * 0.72; // CaptureMeter's exact 0.72 decay
    last = Math.max(v, decayed > 0.02 ? decayed : 0);
    out.push(last);
  }
  return out.slice(TICKS); // second period carries exact wrapped decay across 119 -> 0
})();

const sampleAt = (t: number) => {
  const i = Math.floor(t);
  return mix(t - i, SAMPLES[((i % TICKS) + TICKS) % TICKS], SAMPLES[(((i + 1) % TICKS) + TICKS) % TICKS]);
};

const Meter: React.FC<{ frame: number }> = ({ frame }) => {
  const u = (frame * 10) / FPS;
  const hp = 416 / COLS;
  const pitch = Math.min(hp, 17);
  const dots: React.ReactNode[] = [];
  for (let c = 0; c < COLS; c++) {
    const s = sampleAt(u - (COLS - 1) + c);
    for (let r = 0; r < ROWS; r++) {
      const i = s > 0.02 ? Math.max(0, 1 - Math.abs(r - 7) / (0.75 + s * 7)) : 0;
      dots.push(
        <circle
          key={`${c}-${r}`}
          cx={-4.07 + hp * (c + 0.5)}
          cy={160.5 + 17 * (r + 0.5)}
          r={pitch * (0.085 + i * 0.255)}
          fill={INK}
          fillOpacity={0.16 + i * 0.84}
        />,
      );
    }
  }
  return (
    <svg width={416} height={496} style={{ position: 'absolute', left: 0, top: 0 }}>
      {dots}
    </svg>
  );
};

const Watch: React.FC<{ lang: Lang; frame: number; markBoost?: number }> = ({ lang, frame, markBoost = 0 }) => (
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
      {/* Lunchtime clock matching watchOS SF Pro weight and baseline */}
      <div
        style={{
          position: 'absolute',
          left: 0,
          top: 34,
          width: 416,
          textAlign: 'center',
          fontFamily: SANS,
          fontSize: 35,
          fontWeight: 600,
          letterSpacing: '0.01em',
          fontVariantNumeric: 'tabular-nums',
          color: '#FFFFFF',
          lineHeight: 1,
        }}
      >
        12:18
      </div>
      <div
        style={{
          position: 'absolute',
          left: 204 - 82,
          top: 288 - 82,
          width: 164,
          height: 164,
          background: INK,
          opacity: 0.22 + markBoost * 0.14,
          WebkitMaskImage: `url(${staticFile('watch/mark.svg')})`,
          WebkitMaskSize: 'contain',
          WebkitMaskRepeat: 'no-repeat',
          WebkitMaskPosition: 'center',
        }}
      />
      <Meter frame={frame} />
    </div>
    <Img src={staticFile('watch/bezel.png')} style={{ position: 'absolute', width: 560, height: 880 }} />
  </div>
);

// ---- Act 1: Two people talking at lunch ------------------------------------------------------------------
type Segment = { text: string; markAt?: number };
type Turn = { who: string; initials: string; side: 'left' | 'right'; start: number; speakStart: number; speakEnd: number; parts: Segment[] };

const DIALOGUE: Record<Lang, Turn[]> = {
  en: [
    {
      who: 'You',
      initials: 'Y',
      side: 'left',
      start: -99,
      speakStart: 2,
      speakEnd: 34,
      parts: [
        { text: '“Five steps to sign up? Let’s keep ' },
        { text: 'just email and a code', markAt: T.mark1 },
        { text: '.”' },
      ],
    },
    {
      who: 'Sam',
      initials: 'S',
      side: 'right',
      start: T.t2,
      speakStart: T.t2,
      speakEnd: 68,
      parts: [{ text: '“So we drop the template picker too?”' }],
    },
    {
      who: 'You',
      initials: 'Y',
      side: 'left',
      start: T.t3,
      speakStart: T.t3,
      speakEnd: 108,
      parts: [
        { text: '“Wait, ' },
        { text: 'keep it', markAt: T.mark2 },
        { text: '. Show it on the ' },
        { text: 'first project', markAt: T.mark2 + 4 },
        { text: '.”' },
      ],
    },
  ],
  zh: [
    {
      who: '你',
      initials: '你',
      side: 'left',
      start: -99,
      speakStart: 2,
      speakEnd: 34,
      parts: [
        { text: '「注册要走五步，太长了。' },
        { text: '只留邮箱和验证码', markAt: T.mark1 },
        { text: '吧。」' },
      ],
    },
    {
      who: '阿哲',
      initials: '哲',
      side: 'right',
      start: T.t2,
      speakStart: T.t2,
      speakEnd: 68,
      parts: [{ text: '「那选模板也去掉？」' }],
    },
    {
      who: '你',
      initials: '你',
      side: 'left',
      start: T.t3,
      speakStart: T.t3,
      speakEnd: 108,
      parts: [
        { text: '「等等，' },
        { text: '模板得留', markAt: T.mark2 },
        { text: '。挪到' },
        { text: '第一次建项目', markAt: T.mark2 + 4 },
        { text: '的时候。」' },
      ],
    },
  ],
};

const VoiceBars: React.FC<{ frame: number; active: boolean }> = ({ frame, active }) => {
  if (!active) return null;
  return (
    <span style={{ display: 'inline-flex', alignItems: 'center', gap: 3, height: 14, marginLeft: 4 }}>
      {[0, 1, 2].map((i) => {
        const h = 4 + 9 * (0.5 + 0.5 * Math.sin(frame * 0.55 + i * 1.9));
        return <span key={i} style={{ width: 2.5, height: h, borderRadius: 2, background: '#1D1D1F', opacity: 0.48 }} />;
      })}
    </span>
  );
};

const MarkSpan: React.FC<{ text: string; start?: number; frame: number }> = ({ text, start, frame }) => {
  if (start === undefined) return <>{text}</>;
  const p = at(frame, start, 10, ease.out);
  return (
    <span
      style={{
        display: 'inline',
        padding: '2px 5px',
        margin: '0 -2px',
        borderRadius: 7,
        backgroundImage: 'linear-gradient(#EFE5C6, #EFE5C6)',
        backgroundRepeat: 'no-repeat',
        backgroundSize: `${p * 100}% 100%`,
        backgroundPosition: 'left center',
      }}
    >
      {text}
    </span>
  );
};

const LunchStage: React.FC<{ lang: Lang; frame: number; fresh?: boolean; offsetX: number }> = ({ lang, frame, fresh = false, offsetX }) => {
  const turns = DIALOGUE[lang];
  const f = fresh ? 0 : frame; // incoming loop stage mirrors frame 0 cleanly (Turn 1 visible, unmarked)
  const markBoost = fresh ? 0 : at(frame, T.mark1, 14, ease.out);
  return (
    <AbsoluteFill style={{ transform: `translateX(${offsetX}px)` }}>
      <div style={{ position: 'absolute', inset: 0, transform: `translateX(${offsetX * 0.06}px)` }}>
        <Watch lang={lang} frame={frame} markBoost={markBoost} />
      </div>
      <div
        style={{
          position: 'absolute',
          left: 640,
          top: 0,
          width: 1090,
          height: 1080,
          display: 'flex',
          flexDirection: 'column',
          justifyContent: 'center',
          gap: 28,
          fontFamily: SANS,
        }}
      >
        {turns.map((turn, idx) => {
          const p = turn.start < 0 ? 1 : at(f, turn.start, 14, ease.expoOut);
          const alpha = turn.start < 0 ? 1 : at(f, turn.start, 8, ease.out);
          const isLeft = turn.side === 'left';
          const speaking = !fresh && frame >= turn.speakStart && frame <= turn.speakEnd;
          return (
            <div
              key={idx}
              style={{
                display: 'flex',
                flexDirection: 'column',
                alignItems: isLeft ? 'flex-start' : 'flex-end',
                opacity: alpha,
                transform: `translateY(${mix(p, 26, 0)}px)`,
              }}
            >
              <div
                style={{
                  display: 'flex',
                  alignItems: 'center',
                  gap: 10,
                  marginBottom: 9,
                  padding: '0 4px',
                  flexDirection: isLeft ? 'row' : 'row-reverse',
                }}
              >
                <span
                  style={{
                    width: 28,
                    height: 28,
                    borderRadius: 999,
                    background: isLeft ? '#1D1D1F' : '#8E8E93',
                    color: '#FFFFFF',
                    fontSize: 14,
                    fontWeight: 600,
                    display: 'inline-flex',
                    alignItems: 'center',
                    justifyContent: 'center',
                  }}
                >
                  {turn.initials}
                </span>
                <span style={{ fontSize: 19, fontWeight: 500, color: '#6E6E73', letterSpacing: '-0.01em' }}>{turn.who}</span>
                <VoiceBars frame={frame} active={speaking} />
              </div>
              <div
                style={{
                  maxWidth: 920,
                  padding: '22px 28px',
                  borderRadius: 24,
                  borderTopLeftRadius: isLeft ? 8 : 24,
                  borderTopRightRadius: isLeft ? 24 : 8,
                  background: isLeft ? '#FFFFFF' : '#E7E7EC',
                  border: isLeft ? '1px solid rgba(17,18,22,0.06)' : '1px solid rgba(17,18,22,0.04)',
                  boxShadow: isLeft ? '0 10px 26px rgba(0,0,0,0.05), 0 2px 5px rgba(0,0,0,0.03)' : 'none',
                  fontSize: lang === 'en' ? 34 : 33,
                  lineHeight: 1.4,
                  fontWeight: 480,
                  color: '#1D1D1F',
                  letterSpacing: lang === 'en' ? '-0.015em' : '-0.005em',
                }}
              >
                {turn.parts.map((seg, sIdx) => (
                  <MarkSpan key={sIdx} text={seg.text} start={seg.markAt} frame={f} />
                ))}
              </div>
            </div>
          );
        })}
      </div>
    </AbsoluteFill>
  );
};

// ---- Act 2: Real 820x620 Mac MoMo window (PR draft already waiting at 2:48 PM) ----------------------------
type Box = { x: number; y: number; w: number; h: number };
const MAC_W = 1640;
const MAC_H = 1304;
const MAC_LEFT = (1920 - MAC_W) / 2; // 140 px symmetric margins
const MAC_TOP = 56;
// Full outer pill bounds (264..496 EN, 264..440 ZH, y 749..810) padded by 6 px so press scale(.96) never reveals edges.
const BUTTON: Record<Lang, Box> = { en: { x: 258, y: 745, w: 244, h: 69 }, zh: { x: 258, y: 745, w: 188, h: 69 } };

const MacStage: React.FC<{ lang: Lang; frame: number; offsetX: number }> = ({ lang, frame, offsetX }) => {
  const img = (state: 'card' | 'decided') => staticFile(`mac/mac-${lang}-${state}.png`);
  const press = at(frame, T.click - 3, 3, ease.out) - at(frame, T.click, 6, ease.out);
  const b = BUTTON[lang];
  return (
    <AbsoluteFill style={{ transform: `translateX(${offsetX}px)` }}>
      <div
        style={{
          position: 'absolute',
          left: MAC_LEFT,
          top: MAC_TOP,
          width: MAC_W,
          height: MAC_H,
          borderRadius: 20,
          overflow: 'hidden',
          background: '#FFFFFF',
          boxShadow: '0 0 0 1px rgba(0,0,0,.14), 0 40px 88px rgba(0,0,0,.13), 0 8px 22px rgba(0,0,0,.06)',
        }}
      >
        <Img src={img(frame < T.swap ? 'card' : 'decided')} style={{ position: 'absolute', width: MAC_W, height: MAC_H }} />
        {frame >= T.click - 3 && frame < T.swap && (
          <>
            <div style={{ position: 'absolute', left: b.x, top: b.y, width: b.w, height: b.h, background: '#FFFFFF' }} />
            <div
              style={{
                position: 'absolute',
                left: b.x,
                top: b.y,
                width: b.w,
                height: b.h,
                overflow: 'hidden',
                transform: `scale(${mix(press, 1, 0.96)})`,
              }}
            >
              <Img src={img('card')} style={{ position: 'absolute', left: -b.x, top: -b.y, width: MAC_W, height: MAC_H, maxWidth: 'none' }} />
            </div>
          </>
        )}
        <Pointer
          keys={[
            { f: T.ptrIn, x: 960, y: 1030 },
            { f: T.ptrAt, x: b.x + b.w * 0.48, y: b.y + b.h * 0.56 },
          ]}
          clicks={[T.click]}
          size={48}
          ring="rgba(17,18,22,0.28)"
          exitAt={T.ptrOut}
          exitDur={14}
        />
      </div>
    </AbsoluteFill>
  );
};

// ---- Film ------------------------------------------------------------------------------------------------
export const Film: React.FC<{ lang?: Lang }> = ({ lang = 'en' }) => {
  const f = useCurrentFrame();
  const p1 = ease.glide(clamp((f - T.push1) / (T.act2 - T.push1)));
  const p2 = ease.glide(clamp((f - T.push2) / (N - T.push2)));
  return (
    <AbsoluteFill style={{ background: GROUND, overflow: 'hidden' }}>
      {f < T.act2 && <LunchStage lang={lang} frame={f} offsetX={-p1 * 1920} />}
      {f >= T.push1 && <MacStage lang={lang} frame={f} offsetX={(1 - p1) * 1920 - p2 * 1920} />}
      {f >= T.push2 && <LunchStage lang={lang} frame={f} fresh offsetX={(1 - p2) * 1920} />}
    </AbsoluteFill>
  );
};
export const FilmZh: React.FC = () => <Film lang="zh" />;
export const duration = N;
