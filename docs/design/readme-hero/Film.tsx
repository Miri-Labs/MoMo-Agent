// MoMo README hero (v12): unified 16 s lifelike launch story supporting both developer (`pr`) and everyday
// workplace (`followup`) scenarios in MoMo's bright Apple daylight aesthetic.
//
// Act 1 (12:18 · Sunlit Cafe Table): Natural 2-speaker conversation over coffee while Apple Watch records;
//   you explicitly take on the task and confirm a last-second detail/change.
// Act 2 (12:18 → 14:48 · The Launch Turn): Clean daylight cut; clock rolls 12:18 → 14:48 over one keynote line.
// Act 3 (14:48 · Proactive Mac App): Lifelike macOS desktop + proactive notification + real compiled MoMo Mac app
//   speaking first with zero user prompt. Pointer clicks primary CTA → real app flips to Proceeded + replies.
// Act 4 (The Result): Lifelike result window opens right on the desktop — GitHub Draft PR #142 (`pr`) or
//   Apple Mail Sent + Thu 10:00 AM Calendar Invite (`followup`) — closing the loop completely.
import React from 'react';
import { AbsoluteFill, Img, staticFile, useCurrentFrame } from 'remotion';
import { at, clamp, ease, fonts, LightSweep, mix, Pointer, rand } from '../../kit';

type Lang = 'en' | 'zh';
type Scenario = 'pr' | 'followup';
export const FPS = 30;
const N = 480; // 16.0 s — exact 160 ticks at 10 Hz so the Watch waveform wraps cleanly at 480 == 0

const T = {
  // Act 1: 12:18 sunlit cafe lunch conversation (Turn 1 opens already visible at f=0)
  t2: 30,
  hl1: 60,
  t3: 84,
  t4: 112,
  hl2: 138,
  // Act 2: Launch-video turn (12:18 -> 14:48)
  cutToTurn: 178,
  clockStart: 184,
  clockEnd: 212,
  turnPill: 208,
  // Act 3: 14:48 lifelike macOS desktop + proactive notification + real MoMo Mac app
  cutToMac: 246,
  notifIn: 252,
  notifOut: 302,
  ptrIn: 310,
  ptrAt: 332,
  click: 336,
  swap: 338,
  ptrOut: 338,
  // Act 4: Tangible result window opens on the macOS desktop
  resultOpen: 382,
  resultConfirm: 396,
  // Loop bookend soft daylight breath back to sunlit cafe f=0 (zero text overprint!)
  loopFade: 464,
  loopMid: 471,
} as const;

