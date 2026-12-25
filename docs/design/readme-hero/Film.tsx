// MoMo README hero (v10): a 15 s lifelike product launch story in MoMo's bright Apple daylight aesthetic.
//
// Act 1 (12:18 · Sunlit Cafe Table): Two colleagues chat naturally after lunch over lattes while your Apple Watch
//   quietly captures audio on the oak table. Sam complains signup is brutal; YOU explicitly take the task
//   ("Got it — I'll cut it to email and a code when I'm back"), then catch Sam's follow-up ("No, keep the
//   template picker — move it to their first project"). Zero prompts to AI; pure real life.
// Act 2 (12:18 → 14:48 · The Launch Turn): Clean cinema cut onto airy daylight. The clock rolls 12:18 → 14:48
//   above one unmistakable line: "Back at your desk. MoMo beat you to it."
// Act 3 (14:48 · Lifelike macOS Desktop): Translucent macOS menu bar, silky daylight wallpaper, a real macOS
//   notification sliding in from top-right, and the real compiled 820x620 (@2x) MoMo Mac app — with ZERO prompt
//   from you. MoMo proactively opens: "Heard you promise Sam the signup fix at lunch — I drafted the PR."
//   Pointer clicks Open draft PR → subtle emerald ring → real app flips to Proceeded.
import React from 'react';
import { AbsoluteFill, Img, staticFile, useCurrentFrame } from 'remotion';
import { at, clamp, ease, fonts, LightSweep, mix, Pointer, rand } from '../../kit';

type Lang = 'en' | 'zh';
export const FPS = 30;
const N = 450; // 15.0 s — exact 150 ticks at 10 Hz so the Watch waveform wraps cleanly at 450 == 0

const T = {
  // Act 1: 12:18 sunlit cafe lunch conversation (Turn 1 opens already visible at f=0)
  t2: 34, // You explicitly take the task ("Got it — I'll cut it...")
  hl1: 66, // subtle soft emerald highlight on commitment 1
  t3: 92, // Sam: "Dropping the template picker too?"
  t4: 122, // You: "No, keep it — move it to their first project."
  hl2: 148, // subtle soft emerald highlight on the caveat
  // Act 2: Launch-video turn (12:18 -> 14:48)
  cutToTurn: 192,
  clockStart: 198,
  clockEnd: 228,
  turnPill: 224,
  // Act 3: 14:48 lifelike macOS desktop + proactive notification + real MoMo Mac app
  cutToMac: 266,
  notifIn: 272,
  notifOut: 326,
  ptrIn: 338,
  ptrAt: 360,
  click: 364,
  swap: 366,
  ptrOut: 366,
  // Loop bookend soft daylight breath back to sunlit cafe f=0 (zero text overprint!)
  loopFade: 434,
  loopMid: 441,
} as const;

export const JOINS = [
  { at: T.cutToTurn - 4, len: 18 },
  { at: T.cutToMac - 4, len: 18 },
  { at: T.click - 3, len: 18 },
  { at: T.loopFade - 2, len: N - T.loopFade + 2 },
];

// ---- Brand & typography tokens ----------------------------------------------------------------------------
const DAYLIGHT = '#F6F6F8';
const INK = '#1D1D1F';
const SECONDARY = '#6E6E73';
const MUTED = '#8E8E93';
const WATCH_INK = 'rgb(243,238,229)';
const EMERALD = '#22B854';
const EMERALD_INK = '#157F3A';
const EMERALD_WASH = 'rgba(34,184,84,0.16)';
const REC_RED = '#FF3B30';

const SANS_EN = `${fonts.inter}, -apple-system, BlinkMacSystemFont, "SF Pro Display", sans-serif`;
const SANS_ZH = `"PingFang SC", "Hiragino Sans GB", ${fonts.inter}, -apple-system, sans-serif`;
const MONO = `${fonts.mono}, "SF Mono", ui-monospace, monospace`;
const sansOf = (lang: Lang) => (lang === 'zh' ? SANS_ZH : SANS_EN);

// ---- Shared speech schedule (drives Watch CaptureDotsFrame waveform bursts & speaker voice bars) ----------
type TurnTiming = { side: 'sam' | 'you'; start: number; speakStart: number; speakEnd: number; peak: number };
const TURNS: readonly TurnTiming[] = [
  { side: 'sam', start: -99, speakStart: 0, speakEnd: 26, peak: 0.78 },
  { side: 'you', start: T.t2, speakStart: T.t2, speakEnd: 74, peak: 0.94 },
  { side: 'sam', start: T.t3, speakStart: T.t3, speakEnd: 112, peak: 0.76 },
  { side: 'you', start: T.t4, speakStart: T.t4, speakEnd: 158, peak: 0.98 },
];

// ---- Watch (real Watch screen + exact CaptureDotsFrame / CaptureMeter physics) ----------------------------
const WATCH = { scale: 600 / 880, left: 102, top: 240 }; // bezel 560x880 -> 381.8x600 on sunlit oak table
const TICKS = (N / FPS) * 10; // 150 ticks at 10 Hz
const COLS = 29;
const ROWS = 15;

const SAMPLES = (() => {
  const raw = new Array<number>(TICKS * 2).fill(0);
  let seed = 29;
  for (let k = 0; k < TICKS; k++) {
    const f = (k * FPS) / 10;
    const hit = TURNS.find((t) => f >= t.speakStart && f <= t.speakEnd);
    let v = 0.08 + 0.09 * Math.sin((2 * Math.PI * k) / 25) ** 2;
    if (hit) {
      const env = Math.sin(clamp((f - hit.speakStart) / Math.max(1, hit.speakEnd - hit.speakStart)) * Math.PI);
      const syll = k % 2 === 0 ? 0.56 + 0.44 * rand(seed++) : 0.24 + 0.36 * rand(seed++);
      v = Math.max(v, hit.peak * (0.35 + 0.65 * env) * syll);
    }
    raw[k] = v;
    raw[k + TICKS] = v;
  }
  const out: number[] = [];
  let last = 0;
  for (const v of raw) {
    const decayed = last * 0.72;
    last = Math.max(v, decayed > 0.02 ? decayed : 0);
    out.push(last);
  }
  return out.slice(TICKS);
})();

const sampleAt = (t: number) => {
  const i = Math.floor(t);
  return mix(t - i, SAMPLES[((i % TICKS) + TICKS) % TICKS], SAMPLES[(((i + 1) % TICKS) + TICKS) % TICKS]);
};