export const JOINS = [
  { at: T.cutToTurn - 4, len: 18 },
  { at: T.cutToMac - 4, len: 18 },
  { at: T.click - 3, len: 18 },
  { at: T.resultOpen - 2, len: 20 },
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

const GLASS_PILL: React.CSSProperties = {
  display: 'inline-flex',
  alignItems: 'center',
  borderRadius: 999,
  backdropFilter: 'blur(18px)',
  border: '1px solid rgba(255,255,255,0.75)',
  boxShadow: '0 6px 20px rgba(48,32,16,0.07)',
};

const MoMoMark: React.FC<{ size: number; color: string; opacity?: number; style?: React.CSSProperties }> = ({ size, color, opacity = 1, style }) => (
  <div
    style={{
      width: size,
      height: size,
      background: color,
      opacity,
      WebkitMaskImage: `url(${staticFile('watch/mark.svg')})`,
      WebkitMaskSize: 'contain',
      WebkitMaskRepeat: 'no-repeat',
      WebkitMaskPosition: 'center',
      ...style,
    }}
  />
);

const MoMoBadge: React.FC<{ box: number; mark: number; radius: number; dot: number }> = ({ box, mark, radius, dot }) => (
  <div
    style={{
      width: box,
      height: box,
      borderRadius: radius,
      background: '#F4F4F6',
      border: '1px solid rgba(0,0,0,0.06)',
      display: 'flex',
      alignItems: 'center',
      justifyContent: 'center',
      flexShrink: 0,
      position: 'relative',
    }}
  >
    <MoMoMark size={mark} color={INK} />
    <span style={{ position: 'absolute', right: -2, bottom: -2, width: dot, height: dot, borderRadius: 99, background: EMERALD, border: '2px solid #FFFFFF' }} />
  </div>
);

// ---- Shared speech schedule (drives Watch CaptureDotsFrame waveform bursts & speaker voice bars) ----------
type TurnTiming = { side: 'other' | 'you'; start: number; speakStart: number; speakEnd: number; peak: number };
const TURNS: readonly TurnTiming[] = [
  { side: 'other', start: -99, speakStart: 2, speakEnd: 24, peak: 0.78 }, // speakStart=2 avoids f=479->0 pop
  { side: 'you', start: T.t2, speakStart: T.t2, speakEnd: 68, peak: 0.94 },
  { side: 'other', start: T.t3, speakStart: T.t3, speakEnd: 104, peak: 0.76 },
  { side: 'you', start: T.t4, speakStart: T.t4, speakEnd: 148, peak: 0.98 },
];

// ---- Watch (real Watch screen + exact CaptureDotsFrame / CaptureMeter physics) ----------------------------
const WATCH = { scale: 600 / 880, left: 102, top: 240 };
const TICKS = (N / FPS) * 10; // 160 ticks at 10 Hz
const COLS = 29;
const ROWS = 15;

const SAMPLES = (() => {
  const raw = new Array<number>(TICKS * 2).fill(0);
  let seed = 29;
  for (let k = 0; k < TICKS; k++) {
    const f = (k * FPS) / 10;
    const hit = TURNS.find((t) => f >= t.speakStart && f <= t.speakEnd);
    let v = 0.08 + 0.09 * Math.sin((2 * Math.PI * k) / 20) ** 2;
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

const Meter: React.FC<{ frame: number }> = ({ frame }) => {
  const u = Math.floor((frame * 10) / FPS);
  const hp = 416 / COLS;
  const pitch = Math.min(hp, 17);
  const dots: React.ReactNode[] = [];
  for (let c = 0; c < COLS; c++) {
    const idx = (((u - (COLS - 1) + c) % TICKS) + TICKS) % TICKS;
    const s = SAMPLES[idx];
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
      <MoMoMark size={164} color={WATCH_INK} opacity={0.22 + markGlow * 0.3} style={{ position: 'absolute', left: 204 - 82, top: 288 - 82 }} />
      <Meter frame={frame} />
    </div>
    <Img src={staticFile('watch/bezel.png')} style={{ position: 'absolute', width: 560, height: 880 }} />
  </div>
);

// ---- Scenario-specific copy & Mac button coordinates ------------------------------------------------------
type Seg = { text: string; hlAt?: number };
type DialogTurn = { who: string; parts: Seg[] };
type Box = { x: number; y: number; w: number; h: number };

const MENU = {
  en: { app: 'MoMo Agent', items: ['File', 'Edit', 'View', 'Window'], clock: 'Tue 2:48 PM', listening: 'Watch recording', now: 'now' },
  zh: { app: 'MoMo Agent', items: ['文件', '编辑', '显示', '窗口'], clock: '周二 14:48', listening: '手表正在录音', now: '刚刚' },
} as const;

type ScenarioData = {
  prefix: 'mac' | 'mac-followup';
  button: Box;
  notifWidth: number;
  place: string;
  turns: readonly DialogTurn[];
  turnHeadline: string;
  turnMeta: string;
  turnBadge: string;
  turnMetaMono?: boolean;
  notifTitle: string;
  notifBody: string;
  resultApp: string;
};

const SCENARIOS: Record<Scenario, Record<Lang, ScenarioData>> = {
  pr: {
    en: {
      prefix: 'mac',
      button: { x: 258, y: 745, w: 245, h: 70 },
      notifWidth: 516,
      place: 'Lunch with Sam',
      turns: [
        { who: 'Sam', parts: [{ text: '“Five steps to sign up is brutal. Half of new users drop off.”' }] },
        { who: 'You', parts: [{ text: '“Got it — ' }, { text: 'I’ll cut it to email and a code', hlAt: T.hl1 }, { text: ' when I’m back.”' }] },
        { who: 'Sam', parts: [{ text: '“Dropping the template picker too?”' }] },
        { who: 'You', parts: [{ text: '“No, ' }, { text: 'keep it — move it to their first project', hlAt: T.hl2 }, { text: '.”' }] },
      ],
      turnHeadline: 'Back at your desk. MoMo beat you to it.',
      turnMeta: 'studio/web · signup/two-steps → main',
      turnMetaMono: true,
      turnBadge: 'Draft PR ready',
      notifTitle: 'Signup PR ready for review',
      notifBody: 'Heard you & Sam at lunch · signup/two-steps',
      resultApp: 'Safari',
    },
    zh: {
      prefix: 'mac',
      button: { x: 258, y: 745, w: 189, h: 70 },
      notifWidth: 456,
      place: '和阿哲吃午饭',
      turns: [
        { who: '阿哲', parts: [{ text: '「注册那五步太劝退了，新用户一半卡在半路。」' }] },
        { who: '你', parts: [{ text: '「行，' }, { text: '下午回去我改成只留邮箱和验证码', hlAt: T.hl1 }, { text: '。」' }] },
        { who: '阿哲', parts: [{ text: '「那选模板也一起砍了？」' }] },
        { who: '你', parts: [{ text: '「别，' }, { text: '模板得留着，挪到第一次建项目再弹', hlAt: T.hl2 }, { text: '。」' }] },
      ],
      turnHeadline: '回到工位，MoMo 已经替你写好了。',
      turnMeta: 'studio/web · signup/two-steps → main',
      turnMetaMono: true,
      turnBadge: '草稿 PR 已就绪',
      notifTitle: '注册改版 PR 草稿已备好',
      notifBody: '按你中午答应阿哲的方案写好，等你确认',
      resultApp: 'Safari 浏览器',
    },
  },
  followup: {
    en: {
      prefix: 'mac-followup',
      button: { x: 258, y: 745, w: 234, h: 70 },
      notifWidth: 516,
      place: 'Coffee with Alex',
      turns: [
        { who: 'Alex', parts: [{ text: '“Could you send over the Q4 proposal so we can review it next week?”' }] },
        { who: 'You', parts: [{ text: '“Sure — ' }, { text: 'I’ll email it over and invite you for Tuesday', hlAt: T.hl1 }, { text: '.”' }] },
        { who: 'Alex', parts: [{ text: '“I’m flying Tuesday — could we do Thursday at 10 AM, and CC Claire?”' }] },
        { who: 'You', parts: [{ text: '“Done — ' }, { text: 'Thursday at 10 AM, and I’ll CC Claire', hlAt: T.hl2 }, { text: '.”' }] },
      ],
      turnHeadline: 'Back at your desk. MoMo beat you to it.',
      turnMeta: 'Q4 Proposal (CC Claire) · Thu 10:00 AM invite',
      turnBadge: 'Ready to send',
      notifTitle: 'Proposal email & Thu invite ready',
      notifBody: 'Attached PDF · CC Claire · Thu 10:00 AM',
      resultApp: 'Mail',
    },
    zh: {
      prefix: 'mac-followup',
      button: { x: 258, y: 745, w: 200, h: 70 },
      notifWidth: 456,
      place: '和陈总喝咖啡',
      turns: [
        { who: '陈总', parts: [{ text: '「秋季合作报价能发我一版吗？下周和团队过一下。」' }] },
        { who: '你', parts: [{ text: '「行，' }, { text: '下午回去发你邮箱，顺便约下周二下午的会', hlAt: T.hl1 }, { text: '。」' }] },
        { who: '陈总', parts: [{ text: '「周二我出差，改周四上午十点行吗？顺便抄送林总监。」' }] },
        { who: '你', parts: [{ text: '「没问题，' }, { text: '周四上午十点，记着抄送林总监', hlAt: T.hl2 }, { text: '。」' }] },
      ],
      turnHeadline: '回到工位，MoMo 已经替你备好了。',
      turnMeta: '报价邮件（抄送林总监）· 周四 10:00 会议邀请',
      turnBadge: '等你确认',
      notifTitle: '报价邮件与周四会议邀请已备好',
      notifBody: '已附 PDF、抄送林总监并改至周四 10:00',
      resultApp: '邮件',
    },
  },
};

const PR_COPY = {
  en: {
    title: 'Cut signup to two steps, keep template picker for first project',
    draft: 'Draft',
    metaPre: 'opened just now · wants to merge 2 commits into',
    metaFrom: 'from',
    files: '2 files changed',
    tag1: '5 steps → 2 steps',
    tag2: 'First project only',
    checksTitle: 'All checks have passed',
    checksSub: '2 successful checks · Ready whenever you want to publish',
    cta: 'Ready for review',
  },
  zh: {
    title: '将注册缩减为两步，首次建项目保留模板选择',
    draft: 'Draft 草稿',
    metaPre: '刚刚创建 · 拟合并 2 个提交至',
    metaFrom: '来自',
    files: '改动 2 个文件',
    tag1: '5 步缩减为 2 步',
    tag2: '仅首次建项目触发',
    checksTitle: '全部检查已通过',
    checksSub: '2 项 CI 检查通过 · 确认无误后即可转为正式 PR',
    cta: 'Ready for review',
  },
} as const;

const MAIL_COPY = {
  en: {
    mailbox: 'Sent · Today, 2:48 PM',
    subject: 'Q4 Proposal & Thursday 10:00 AM Sync',
    sentBadge: 'Sent',
    toLabel: 'To',
    toVal: 'Alex Chen <alex@northstar.co>',
    ccLabel: 'CC',
    ccVal: 'Claire Lin <claire@northstar.co>',
    body1: 'Hi Alex — great catching up over coffee earlier.',
    body2: 'Attached is the Q4 proposal as promised. I moved our walkthrough to Thursday at 10:00 AM and looped Claire in as requested.',
    fileName: 'Q4-Proposal-2026.pdf',
    fileMeta: 'PDF Document · 1.4 MB · Attached',
    calMonth: 'THU',
    calDay: '18',
    calTitle: 'Q4 Proposal Walkthrough · Thu 10:00 – 10:30 AM',
    calSub: 'Calendar invite sent to Alex Chen & Claire Lin · Rescheduled from Tue',
    calBadge: 'On Calendar',
  },
  zh: {
    mailbox: '已发送 · 今天 14:48',
    subject: '秋季合作报价单 & 周四 10:00 方案沟通会',
    sentBadge: '已发送',
    toLabel: '收件人',
    toVal: '陈总 <chen@northstar.co>',
    ccLabel: '抄送',
    ccVal: '林总监 <lin@northstar.co>',
    body1: '陈总您好，中午咖啡聊得很愉快。',
    body2: '按约附上秋季合作报价单 PDF；会议也已按您的出差安排调整到周四上午 10:00，并一并抄送林总监。',
    fileName: '秋季合作报价单-2026.pdf',
    fileMeta: 'PDF 文档 · 1.4 MB · 已附带',
    calMonth: '周四',
    calDay: '18',
    calTitle: '秋季合作方案沟通 · 周四 10:00 – 10:30',
    calSub: '日历邀请已发给陈总、林总监 · 已从原定周二调整',
    calBadge: '已加入日历',
  },
} as const;

const VoiceBars: React.FC<{ frame: number; active: boolean }> = ({ frame, active }) =>
  active ? (
    <span style={{ display: 'inline-flex', alignItems: 'center', gap: 3, height: 14, marginLeft: 8 }}>
      {[0, 1, 2].map((i) => (
        <span
          key={i}
          style={{
            width: 2.5,
            height: 4 + 9 * (0.5 + 0.5 * Math.sin(frame * 0.55 + i * 1.9)),
            borderRadius: 2,
            background: '#3D352D',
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
const LunchScene: React.FC<{ scenario: Scenario; lang: Lang; frame: number; fresh?: boolean }> = ({ scenario, lang, frame, fresh = false }) => {
  const s = SCENARIOS[scenario][lang];
  const f = fresh ? 0 : frame;
  const glow1 = fresh ? 0 : at(f, T.hl1, 10, ease.out) * (1 - 0.5 * at(f, T.hl1 + 14, 16, ease.out));
  const glow2 = fresh ? 0 : at(f, T.hl2, 10, ease.out);
  const markGlow = clamp(glow1 * 0.65 + glow2);

  return (
    <AbsoluteFill style={{ fontFamily: sansOf(lang), overflow: 'hidden' }}>
      <Img src={staticFile('scenes/lunch-table.jpg')} style={{ position: 'absolute', width: 1920, height: 1080, objectFit: 'cover' }} />
      <div
        style={{
          position: 'absolute',
          inset: 0,
          background: 'linear-gradient(90deg, rgba(252,250,247,0.30) 0%, rgba(252,250,247,0.16) 62%, rgba(252,250,247,0.02) 100%)',
        }}
      />

      <Watch lang={lang} frame={frame} markGlow={markGlow} />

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
          gap: 20,
        }}
      >
        <div style={{ display: 'flex', alignItems: 'center', gap: 12, marginBottom: 4 }}>
          <div style={{ ...GLASS_PILL, gap: 10, padding: '8px 16px', background: 'rgba(255,255,255,0.84)' }}>
            <span style={{ fontFamily: MONO, fontSize: 19, fontWeight: 650, color: INK, fontVariantNumeric: 'tabular-nums' }}>12:18</span>
            <span style={{ color: MUTED, fontSize: 18 }}>·</span>
            <span style={{ fontSize: 18, fontWeight: 520, color: SECONDARY }}>{s.place}</span>
          </div>
          <div style={{ ...GLASS_PILL, gap: 8, padding: '8px 14px', background: 'rgba(255,255,255,0.78)' }}>
            <span style={{ width: 7.5, height: 7.5, borderRadius: 99, background: REC_RED }} />
            <span style={{ fontSize: 17, fontWeight: 520, color: SECONDARY }}>{MENU[lang].listening}</span>
          </div>
        </div>

        {TURNS.map((timing, idx) => {
          const turn = s.turns[idx];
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
                <span style={{ fontSize: 17, fontWeight: 600, color: '#3D352D', background: 'rgba(255,255,255,0.72)', padding: '2px 10px', borderRadius: 999 }}>
                  {turn.who}
                </span>
                <VoiceBars frame={frame} active={speaking} />
              </div>
              <div
                style={{
                  maxWidth: 816,
                  padding: '18px 24px',
                  borderRadius: isYou ? '22px 6px 22px 22px' : '6px 22px 22px 22px',
                  background: isYou ? 'rgba(255,255,255,0.94)' : 'rgba(252,250,247,0.86)',
                  backdropFilter: 'blur(20px)',
                  border: isYou ? '1px solid rgba(255,255,255,0.95)' : '1px solid rgba(255,255,255,0.72)',
                  boxShadow: isYou
                    ? '0 14px 32px rgba(48,32,16,0.12), 0 2px 6px rgba(48,32,16,0.06)'
                    : '0 8px 22px rgba(48,32,16,0.08), 0 2px 4px rgba(48,32,16,0.04)',
                  fontSize: lang === 'en' ? 29 : 28,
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
const TurnScene: React.FC<{ scenario: Scenario; lang: Lang; frame: number }> = ({ scenario, lang, frame }) => {
  const s = SCENARIOS[scenario][lang];
  const cp = at(frame, T.clockStart, T.clockEnd - T.clockStart, ease.inOut);
  const mins = Math.round(mix(cp, 12 * 60 + 18, 14 * 60 + 48));
  const hh = String(Math.floor(mins / 60)).padStart(2, '0');
  const mm = String(mins % 60).padStart(2, '0');
  const clockLocked = frame >= T.clockEnd;

  const lineP = at(frame, T.cutToTurn + 4, 15, ease.expoOut);
  const pillP = at(frame, T.turnPill, 14, ease.expoOut);
  const exitP = at(frame, T.cutToMac - 8, 8, ease.in);

  return (
    <AbsoluteFill style={{ background: DAYLIGHT, fontFamily: sansOf(lang), display: 'flex', alignItems: 'center', justifyContent: 'center' }}>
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
        <div style={{ display: 'inline-flex', alignItems: 'center', gap: 14 }}>
          <span style={{ width: 10, height: 10, borderRadius: 99, background: clockLocked ? EMERALD : MUTED, transform: `scale(${clockLocked ? 1 : 0.78})` }} />
          <span style={{ fontFamily: MONO, fontSize: 34, fontWeight: 600, letterSpacing: '-0.02em', fontVariantNumeric: 'tabular-nums', color: clockLocked ? INK : SECONDARY }}>
            {hh}:{mm}
          </span>
        </div>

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
            {s.turnHeadline}
          </div>
        </div>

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
          <MoMoBadge box={32} mark={21} radius={9} dot={9} />
          <span style={{ fontFamily: s.turnMetaMono ? MONO : sansOf(lang), fontSize: 21, fontWeight: 520, color: SECONDARY }}>{s.turnMeta}</span>
          <span style={{ fontSize: 18, fontWeight: 600, color: EMERALD_INK, background: '#EAF8EF', borderRadius: 999, padding: '4px 12px' }}>{s.turnBadge}</span>
        </div>
      </div>
    </AbsoluteFill>
  );
};

// ---- Act 3 + Act 4: Lifelike macOS Desktop -> Proactive MoMo App -> Concrete Result Window ----------------
const MAC_W = 1640;
const MAC_H = 1304;
const MAC_LEFT = (1920 - MAC_W) / 2;
const MAC_TOP = 68;

const MacMenuBar: React.FC<{ lang: Lang; activeApp: string }> = ({ lang, activeApp }) => {
  const m = MENU[lang];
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
        zIndex: 80,
      }}
    >
      <div style={{ display: 'flex', alignItems: 'center', gap: 22 }}>
        <svg width={14} height={17} viewBox="0 0 17 20" fill={INK}>
          <path d="M13.6 10.6c0-2.1 1.7-3.1 1.8-3.2-1-1.4-2.5-1.6-3-1.6-1.3-.1-2.5.8-3.2.8-.7 0-1.7-.7-2.8-.7-1.4 0-2.8.8-3.5 2.1-1.5 2.6-.4 6.5 1.1 8.6.7 1 1.6 2.2 2.7 2.2 1.1 0 1.5-.7 2.8-.7 1.3 0 1.7.7 2.8.7 1.2 0 1.9-1.1 2.6-2.1.8-1.2 1.2-2.4 1.2-2.4-.1 0-2.5-1-2.5-3.7zM11.4 4.2c.6-.7 1-1.7.9-2.7-.9 0-1.9.6-2.5 1.3-.5.6-1 1.6-.9 2.6 1 .1 2-.5 2.5-1.2z" />
        </svg>
        <span style={{ fontWeight: 680 }}>{activeApp}</span>
        {m.items.map((item) => (
          <span key={item} style={{ fontWeight: 450, color: 'rgba(29,29,31,0.82)' }}>
            {item}
          </span>
        ))}
      </div>
      <div style={{ display: 'flex', alignItems: 'center', gap: 18 }}>
        <svg width={18} height={14} viewBox="0 0 20 15" fill="none" stroke={INK} strokeWidth={1.8} strokeLinecap="round">
          <path d="M2 5.2C6.4 1.6 13.6 1.6 18 5.2" />
          <path d="M5.2 8.4C7.9 6.2 12.1 6.2 14.8 8.4" />
          <circle cx="10" cy="12.2" r="1.3" fill={INK} stroke="none" />
        </svg>
        <svg width={26} height={13} viewBox="0 0 28 14" fill="none">
          <rect x={1} y={1.5} width={22} height={11} rx={3} stroke={INK} strokeOpacity={0.55} strokeWidth={1.3} />
          <rect x={3} y={3.5} width={16.5} height={7} rx={1.5} fill={INK} />
          <path d="M24.8 5v4" stroke={INK} strokeOpacity={0.5} strokeWidth={1.6} strokeLinecap="round" />
        </svg>
        <span style={{ fontWeight: 540, fontVariantNumeric: 'tabular-nums' }}>{m.clock}</span>
      </div>
    </div>
  );
};

const MacNotification: React.FC<{ scenario: Scenario; lang: Lang; frame: number }> = ({ scenario, lang, frame }) => {
  if (frame < T.notifIn || frame > T.notifOut + 14) return null;
  const s = SCENARIOS[scenario][lang];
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
        width: s.notifWidth,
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
      <MoMoBadge box={44} mark={28} radius={12} dot={11} />
      <div style={{ flex: 1, minWidth: 0 }}>
        <div style={{ display: 'flex', alignItems: 'baseline', justifyContent: 'space-between', marginBottom: 2 }}>
          <span style={{ fontSize: 16, fontWeight: 650, color: INK }}>{s.notifTitle}</span>
          <span style={{ fontSize: 13.5, fontWeight: 480, color: MUTED, flexShrink: 0, marginLeft: 8 }}>{MENU[lang].now}</span>
        </div>
        <div style={{ fontSize: 14.5, fontWeight: 450, color: SECONDARY, lineHeight: 1.35 }}>{s.notifBody}</div>
      </div>
    </div>
  );
};

// Shared macOS result window shell (traffic lights + optional toolbar pill)
const ResultShell: React.FC<{ frame: number; lang: Lang; height: number; top: number; toolbar: React.ReactNode; children: React.ReactNode }> = ({
  frame,
  lang,
  height,
  top,
  toolbar,
  children,
}) => {
  const openP = at(frame, T.resultOpen, 14, ease.expoOut);
  return (
    <div
      style={{
        position: 'absolute',
        left: 196,
        top,
        width: 1528,
        height,
        borderRadius: 20,
        overflow: 'hidden',
        background: '#FFFFFF',
        fontFamily: sansOf(lang),
        opacity: clamp(openP * 1.9),
        transform: openP < 1 ? `translateY(${mix(openP, 42, 0)}px) scale(${mix(openP, 0.975, 1)})` : undefined,
        transformOrigin: '50% 45%',
        boxShadow: '0 0 0 1px rgba(0,0,0,.14), 0 46px 104px rgba(15,23,42,.22), 0 12px 28px rgba(15,23,42,.10)',
        zIndex: 70,
        display: 'flex',
        flexDirection: 'column',
      }}
    >
      <div
        style={{
          height: 54,
          background: '#F6F6F8',
          borderBottom: '1px solid rgba(0,0,0,0.08)',
          display: 'flex',
          alignItems: 'center',
          justifyContent: 'space-between',
          padding: '0 20px',
          flexShrink: 0,
        }}
      >
        <div style={{ display: 'flex', alignItems: 'center', gap: 9 }}>
          {['#FF5F57', '#FEBC2E', '#28C840'].map((col) => (
            <span key={col} style={{ width: 13, height: 13, borderRadius: 99, background: col, boxShadow: 'inset 0 0 0 0.5px rgba(0,0,0,0.12)' }} />
          ))}
        </div>
        {toolbar}
        <div style={{ width: 72 }} />
      </div>
      {children}
    </div>
  );
};

// Act 4 (`pr`): Lifelike Safari + GitHub Draft PR #142 result window (tight vertical proportions, zero dead gap!)
const GitHubPRWindow: React.FC<{ lang: Lang; frame: number }> = ({ lang, frame }) => {
  if (frame < T.resultOpen) return null;
  const c = PR_COPY[lang];
  const checkP = at(frame, T.resultConfirm, 10, ease.expoOut);
  const branchChip: React.CSSProperties = { fontFamily: MONO, fontSize: 15, fontWeight: 550, color: '#0969DA', background: '#DDF4FF', borderRadius: 6, padding: '2px 8px' };
  const diffLine = (kind: 'del' | 'add' | 'ctx', num: string, code: string) => {
    const bg = kind === 'del' ? '#FFEBE9' : kind === 'add' ? '#DAFBE1' : '#FFFFFF';
    const gutterBg = kind === 'del' ? '#FFD7D5' : kind === 'add' ? '#ACEEBB' : '#FFFFFF';
    const fg = kind === 'del' ? '#82071E' : kind === 'add' ? '#116329' : '#57606A';
    const sig = kind === 'del' ? '−' : kind === 'add' ? '+' : ' ';
    return (
      <div key={`${kind}-${num}-${code}`} style={{ display: 'flex', background: bg, fontFamily: MONO, fontSize: 16.5, lineHeight: '32px', color: fg }}>
        <span style={{ width: 54, textAlign: 'right', paddingRight: 12, background: gutterBg, color: 'rgba(31,35,40,0.45)', flexShrink: 0 }}>{num}</span>
        <span style={{ width: 28, textAlign: 'center', fontWeight: 700, flexShrink: 0 }}>{sig}</span>
        <span style={{ whiteSpace: 'pre', paddingRight: 16 }}>{code}</span>
      </div>
    );
  };

  return (
    <ResultShell
      frame={frame}
      lang={lang}
      height={816}
      top={142}
      toolbar={
        <div
          style={{
            width: 540,
            height: 32,
            borderRadius: 9,
            background: 'rgba(0,0,0,0.055)',
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'center',
            gap: 7,
            fontSize: 14.5,
            fontWeight: 500,
            color: INK,
          }}
        >
          <svg width={11} height={13} viewBox="0 0 12 14" fill="none" stroke="#6E6E73" strokeWidth={1.5}>
            <rect x={1.5} y={6} width={9} height={6.5} rx={1.5} />
            <path d="M3.5 6V4.2a2.5 2.5 0 0 1 5 0V6" />
          </svg>
          <span>github.com/studio/web/pull/142</span>
        </div>
      }
    >
      <div style={{ padding: '30px 46px 32px', flex: 1, display: 'flex', flexDirection: 'column', justifyContent: 'space-between', background: '#FFFFFF' }}>
        <div>
          <div style={{ display: 'flex', alignItems: 'center', gap: 10, marginBottom: 12, color: '#656D76', fontSize: 16 }}>
            <svg width={22} height={22} viewBox="0 0 16 16" fill="#1F2328">
              <path d="M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27s1.36.09 2 .27c1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48 0 1.07-.01 1.93-.01 2.2 0 .21.15.46.55.38A8.01 8.01 0 0 0 16 8c0-4.42-3.58-8-8-8Z" />
            </svg>
            <span>studio</span>
            <span>/</span>
            <span style={{ fontWeight: 650, color: '#1F2328' }}>web</span>
            <span>·</span>
            <span>Pull requests</span>
          </div>

          <div style={{ fontSize: lang === 'en' ? 32 : 31, fontWeight: 650, color: '#1F2328', letterSpacing: '-0.02em', lineHeight: 1.25, marginBottom: 14 }}>
            <span>{c.title}</span> <span style={{ fontWeight: 400, color: '#656D76' }}>#142</span>
          </div>

          <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', paddingBottom: 20, marginBottom: 22, borderBottom: '1px solid #D0D7DE' }}>
            <div style={{ display: 'flex', alignItems: 'center', gap: 10, fontSize: 16, color: '#656D76' }}>
              <span style={{ display: 'inline-flex', alignItems: 'center', gap: 7, padding: '6px 14px', borderRadius: 999, background: '#6E7781', color: '#FFFFFF', fontSize: 15, fontWeight: 600 }}>
                <svg width={15} height={15} viewBox="0 0 16 16" fill="#FFFFFF">
                  <path d="M3.25 1A2.25 2.25 0 0 1 4 5.372v5.256a2.251 2.251 0 1 1-1.5 0V5.372A2.251 2.251 0 0 1 3.25 1Zm9.5 14a2.25 2.25 0 1 1 0-4.5 2.25 2.25 0 0 1 0 4.5ZM2.5 3.25a.75.75 0 1 0 1.5 0 .75.75 0 0 0-1.5 0ZM3.25 12a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5Zm9.5 0a.75.75 0 1 0 0 1.5.75.75 0 0 0 0-1.5ZM14 7.5a1.25 1.25 0 1 1-2.5 0 1.25 1.25 0 0 1 2.5 0Zm0-4.25a1.25 1.25 0 1 1-2.5 0 1.25 1.25 0 0 1 2.5 0Z" />
                </svg>
                {c.draft}
              </span>
              <span style={{ fontWeight: 600, color: '#1F2328' }}>momo-agent</span>
              <span>{c.metaPre}</span>
              <span style={branchChip}>main</span>
              <span>{c.metaFrom}</span>
              <span style={branchChip}>signup/two-steps</span>
            </div>
            <div style={{ display: 'flex', alignItems: 'center', gap: 10, fontFamily: MONO, fontSize: 16, fontWeight: 600 }}>
              <span style={{ fontFamily: sansOf(lang), fontWeight: 500, color: '#656D76' }}>{c.files}</span>
              <span style={{ color: '#1A7F37' }}>+48</span>
              <span style={{ color: '#CF222E' }}>−91</span>
            </div>
          </div>

          <div style={{ border: '1px solid #D0D7DE', borderRadius: 10, overflow: 'hidden', marginBottom: 16 }}>
            <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', padding: '10px 18px', background: '#F6F8FA', borderBottom: '1px solid #D0D7DE' }}>
              <div style={{ display: 'flex', alignItems: 'center', gap: 12 }}>
                <span style={{ fontFamily: MONO, fontSize: 16, fontWeight: 650, color: '#1F2328' }}>src/auth/SignupFlow.tsx</span>
                <span style={{ fontSize: 14, fontWeight: 550, color: EMERALD_INK, background: '#EAF8EF', borderRadius: 999, padding: '2px 10px' }}>{c.tag1}</span>
              </div>
              <span style={{ fontFamily: MONO, fontSize: 15, fontWeight: 600 }}>
                <span style={{ color: '#1A7F37', marginRight: 8 }}>+32</span>
                <span style={{ color: '#CF222E' }}>−91</span>
              </span>
            </div>
            {diffLine('del', '24', 'const STEPS = [Email, Code, Profile, Team, TemplatePicker];')}
            {diffLine('add', '24', 'const STEPS = [EmailStep, VerificationCodeStep];')}
          </div>

          <div style={{ border: '1px solid #D0D7DE', borderRadius: 10, overflow: 'hidden' }}>
            <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', padding: '10px 18px', background: '#F6F8FA', borderBottom: '1px solid #D0D7DE' }}>
              <div style={{ display: 'flex', alignItems: 'center', gap: 12 }}>
                <span style={{ fontFamily: MONO, fontSize: 16, fontWeight: 650, color: '#1F2328' }}>src/projects/NewProjectModal.tsx</span>
                <span style={{ fontSize: 14, fontWeight: 550, color: EMERALD_INK, background: '#EAF8EF', borderRadius: 999, padding: '2px 10px' }}>{c.tag2}</span>
              </div>
              <span style={{ fontFamily: MONO, fontSize: 15, fontWeight: 600, color: '#1A7F37' }}>+16</span>
            </div>
            {diffLine('ctx', '18', 'export function NewProjectModal({ isFirstProject }: Props) {')}
            {diffLine('add', '19', '  if (isFirstProject) return <TemplatePicker onSelect={create} />;')}
            {diffLine('ctx', '20', '  return <BlankProjectForm onSubmit={create} />;')}
          </div>
        </div>

        <div
          style={{
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'space-between',
            padding: '15px 22px',
            borderRadius: 12,
            background: '#F6F8FA',
            border: '1px solid #D0D7DE',
            opacity: clamp(checkP * 1.6),
            transform: checkP < 1 ? `translateY(${mix(checkP, 12, 0)}px)` : undefined,
          }}
        >
          <div style={{ display: 'flex', alignItems: 'center', gap: 14 }}>
            <div style={{ width: 32, height: 32, borderRadius: 99, background: '#1F883D', display: 'flex', alignItems: 'center', justifyContent: 'center' }}>
              <svg width={18} height={18} viewBox="0 0 16 16" fill="none" stroke="#FFFFFF" strokeWidth={2.2} strokeLinecap="round" strokeLinejoin="round">
                <path d="M3.2 8.4 L6.4 11.6 L12.8 4.8" />
              </svg>
            </div>
            <div>
              <div style={{ fontSize: 17, fontWeight: 650, color: '#1F2328' }}>{c.checksTitle}</div>
              <div style={{ fontSize: 14.5, color: '#656D76', marginTop: 1 }}>{c.checksSub}</div>
            </div>
          </div>
          <div style={{ padding: '9px 18px', borderRadius: 8, background: '#1F883D', color: '#FFFFFF', fontSize: 15.5, fontWeight: 600 }}>{c.cta}</div>
        </div>
      </div>
    </ResultShell>
  );
};

// Act 4 (`followup`): Lifelike Apple Mail (Sent, PDF attached, CC Claire) + Apple Calendar Invite confirmation
const MailCalendarWindow: React.FC<{ lang: Lang; frame: number }> = ({ lang, frame }) => {
  if (frame < T.resultOpen) return null;
  const c = MAIL_COPY[lang];
  const calP = at(frame, T.resultConfirm, 10, ease.expoOut);

  return (
    <ResultShell
      frame={frame}
      lang={lang}
      height={816}
      top={142}
      toolbar={<span style={{ fontSize: 15.5, fontWeight: 560, color: SECONDARY }}>{c.mailbox}</span>}
    >
      <div style={{ padding: '32px 50px 34px', flex: 1, display: 'flex', flexDirection: 'column', justifyContent: 'space-between', background: '#FFFFFF' }}>
        <div>
          {/* Subject + Sent pill */}
          <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', marginBottom: 20 }}>
            <div style={{ fontSize: lang === 'en' ? 31 : 30, fontWeight: 650, color: INK, letterSpacing: '-0.02em' }}>{c.subject}</div>
            <span
              style={{
                display: 'inline-flex',
                alignItems: 'center',
                gap: 7,
                padding: '6px 15px',
                borderRadius: 999,
                background: '#EAF8EF',
                color: EMERALD_INK,
                fontSize: 15.5,
                fontWeight: 650,
                border: '1px solid rgba(34,184,84,0.28)',
              }}
            >
              <svg width={15} height={15} viewBox="0 0 16 16" fill="none" stroke={EMERALD_INK} strokeWidth={2.3} strokeLinecap="round" strokeLinejoin="round">
                <path d="M3 8.4 L6.4 11.8 L13 4.6" />
              </svg>
              {c.sentBadge}
            </span>
          </div>

          {/* To + CC rows (highlighting the last-second CC Claire / 抄送林总监!) */}
          <div style={{ display: 'flex', flexDirection: 'column', gap: 11, paddingBottom: 22, marginBottom: 24, borderBottom: '1px solid rgba(0,0,0,0.08)', fontSize: 17 }}>
            <div style={{ display: 'flex', alignItems: 'center', gap: 14 }}>
              <span style={{ width: 64, color: MUTED, fontWeight: 500 }}>{c.toLabel}</span>
              <span style={{ color: INK, fontWeight: 520, background: '#F4F4F6', borderRadius: 8, padding: '4px 12px' }}>{c.toVal}</span>
            </div>
            <div style={{ display: 'flex', alignItems: 'center', gap: 14 }}>
              <span style={{ width: 64, color: MUTED, fontWeight: 500 }}>{c.ccLabel}</span>
              <span style={{ color: EMERALD_INK, fontWeight: 600, background: '#EAF8EF', border: '1px solid rgba(34,184,84,0.28)', borderRadius: 8, padding: '4px 12px' }}>
                {c.ccVal}
              </span>
            </div>
          </div>

          {/* Clean natural email body */}
          <div style={{ fontSize: 21, lineHeight: 1.58, color: INK, marginBottom: 26, fontWeight: 430 }}>
            <div style={{ marginBottom: 10 }}>{c.body1}</div>
            <div>{c.body2}</div>
          </div>

          {/* Attached PDF proposal chip */}
          <div
            style={{
              display: 'inline-flex',
              alignItems: 'center',
              gap: 15,
              padding: '13px 20px',
              borderRadius: 14,
              background: '#F7F7F9',
              border: '1px solid rgba(0,0,0,0.08)',
            }}
          >
            <div
              style={{
                width: 40,
                height: 44,
                borderRadius: 9,
                background: '#E5484D',
                color: '#FFFFFF',
                fontFamily: MONO,
                fontSize: 12.5,
                fontWeight: 700,
                display: 'flex',
                alignItems: 'center',
                justifyContent: 'center',
              }}
            >
              PDF
            </div>
            <div>
              <div style={{ fontSize: 17, fontWeight: 620, color: INK }}>{c.fileName}</div>
              <div style={{ fontSize: 14.5, color: SECONDARY, marginTop: 2 }}>{c.fileMeta}</div>
            </div>
          </div>
        </div>

        {/* Embedded Apple Calendar Invite confirmation card (Thu 10:00 AM, moved from Tue!) */}
        <div
          style={{
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'space-between',
            padding: '18px 24px',
            borderRadius: 16,
            background: '#F7F7F9',
            border: '1px solid rgba(0,0,0,0.08)',
            opacity: clamp(calP * 1.6),
            transform: calP < 1 ? `translateY(${mix(calP, 12, 0)}px)` : undefined,
          }}
        >
          <div style={{ display: 'flex', alignItems: 'center', gap: 18 }}>
            {/* Authentic Apple Calendar mini tile */}
            <div style={{ width: 52, height: 52, borderRadius: 12, overflow: 'hidden', background: '#FFFFFF', border: '1px solid rgba(0,0,0,0.10)', boxShadow: '0 2px 6px rgba(0,0,0,0.06)', flexShrink: 0 }}>
              <div style={{ height: 17, background: '#FF3B30', color: '#FFFFFF', fontSize: 10.5, fontWeight: 700, display: 'flex', alignItems: 'center', justifyContent: 'center', letterSpacing: '0.02em' }}>
                {c.calMonth}
              </div>
              <div style={{ height: 35, color: INK, fontSize: 22, fontWeight: 700, display: 'flex', alignItems: 'center', justifyContent: 'center', fontVariantNumeric: 'tabular-nums' }}>
                {c.calDay}
              </div>
            </div>
            <div>
              <div style={{ fontSize: 19, fontWeight: 650, color: INK }}>{c.calTitle}</div>
              <div style={{ fontSize: 15, color: SECONDARY, marginTop: 3 }}>{c.calSub}</div>
            </div>
          </div>
          <span
            style={{
              display: 'inline-flex',
              alignItems: 'center',
              gap: 7,
              padding: '8px 16px',
              borderRadius: 999,
              background: '#1F883D',
              color: '#FFFFFF',
              fontSize: 15,
              fontWeight: 600,
            }}
          >
            <svg width={15} height={15} viewBox="0 0 16 16" fill="none" stroke="#FFFFFF" strokeWidth={2.3} strokeLinecap="round" strokeLinejoin="round">
              <path d="M3 8.4 L6.4 11.8 L13 4.6" />
            </svg>
            {c.calBadge}
          </span>
        </div>
      </div>
    </ResultShell>
  );
};

const MacDesktopScene: React.FC<{ scenario: Scenario; lang: Lang; frame: number }> = ({ scenario, lang, frame }) => {
  const s = SCENARIOS[scenario][lang];
  const img = (state: 'card' | 'decided') => staticFile(`mac/${s.prefix}-${lang}-${state}.png`);
  const b = s.button;
  const winIn = at(frame, T.cutToMac, 14, ease.expoOut);
  const resRecede = at(frame, T.resultOpen, 14, ease.expoOut);
  const press = at(frame, T.click - 3, 3, ease.out) - at(frame, T.click, 6, ease.out);
  const clickX = MAC_LEFT + b.x + b.w * 0.48;
  const clickY = MAC_TOP + b.y + b.h * 0.56;

  const ringP = at(frame, T.click, 10, ease.expoOut);
  const ringOn = frame >= T.click && frame < T.click + 10;

  return (
    <AbsoluteFill style={{ overflow: 'hidden' }}>
      <Img src={staticFile('scenes/mac-wallpaper.jpg')} style={{ position: 'absolute', width: 1920, height: 1080, objectFit: 'cover' }} />
      <MacMenuBar lang={lang} activeApp={frame >= T.resultOpen + 4 ? s.resultApp : MENU[lang].app} />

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
          transform:
            resRecede > 0
              ? `translateY(${mix(resRecede, 0, -14)}px) scale(${mix(resRecede, 1, 0.965)})`
              : winIn < 1
                ? `translateY(${mix(winIn, 24, 0)}px)`
                : undefined,
          transformOrigin: '50% 35%',
          opacity: mix(resRecede, 1, 0.72),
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

        {frame >= T.swap && frame <= T.swap + 15 && (
          <div style={{ position: 'absolute', left: 204, top: 346, width: 1240, height: 590, pointerEvents: 'none' }}>
            <LightSweep at={T.swap} dur={14} w={1240} h={590} radius={24} color="#FFFFFF" strength={0.55} width={0.36} />
          </div>
        )}
      </div>

      {ringOn && (
        <div
          style={{
            position: 'absolute',
            left: clickX - mix(ringP, 24, 72),
            top: clickY - mix(ringP, 24, 72),
            width: mix(ringP, 48, 144),
            height: mix(ringP, 48, 144),
            borderRadius: 999,
            border: `${mix(ringP, 2.4, 1)}px solid ${EMERALD}`,
            opacity: (1 - ringP) * 0.52,
            pointerEvents: 'none',
            zIndex: 55,
          }}
        />
      )}

      <MacNotification scenario={scenario} lang={lang} frame={frame} />

      {frame >= T.ptrIn && frame < T.resultOpen && (
        <Pointer
          keys={[
            { f: T.ptrIn, x: MAC_LEFT + 1060, y: MAC_TOP + 960 },
            { f: T.ptrAt, x: clickX, y: clickY },
          ]}
          clicks={[T.click]}
          size={48}
          ring={false}
          exitAt={T.ptrOut}
          exitDur={14}
        />
      )}

      {scenario === 'pr' ? <GitHubPRWindow lang={lang} frame={frame} /> : <MailCalendarWindow lang={lang} frame={frame} />}
    </AbsoluteFill>
  );
};

// ---- Film (4-act launch story, zero crossfade double-text, zero zoom whooshes, exact f=480 == f=0) --------
export const Film: React.FC<{ scenario?: Scenario; lang?: Lang }> = ({ scenario = 'pr', lang = 'en' }) => {
  const f = useCurrentFrame();
  const veil1In = at(f, T.cutToTurn - 6, 6, ease.in);
  const veil1Out = at(f, T.cutToTurn, 6, ease.out);
  const veil1 = f >= T.cutToTurn - 6 && f < T.cutToTurn + 6 ? (f < T.cutToTurn ? veil1In : 1 - veil1Out) : 0;

  const macIn = at(f, T.cutToMac, 8, ease.out);

  const loopIn = at(f, T.loopFade, T.loopMid - T.loopFade, ease.in);
  const loopOut = at(f, T.loopMid, N - T.loopMid, ease.out);
  const loopVeil = f >= T.loopFade ? (f < T.loopMid ? loopIn : 1 - loopOut) : 0;

  return (
    <AbsoluteFill style={{ background: DAYLIGHT, overflow: 'hidden' }}>
      {f < T.cutToTurn && <LunchScene scenario={scenario} lang={lang} frame={f} />}
      {f >= T.cutToTurn && f < T.cutToMac && <TurnScene scenario={scenario} lang={lang} frame={f} />}
      {f >= T.cutToMac && f < T.loopMid && (
        <AbsoluteFill style={{ opacity: macIn }}>
          <MacDesktopScene scenario={scenario} lang={lang} frame={f} />
        </AbsoluteFill>
      )}
      {f >= T.loopMid && <LunchScene scenario={scenario} lang={lang} frame={f} fresh />}
      {veil1 > 0.005 && <AbsoluteFill style={{ background: DAYLIGHT, opacity: veil1, pointerEvents: 'none' }} />}
      {loopVeil > 0.005 && <AbsoluteFill style={{ background: DAYLIGHT, opacity: loopVeil, pointerEvents: 'none' }} />}
    </AbsoluteFill>
  );
};

export const FilmZh: React.FC = () => <Film scenario="pr" lang="zh" />;
export const FollowupEn: React.FC = () => <Film scenario="followup" lang="en" />;
export const FollowupZh: React.FC = () => <Film scenario="followup" lang="zh" />;
export const duration = N;