const Meter: React.FC<{ frame: number }> = ({ frame }) => {
  // Real watchOS CaptureMeter ticks at 10 Hz (every 3 frames at 30 fps) — authentic digital clock & 3x cleaner holds
  const u = Math.floor((frame * 10) / FPS);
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
          fill={WATCH_INK}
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

const Watch: React.FC<{ lang: Lang; frame: number; markGlow?: number }> = ({ lang, frame, markGlow = 0 }) => (
  <div
    style={{
      position: 'absolute',
      left: 0,
      top: 0,
      width: 560,
      height: 880,
      transformOrigin: '0 0',
      transform: `translate(${WATCH.left}px, ${WATCH.top}px) scale(${WATCH.scale})`,
      filter: 'drop-shadow(18px 34px 44px rgba(48,32,16,.34)) drop-shadow(3px 8px 14px rgba(48,32,16,.18))',
    }}
  >
    <div style={{ position: 'absolute', left: 72, top: 192, width: 416, height: 496, borderRadius: 20, overflow: 'hidden', background: 'rgb(22,21,18)' }}>
      <Img src={staticFile(`watch/screen-${lang}.png`)} style={{ position: 'absolute', width: 416, height: 496 }} />
      <div
        style={{
          position: 'absolute',
          left: 0,
          top: 34,
          width: 416,
          textAlign: 'center',
          fontFamily: SANS_EN,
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
          background: WATCH_INK,
          opacity: 0.22 + markGlow * 0.3,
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

// ---- Natural dialogue & bilingual launch copy -------------------------------------------------------------
type Seg = { text: string; hlAt?: number };
type DialogTurn = { who: string; initials: string; parts: Seg[] };

const COPY = {
  en: {
    place: 'Lunch with Sam',
    listening: 'Watch recording',
    turns: [
      { who: 'Sam', initials: 'S', parts: [{ text: '“Five steps to sign up is brutal. Half of new users drop off.”' }] },
      {
        who: 'You',
        initials: 'Y',
        parts: [{ text: '“Got it — ' }, { text: 'I’ll cut it to email and a code', hlAt: T.hl1 }, { text: ' when I’m back.”' }],
      },
      { who: 'Sam', initials: 'S', parts: [{ text: '“Dropping the template picker too?”' }] },
      {
        who: 'You',
        initials: 'Y',
        parts: [{ text: '“No, ' }, { text: 'keep it — move it to their first project', hlAt: T.hl2 }, { text: '.”' }],
      },
    ] as readonly DialogTurn[],
    turnHeadline: 'Back at your desk. MoMo beat you to it.',
    turnBadge: 'Draft PR ready',
    menuApp: 'MoMo Agent',
    menuItems: ['File', 'Edit', 'View', 'Window'],
    menuClock: 'Tue 2:48 PM',
    notifNow: 'now',
    notifTitle: 'Signup PR ready for review',
    notifBody: 'Heard you & Sam at lunch · signup/two-steps',
  },
  zh: {
    place: '和阿哲吃午饭',
    listening: '手表正在录音',
    turns: [
      { who: '阿哲', initials: '哲', parts: [{ text: '「注册那五步太劝退了，新用户一半卡在半路。」' }] },
      {
        who: '你',
        initials: '你',
        parts: [{ text: '「行，' }, { text: '下午回去我改成只留邮箱和验证码', hlAt: T.hl1 }, { text: '。」' }],
      },
      { who: '阿哲', initials: '哲', parts: [{ text: '「那选模板也一起砍了？」' }] },
      {
        who: '你',
        initials: '你',
        parts: [{ text: '「别，' }, { text: '模板得留着，挪到第一次建项目再弹', hlAt: T.hl2 }, { text: '。」' }],
      },
    ] as readonly DialogTurn[],
    turnHeadline: '回到工位，MoMo 已经替你写好了。',
    turnBadge: '草稿 PR 已就绪',
    menuApp: 'MoMo Agent',
    menuItems: ['文件', '编辑', '显示', '窗口'],
    menuClock: '周二 14:48',
    notifNow: '刚刚',
    notifTitle: '注册改版 PR 草稿已备好',
    notifBody: '按你中午答应阿哲的方案写好，等你确认',
  },
} as const;

const VoiceBars: React.FC<{ frame: number; active: boolean; color: string }> = ({ frame, active, color }) =>
  active ? (
    <span style={{ display: 'inline-flex', alignItems: 'center', gap: 3, height: 14, marginLeft: 8 }}>
      {[0, 1, 2].map((i) => (
        <span
          key={i}
          style={{
            width: 2.5,
            height: 4 + 9 * (0.5 + 0.5 * Math.sin(frame * 0.55 + i * 1.9)),
            borderRadius: 2,
            background: color,
            opacity: 0.72,
          }}
        />
      ))}
    </span>
  ) : null;

const SoftHighlight: React.FC<{ text: string; start?: number; frame: number }> = ({ text, start, frame }) => {
  if (start === undefined) return <>{text}</>;
  const p = at(frame, start, 12, ease.expoOut);
  return (
    <span
      style={{
        display: 'inline',
        padding: '1px 6px 2px',
        margin: '0 -2px',
        borderRadius: 7,
        backgroundImage: `linear-gradient(${EMERALD_WASH}, ${EMERALD_WASH})`,
        backgroundRepeat: 'no-repeat',
        backgroundSize: `${p * 100}% 100%`,
        backgroundPosition: 'left center',
      }}
    >
      {text}
    </span>
  );
};

// ---- Act 1: Sunlit Cafe Lunch Table + Real Watch + Natural Human Dialogue ---------------------------------
const LunchScene: React.FC<{ lang: Lang; frame: number; fresh?: boolean }> = ({ lang, frame, fresh = false }) => {
  const c = COPY[lang];
  const f = fresh ? 0 : frame;
  const glow1 = fresh ? 0 : at(f, T.hl1, 10, ease.out) * (1 - 0.5 * at(f, T.hl1 + 14, 16, ease.out));
  const glow2 = fresh ? 0 : at(f, T.hl2, 10, ease.out);
  const markGlow = clamp(glow1 * 0.65 + glow2);

  return (
    <AbsoluteFill style={{ fontFamily: sansOf(lang), overflow: 'hidden' }}>
      {/* Photorealistic sunlit cafe lunch table (two lattes & lunch plates stay visible on right!) */}
      <Img src={staticFile('scenes/lunch-table.jpg')} style={{ position: 'absolute', width: 1920, height: 1080, objectFit: 'cover' }} />
      {/* Subtle warm-white readability wash on left-center only, keeping right-side sunlit lattes crisp & vivid */}
      <div
        style={{
          position: 'absolute',
          inset: 0,
          background: 'linear-gradient(90deg, rgba(252,250,247,0.30) 0%, rgba(252,250,247,0.16) 62%, rgba(252,250,247,0.02) 100%)',
        }}
      />

      <Watch lang={lang} frame={frame} markGlow={markGlow} />

      {/* Natural ambient dialogue column (clear of the right-hand sunlit lattes & plates!) */}
      <div
        style={{
          position: 'absolute',
          left: 536,
          top: 112,
          width: 916,
          height: 856,
          display: 'flex',
          flexDirection: 'column',
          justifyContent: 'center',
          gap: 22,
        }}
      >
        {/* Minimal documentary timestamp & place pill */}
        <div style={{ display: 'flex', alignItems: 'center', gap: 12, marginBottom: 4 }}>
          <div
            style={{
              display: 'inline-flex',
              alignItems: 'center',
              gap: 10,
              padding: '8px 16px',
              borderRadius: 999,
              background: 'rgba(255,255,255,0.84)',
              backdropFilter: 'blur(18px)',
              border: '1px solid rgba(255,255,255,0.75)',
              boxShadow: '0 6px 20px rgba(48,32,16,0.08)',
            }}
          >
            <span style={{ fontFamily: MONO, fontSize: 19, fontWeight: 650, color: INK, fontVariantNumeric: 'tabular-nums' }}>12:18</span>
            <span style={{ color: MUTED, fontSize: 18 }}>·</span>
            <span style={{ fontSize: 18, fontWeight: 520, color: SECONDARY }}>{c.place}</span>
          </div>
          <div
            style={{
              display: 'inline-flex',
              alignItems: 'center',
              gap: 8,
              padding: '8px 14px',
              borderRadius: 999,
              background: 'rgba(255,255,255,0.78)',
              backdropFilter: 'blur(18px)',
              border: '1px solid rgba(255,255,255,0.7)',
              boxShadow: '0 6px 20px rgba(48,32,16,0.06)',
            }}
          >
            <span style={{ width: 7.5, height: 7.5, borderRadius: 99, background: REC_RED }} />
            <span style={{ fontSize: 17, fontWeight: 520, color: SECONDARY }}>{c.listening}</span>
          </div>
        </div>

        {/* Four natural lunch exchanges */}
        {TURNS.map((timing, idx) => {
          const turn = c.turns[idx];
          const p = timing.start < 0 ? 1 : at(f, timing.start, 13, ease.expoOut);
          const alpha = timing.start < 0 ? 1 : at(f, timing.start, 8, ease.out);
          const isYou = timing.side === 'you';
          const speaking = !fresh && f >= timing.speakStart && f <= timing.speakEnd;
          if (alpha <= 0.005) return null;
          return (
            <div
              key={idx}
              style={{
                display: 'flex',
                flexDirection: 'column',
                alignItems: isYou ? 'flex-end' : 'flex-start',
                opacity: alpha,
                transform: `translateY(${mix(p, 22, 0)}px)`,
              }}
            >
              <div
                style={{
                  display: 'flex',
                  alignItems: 'center',
                  gap: 8,
                  marginBottom: 7,
                  padding: '0 6px',
                  flexDirection: isYou ? 'row-reverse' : 'row',
                }}
              >
                <span
                  style={{
                    fontSize: 17,
                    fontWeight: 600,
                    color: '#3D352D',
                    background: 'rgba(255,255,255,0.72)',
                    padding: '2px 10px',
                    borderRadius: 999,
                  }}
                >
                  {turn.who}
                </span>
                <VoiceBars frame={frame} active={speaking} color="#3D352D" />
              </div>
              <div
                style={{
                  maxWidth: 816,
                  padding: '19px 25px',
                  borderRadius: isYou ? '22px 6px 22px 22px' : '6px 22px 22px 22px',
                  background: isYou ? 'rgba(255,255,255,0.94)' : 'rgba(252,250,247,0.86)',
                  backdropFilter: 'blur(20px)',
                  border: isYou ? '1px solid rgba(255,255,255,0.95)' : '1px solid rgba(255,255,255,0.72)',
                  boxShadow: isYou
                    ? '0 14px 32px rgba(48,32,16,0.12), 0 2px 6px rgba(48,32,16,0.06)'
                    : '0 8px 22px rgba(48,32,16,0.08), 0 2px 4px rgba(48,32,16,0.04)',
                  fontSize: lang === 'en' ? 30 : 29,
                  lineHeight: 1.4,
                  fontWeight: isYou ? 520 : 460,
                  color: INK,
                  letterSpacing: lang === 'en' ? '-0.014em' : '-0.004em',
                }}
              >
                {turn.parts.map((seg, sIdx) => (
                  <SoftHighlight key={sIdx} text={seg.text} start={seg.hlAt} frame={f} />
                ))}
              </div>
            </div>
          );
        })}
      </div>
    </AbsoluteFill>
  );
};

// ---- Act 2: Launch-Video Turn — 12:18 → 14:48 + One Iconic Sentence ---------------------------------------
const TurnScene: React.FC<{ lang: Lang; frame: number }> = ({ lang, frame }) => {
  const c = COPY[lang];
  const cp = at(frame, T.clockStart, T.clockEnd - T.clockStart, ease.inOut);
  const mins = Math.round(mix(cp, 12 * 60 + 18, 14 * 60 + 48));
  const hh = String(Math.floor(mins / 60)).padStart(2, '0');
  const mm = String(mins % 60).padStart(2, '0');
  const clockLocked = frame >= T.clockEnd;

  const lineP = at(frame, T.cutToTurn + 4, 15, ease.expoOut);
  const pillP = at(frame, T.turnPill, 14, ease.expoOut);
  const exitP = at(frame, T.cutToMac - 8, 8, ease.in);

  return (
    <AbsoluteFill
      style={{
        background: DAYLIGHT,
        fontFamily: sansOf(lang),
        display: 'flex',
        flexDirection: 'column',
        alignItems: 'center',
        justifyContent: 'center',
        gap: 30,
      }}
    >
      <div
        style={{
          display: 'flex',
          flexDirection: 'column',
          alignItems: 'center',
          gap: 30,
          opacity: 1 - exitP,
          transform: exitP > 0 ? `translateY(${-exitP * 26}px)` : undefined,
        }}
      >
        {/* Rolling time 12:18 -> 14:48 */}
        <div style={{ display: 'inline-flex', alignItems: 'center', gap: 14 }}>
          <span
            style={{
              width: 10,
              height: 10,
              borderRadius: 99,
              background: clockLocked ? EMERALD : MUTED,
              transform: `scale(${clockLocked ? 1 : 0.78})`,
            }}
          />
          <span
            style={{
              fontFamily: MONO,
              fontSize: 34,
              fontWeight: 600,
              letterSpacing: '-0.02em',
              fontVariantNumeric: 'tabular-nums',
              color: clockLocked ? INK : SECONDARY,
            }}
          >
            {hh}:{mm}
          </span>
        </div>

        {/* Single Apple-keynote statement */}
        <div style={{ overflow: 'hidden', padding: '6px 0 12px' }}>
          <div
            style={{
              fontSize: lang === 'en' ? 68 : 64,
              fontWeight: 580,
              color: INK,
              letterSpacing: lang === 'en' ? '-0.032em' : '-0.02em',
              lineHeight: 1.15,
              textAlign: 'center',
              transform: `translateY(${mix(lineP, 68, 0)}px)`,
              opacity: clamp(lineP * 1.6),
            }}
          >
            {c.turnHeadline}
          </div>
        </div>

        {/* Quiet MoMo branch status pill appearing as 14:48 locks */}
        <div
          style={{
            display: 'inline-flex',
            alignItems: 'center',
            gap: 14,
            padding: '12px 22px 12px 14px',
            borderRadius: 999,
            background: '#FFFFFF',
            border: '1px solid rgba(29,29,31,0.08)',
            boxShadow: '0 12px 30px rgba(0,0,0,0.06), 0 2px 6px rgba(0,0,0,0.03)',
            opacity: clamp(pillP * 1.6),
            transform: `translateY(${mix(pillP, 18, 0)}px)`,
          }}
        >
          <div style={{ width: 32, height: 32, borderRadius: 9, background: '#F4F4F6', display: 'flex', alignItems: 'center', justifyContent: 'center', position: 'relative' }}>
            <div
              style={{
                width: 21,
                height: 21,
                background: INK,
                WebkitMaskImage: `url(${staticFile('watch/mark.svg')})`,
                WebkitMaskSize: 'contain',
                WebkitMaskRepeat: 'no-repeat',
                WebkitMaskPosition: 'center',
              }}
            />
            <span style={{ position: 'absolute', right: -2, bottom: -2, width: 9, height: 9, borderRadius: 99, background: EMERALD, border: '2px solid #FFFFFF' }} />
          </div>
          <span style={{ fontFamily: MONO, fontSize: 21, fontWeight: 520, color: SECONDARY }}>studio/web · signup/two-steps → main</span>
          <span
            style={{
              fontSize: 18,
              fontWeight: 600,
              color: EMERALD_INK,
              background: '#EAF8EF',
              borderRadius: 999,
              padding: '4px 12px',
            }}
          >
            {c.turnBadge}
          </span>
        </div>
      </div>
    </AbsoluteFill>
  );
};

// ---- Act 3: Lifelike macOS Desktop + Notification Banner + Proactive Real MoMo App ------------------------
const MAC_W = 1640;
const MAC_H = 1304;
const MAC_LEFT = (1920 - MAC_W) / 2; // 140
const MAC_TOP = 68;
// Verified pure-white padded perimeter around primary button on fresh proactive Mac screenshots
const BUTTON: Record<Lang, { x: number; y: number; w: number; h: number }> = {
  en: { x: 258, y: 745, w: 244, h: 69 },
  zh: { x: 258, y: 745, w: 188, h: 69 },
};

const MacMenuBar: React.FC<{ lang: Lang }> = ({ lang }) => {
  const c = COPY[lang];
  return (
    <div
      style={{
        position: 'absolute',
        left: 0,
        top: 0,
        width: 1920,
        height: 38,
        background: 'rgba(255,255,255,0.72)',
        backdropFilter: 'blur(24px)',
        borderBottom: '1px solid rgba(0,0,0,0.06)',
        display: 'flex',
        alignItems: 'center',
        justifyContent: 'space-between',
        padding: '0 22px',
        fontFamily: sansOf(lang),
        fontSize: 16,
        color: INK,
        boxSizing: 'border-box',
        zIndex: 40,
      }}
    >
      <div style={{ display: 'flex', alignItems: 'center', gap: 22 }}>
        {/* Crisp Apple glyph */}
        <svg width={14} height={17} viewBox="0 0 17 20" fill={INK}>
          <path d="M13.6 10.6c0-2.1 1.7-3.1 1.8-3.2-1-1.4-2.5-1.6-3-1.6-1.3-.1-2.5.8-3.2.8-.7 0-1.7-.7-2.8-.7-1.4 0-2.8.8-3.5 2.1-1.5 2.6-.4 6.5 1.1 8.6.7 1 1.6 2.2 2.7 2.2 1.1 0 1.5-.7 2.8-.7 1.3 0 1.7.7 2.8.7 1.2 0 1.9-1.1 2.6-2.1.8-1.2 1.2-2.4 1.2-2.4-.1 0-2.5-1-2.5-3.7zM11.4 4.2c.6-.7 1-1.7.9-2.7-.9 0-1.9.6-2.5 1.3-.5.6-1 1.6-.9 2.6 1 .1 2-.5 2.5-1.2z" />
        </svg>
        <span style={{ fontWeight: 680 }}>{c.menuApp}</span>
        {c.menuItems.map((m) => (
          <span key={m} style={{ fontWeight: 450, color: 'rgba(29,29,31,0.82)' }}>
            {m}
          </span>
        ))}
      </div>
      <div style={{ display: 'flex', alignItems: 'center', gap: 18 }}>
        {/* Wi-Fi icon */}
        <svg width={18} height={14} viewBox="0 0 20 15" fill="none" stroke={INK} strokeWidth={1.8} strokeLinecap="round">
          <path d="M2 5.2C6.4 1.6 13.6 1.6 18 5.2" />
          <path d="M5.2 8.4C7.9 6.2 12.1 6.2 14.8 8.4" />
          <circle cx="10" cy="12.2" r="1.3" fill={INK} stroke="none" />
        </svg>
        {/* Battery icon */}
        <svg width={26} height={13} viewBox="0 0 28 14" fill="none">
          <rect x={1} y={1.5} width={22} height={11} rx={3} stroke={INK} strokeOpacity={0.55} strokeWidth={1.3} />
          <rect x={3} y={3.5} width={16.5} height={7} rx={1.5} fill={INK} />
          <path d="M24.8 5v4" stroke={INK} strokeOpacity={0.5} strokeWidth={1.6} strokeLinecap="round" />
        </svg>
        <span style={{ fontWeight: 540, fontVariantNumeric: 'tabular-nums' }}>{c.menuClock}</span>
      </div>
    </div>
  );
};

const MacNotification: React.FC<{ lang: Lang; frame: number }> = ({ lang, frame }) => {
  if (frame < T.notifIn || frame > T.notifOut + 14) return null;
  const c = COPY[lang];
  const enter = at(frame, T.notifIn, 14, ease.expoOut);
  const leave = at(frame, T.notifOut, 12, ease.in);
  const x = mix(enter, 520, 0) + mix(leave, 0, 520);
  const opacity = clamp(enter * 2) * (1 - leave);
  return (
    <div
      style={{
        position: 'absolute',
        right: 18,
        top: 50,
        width: lang === 'en' ? 516 : 456,
        padding: '15px 18px',
        borderRadius: 20,
        background: 'rgba(255,255,255,0.95)',
        backdropFilter: 'blur(28px)',
        border: '1px solid rgba(255,255,255,0.95)',
        boxShadow: '0 0 0 1px rgba(0,0,0,0.06), 0 24px 54px rgba(0,0,0,0.16), 0 4px 12px rgba(0,0,0,0.07)',
        display: 'flex',
        alignItems: 'center',
        gap: 14,
        fontFamily: sansOf(lang),
        transform: `translateX(${x}px)`,
        opacity,
        zIndex: 60,
        boxSizing: 'border-box',
      }}
    >
      <div
        style={{
          width: 44,
          height: 44,
          borderRadius: 12,
          background: '#F4F4F6',
          border: '1px solid rgba(0,0,0,0.06)',
          display: 'flex',
          alignItems: 'center',
          justifyContent: 'center',
          flexShrink: 0,
          position: 'relative',
        }}
      >
        <div
          style={{
            width: 28,
            height: 28,
            background: INK,
            WebkitMaskImage: `url(${staticFile('watch/mark.svg')})`,
            WebkitMaskSize: 'contain',
            WebkitMaskRepeat: 'no-repeat',
            WebkitMaskPosition: 'center',
          }}
        />
        <span style={{ position: 'absolute', right: -2, bottom: -2, width: 11, height: 11, borderRadius: 99, background: EMERALD, border: '2px solid #FFFFFF' }} />
      </div>
      <div style={{ flex: 1, minWidth: 0 }}>
        <div style={{ display: 'flex', alignItems: 'baseline', justifyContent: 'space-between', marginBottom: 2 }}>
          <span style={{ fontSize: 16, fontWeight: 650, color: INK }}>{c.notifTitle}</span>
          <span style={{ fontSize: 13.5, fontWeight: 480, color: MUTED, flexShrink: 0, marginLeft: 8 }}>{c.notifNow}</span>
        </div>
        <div style={{ fontSize: 14.5, fontWeight: 450, color: SECONDARY, lineHeight: 1.35 }}>{c.notifBody}</div>
      </div>
    </div>
  );
};

const MacDesktopScene: React.FC<{ lang: Lang; frame: number }> = ({ lang, frame }) => {
  const img = (state: 'card' | 'decided') => staticFile(`mac/mac-${lang}-${state}.png`);
  const b = BUTTON[lang];
  const winIn = at(frame, T.cutToMac, 14, ease.expoOut);
  const press = at(frame, T.click - 3, 3, ease.out) - at(frame, T.click, 6, ease.out);

  const ringP = at(frame, T.click, 14, ease.expoOut);
  const ringOn = frame >= T.click && frame < T.click + 14;
  const clickCx = MAC_LEFT + b.x + b.w * 0.48;
  const clickCy = MAC_TOP + b.y + b.h * 0.52;

  return (
    <AbsoluteFill style={{ overflow: 'hidden' }}>
      {/* Airy macOS daylight desktop wallpaper */}
      <Img src={staticFile('scenes/mac-wallpaper.jpg')} style={{ position: 'absolute', width: 1920, height: 1080, objectFit: 'cover' }} />

      <MacMenuBar lang={lang} />

      {/* Real compiled 820x620 (@2x = 1640x1304) MoMo Mac App window at crisp 1.00x native scale */}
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
          transform: winIn < 1 ? `translateY(${mix(winIn, 24, 0)}px)` : undefined,
          boxShadow: '0 0 0 1px rgba(0,0,0,.13), 0 42px 92px rgba(15,23,42,.16), 0 10px 26px rgba(15,23,42,.07)',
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
                transform: `scale(${mix(press, 1, 0.955)})`,
              }}
            >
              <Img src={img('card')} style={{ position: 'absolute', left: -b.x, top: -b.y, width: MAC_W, height: MAC_H, maxWidth: 'none' }} />
            </div>
          </>
        )}

        {/* Soft pearl sheen across the confirmed PR bubble on Proceeded */}
        {frame >= T.swap && frame <= T.swap + 15 && (
          <div style={{ position: 'absolute', left: 204, top: 346, width: 1240, height: 434, pointerEvents: 'none' }}>
            <LightSweep at={T.swap} dur={14} w={1240} h={434} radius={24} color="#FFFFFF" strength={0.55} width={0.36} />
          </div>
        )}
      </div>

      {/* Subtle MoMo-emerald confirmation ring on click */}
      {ringOn && (
        <div
          style={{
            position: 'absolute',
            left: clickCx - mix(ringP, 28, 92),
            top: clickCy - mix(ringP, 28, 92),
            width: mix(ringP, 56, 184),
            height: mix(ringP, 56, 184),
            borderRadius: 999,
            border: `${mix(ringP, 2.5, 1)}px solid ${EMERALD}`,
            opacity: (1 - ringP) * 0.54,
            pointerEvents: 'none',
            zIndex: 55,
          }}
        />
      )}

      {/* Proactive macOS notification banner */}
      <MacNotification lang={lang} frame={frame} />

      {/* Crafted curved-arc macOS Pointer */}
      {frame >= T.ptrIn && (
        <Pointer
          keys={[
            { f: T.ptrIn, x: MAC_LEFT + 1060, y: MAC_TOP + 960 },
            { f: T.ptrAt, x: MAC_LEFT + b.x + b.w * 0.48, y: MAC_TOP + b.y + b.h * 0.56 },
          ]}
          clicks={[T.click]}
          size={48}
          ring="rgba(29,29,31,0.22)"
          exitAt={T.ptrOut}
          exitDur={14}
        />
      )}
    </AbsoluteFill>
  );
};

// ---- Film (3-act cinema cut rhythm, zero crossfade double-text, zero zoom whooshes, exact f=450 == f=0) ---
export const Film: React.FC<{ lang?: Lang }> = ({ lang = 'en' }) => {
  const f = useCurrentFrame();
  // Soft daylight breath (never crossfades two readable texts over each other!)
  const veil1In = at(f, T.cutToTurn - 6, 6, ease.in);
  const veil1Out = at(f, T.cutToTurn, 6, ease.out);
  const veil1 = f >= T.cutToTurn - 6 && f < T.cutToTurn + 6 ? (f < T.cutToTurn ? veil1In : 1 - veil1Out) : 0;

  const macIn = at(f, T.cutToMac, 8, ease.out);

  const loopIn = at(f, T.loopFade, T.loopMid - T.loopFade, ease.in);
  const loopOut = at(f, T.loopMid, N - T.loopMid, ease.out);
  const loopVeil = f >= T.loopFade ? (f < T.loopMid ? loopIn : 1 - loopOut) : 0;

  return (
    <AbsoluteFill style={{ background: DAYLIGHT, overflow: 'hidden' }}>
      {f < T.cutToTurn && <LunchScene lang={lang} frame={f} />}
      {f >= T.cutToTurn && f < T.cutToMac && <TurnScene lang={lang} frame={f} />}
      {f >= T.cutToMac && f < T.loopMid && (
        <AbsoluteFill style={{ opacity: macIn }}>
          <MacDesktopScene lang={lang} frame={f} />
        </AbsoluteFill>
      )}
      {f >= T.loopMid && <LunchScene lang={lang} frame={f} fresh />}
      {veil1 > 0.005 && <AbsoluteFill style={{ background: DAYLIGHT, opacity: veil1, pointerEvents: 'none' }} />}
      {loopVeil > 0.005 && <AbsoluteFill style={{ background: DAYLIGHT, opacity: loopVeil, pointerEvents: 'none' }} />}
    </AbsoluteFill>
  );
};

export const FilmZh: React.FC = () => <Film lang="zh" />;
export const duration = N;
