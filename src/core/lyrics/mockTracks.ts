import { detectLang } from './parser';
import type { LyricLine, LyricRole, LyricSyllable, LyricTrack } from './types';

interface RawSylSpec {
  t: string; // text
  d: number; // duration in seconds
  g?: number; // gap before this syllable (seconds), default 0.015
  sp?: boolean; // trailing space
}

interface RawLineSpec {
  start: number;
  role?: LyricRole;
  translation?: string;
  syls: RawSylSpec[];
}

function buildLines(trackId: string, specs: RawLineSpec[]): LyricLine[] {
  return specs.map((spec, idx) => {
    let cursor = spec.start;
    const syllables: LyricSyllable[] = spec.syls.map((s, sIdx) => {
      if (sIdx > 0) {
        cursor += s.g ?? 0.015;
      }
      const startTime = cursor;
      const endTime = cursor + s.d;
      cursor = endTime;
      const lang = detectLang(s.t);
      const hasTrailingSpace = s.sp !== undefined ? s.sp : lang === 'en' && sIdx < spec.syls.length - 1;
      return {
        id: `${trackId}-l${idx}-s${sIdx}`,
        text: s.t,
        startTime,
        endTime,
        lang,
        hasTrailingSpace,
      };
    });

    return {
      id: `${trackId}-l${idx}`,
      index: idx,
      startTime: syllables[0]?.startTime ?? spec.start,
      endTime: syllables[syllables.length - 1]?.endTime ?? spec.start + 1,
      role: spec.role ?? 'lead',
      translation: spec.translation,
      syllables,
    };
  });
}

export function createArtworkDataUrl(
  palette: [string, string, string, string],
  monogram: string,
  subtitle: string
): string {
  const canvas = document.createElement('canvas');
  canvas.width = 512;
  canvas.height = 512;
  const ctx = canvas.getContext('2d');
  if (!ctx) return '';

  const base = ctx.createLinearGradient(0, 0, 512, 512);
  base.addColorStop(0, palette[0]);
  base.addColorStop(0.55, palette[1]);
  base.addColorStop(1, palette[2]);
  ctx.fillStyle = base;
  ctx.fillRect(0, 0, 512, 512);

  const drawOrb = (x: number, y: number, r: number, color: string, alpha: number) => {
    ctx.save();
    ctx.globalAlpha = alpha;
    const g = ctx.createRadialGradient(x, y, 0, x, y, r);
    g.addColorStop(0, color);
    g.addColorStop(1, 'rgba(0,0,0,0)');
    ctx.fillStyle = g;
    ctx.beginPath();
    ctx.arc(x, y, r, 0, Math.PI * 2);
    ctx.fill();
    ctx.restore();
  };

  drawOrb(120, 140, 290, palette[3], 0.85);
  drawOrb(410, 360, 310, palette[1], 0.8);
  drawOrb(370, 110, 220, '#ffffff', 0.24);
  drawOrb(150, 410, 240, palette[3], 0.55);

  ctx.save();
  ctx.strokeStyle = 'rgba(255,255,255,0.16)';
  ctx.lineWidth = 2;
  for (let r = 82; r <= 200; r += 38) {
    ctx.beginPath();
    ctx.arc(256, 236, r, 0, Math.PI * 2);
    ctx.stroke();
  }
  ctx.restore();

  ctx.fillStyle = 'rgba(255,255,255,0.92)';
  ctx.font = '700 84px -apple-system, "PingFang SC", "SF Pro Display", sans-serif';
  ctx.textAlign = 'center';
  ctx.textBaseline = 'middle';
  ctx.fillText(monogram, 256, 236);

  ctx.fillStyle = 'rgba(255,255,255,0.72)';
  ctx.font = '600 22px -apple-system, "SF Pro Display", sans-serif';
  ctx.fillText(subtitle.toUpperCase(), 256, 444);

  return canvas.toDataURL('image/png');
}

/** Built-in tracks for normal highlights, eligible sustains, and the line-length limit. */
export function buildMockTracks(): LyricTrack[] {
  // Chinese timing and line-length examples.
  const zhLines = buildLines('zh-long', [
    {
      start: 0.6,
      translation: '7 字常速行 · 默认时长未达阈值',
      syls: [
        { t: '风', d: 0.22 },
        { t: '穿', d: 0.22 },
        { t: '过', d: 0.22 },
        { t: '霓', d: 0.24 },
        { t: '虹', d: 0.24 },
        { t: '街', d: 0.24 },
        { t: '角', d: 0.26 },
      ],
    },
    {
      start: 2.8,
      translation: '4 字整段约 2.94 秒 · 默认阈值 3.00 秒',
      syls: [
        { t: '想', d: 0.42 },
        { t: '你', d: 0.42 },
        { t: '的', d: 0.40 },
        { t: '夜', d: 1.65 },
      ],
    },
    {
      start: 6.3,
      translation: '空格前后各 4 字 · 分别按时长判断',
      syls: [
        { t: '在', d: 0.24 },
        { t: '黑', d: 0.26 },
        { t: '夜', d: 0.28 },
        { t: '里', d: 0.28, sp: true },
        { t: '绽', d: 0.56 },
        { t: '放', d: 0.58 },
        { t: '光', d: 0.62 },
        { t: '芒', d: 1.15 },
      ],
    },
    {
      start: 11.1,
      translation: '8 字连续长句 · 超过长音特效的字数上限',
      syls: [
        { t: '星', d: 0.54 },
        { t: '河', d: 0.56 },
        { t: '尽', d: 0.56 },
        { t: '头', d: 0.58 },
        { t: '为', d: 0.54 },
        { t: '你', d: 0.56 },
        { t: '守', d: 0.62 },
        { t: '候', d: 0.95 },
      ],
    },
    {
      start: 16.9,
      translation: '单字拖腔 1.90 秒 · 默认阈值 1.20 秒',
      syls: [
        { t: '光', d: 1.90 },
      ],
    },
    {
      start: 19.6,
      translation: '6 字常速过渡 · 展示普通逐字扫光',
      syls: [
        { t: '像', d: 0.28 },
        { t: '川', d: 0.30 },
        { t: '流', d: 0.32 },
        { t: '般', d: 0.30 },
        { t: '不', d: 0.32 },
        { t: '息', d: 0.36 },
      ],
    },
    {
      start: 22.3,
      translation: '4 字尾音 · 约 3.08 秒，达到默认阈值',
      syls: [
        { t: '永', d: 0.62 },
        { t: '恒', d: 0.65 },
        { t: '不', d: 0.58 },
        { t: '忘', d: 1.18 },
      ],
    },
  ]);

  // Mixed-script lyrics with independent Chinese and English length limits.
  const mixedLines = buildLines('mix-gloria', [
    {
      start: 0.6,
      translation: '英文 6 字母、中文 4 字 · 分开计数并各按时长判定',
      syls: [
        { t: 'Gloria', d: 1.65, sp: true },
        { t: '不', d: 0.52 },
        { t: '要', d: 0.55 },
        { t: '害', d: 0.60 },
        { t: '怕', d: 1.15 },
      ],
    },
    {
      start: 5.8,
      translation: '英文 6 字母、中文 6 字 · 分开判定长音',
      syls: [
        { t: 'Gloria', d: 1.55, sp: true },
        { t: '爱', d: 0.52 },
        { t: '里', d: 0.52 },
        { t: '没', d: 0.54 },
        { t: '有', d: 0.56 },
        { t: '惧', d: 0.62 },
        { t: '怕', d: 1.05 },
      ],
    },
    {
      start: 11.9,
      translation: '空格前 3 字、空格后 5 字 · 展示普通连续扫光',
      syls: [
        { t: '我', d: 0.32 },
        { t: '的', d: 0.30 },
        { t: '爱', d: 0.46, sp: true },
        { t: '像', d: 0.30 },
        { t: '川', d: 0.32 },
        { t: '流', d: 0.34 },
        { t: '不', d: 0.34 },
        { t: '息', d: 0.44 },
      ],
    },
    {
      start: 15.6,
      translation: '中文 4 字、英文 5 字母 · 分开判定长音',
      syls: [
        { t: '这', d: 0.52 },
        { t: '是', d: 0.52 },
        { t: '一', d: 0.58 },
        { t: '条', d: 1.15, sp: true },
        { t: 'Ah-ooh', d: 1.75, sp: false },
      ],
    },
    {
      start: 20.9,
      translation: 'Forever 分开计数 · 中文连续 8 字仅扫光',
      syls: [
        { t: 'Forever,', d: 1.08, sp: true },
        { t: 'forever', d: 1.16, sp: true },
        { t: '把', d: 0.52 },
        { t: '彷', d: 0.54 },
        { t: '徨', d: 0.54 },
        { t: '的', d: 0.50 },
        { t: '心', d: 0.58 },
        { t: '都', d: 0.56 },
        { t: '点', d: 0.64 },
        { t: '亮', d: 0.96 },
      ],
    },
  ]);

  // English words compared within short and long lyric lines.
  const enLongLines = buildLines('en-beyond7', [
    {
      start: 0.6,
      translation: '常速铺垫行 — 均未达 1.0s 单词阈值，纯粹丝滑扫光',
      syls: [
        { t: 'I', d: 0.24 },
        { t: "don't", d: 0.28 },
        { t: 'need', d: 0.32 },
        { t: 'no', d: 0.26 },
        { t: 'light', d: 0.48 },
        { t: 'to', d: 0.22 },
        { t: 'see', d: 0.48 },
        { t: 'you', d: 0.66, sp: false },
      ],
    },
    {
      start: 4.1,
      translation: '闪耀吧（5 字母基准长音 · 2.15s ≥ 1.0s）',
      syls: [{ t: 'Shine', d: 2.15, sp: false }],
    },
    {
      start: 6.9,
      translation: 'Tonight 7 字母 · 单独按时长判断',
      syls: [
        { t: 'Stay', d: 0.40 },
        { t: 'with', d: 0.32 },
        { t: 'me', d: 0.38 },
        { t: 'Tonight', d: 1.85, sp: false },
      ],
    },
    {
      start: 10.6,
      translation: 'Remember 8 字母 · 仅扫光',
      syls: [
        { t: 'We', d: 0.34 },
        { t: 'will', d: 0.38 },
        { t: 'Remember', d: 2.10, sp: false },
      ],
    },
    {
      start: 14.2,
      translation: 'Apologize 9 字母 · 仅扫光',
      syls: [
        { t: 'Never', d: 0.56 },
        { t: 'Apologize', d: 2.35, sp: false },
      ],
    },
    {
      start: 17.9,
      translation: '这是属于你的黄金时刻（golden 1.20s / hour 2.20s）',
      syls: [
        { t: "It's", d: 0.32 },
        { t: 'your', d: 0.40 },
        { t: 'golden', d: 1.20 },
        { t: 'hour', d: 2.20, sp: false },
      ],
    },
  ]);

  // Track 04: Starlight Echo — Lead + Right-Aligned Backing Vocals + Bilingual Translations
  const duetLines = buildLines('duet-echo', [
    {
      start: 0.6,
      role: 'lead',
      translation: 'When starlight drifts across the quiet sea',
      syls: [
        { t: '当', d: 0.48 },
        { t: '星', d: 0.56 },
        { t: '光', d: 1.12, sp: true },
        { t: '落', d: 0.34 },
        { t: '在', d: 0.30 },
        { t: '海', d: 0.38 },
        { t: '面', d: 0.56 },
      ],
    },
    {
      start: 4.8,
      role: 'backing',
      translation: '（轻轻闪烁着）',
      syls: [
        { t: '(Shine', d: 1.15 },
        { t: 'on,', d: 0.52 },
        { t: 'shine', d: 0.62 },
        { t: 'on)', d: 1.25, sp: false },
      ],
    },
    {
      start: 9.0,
      role: 'lead',
      translation: 'We hold this breathing moment without fear',
      syls: [
        { t: '拥', d: 0.52 },
        { t: '抱', d: 0.56 },
        { t: '彼', d: 0.52 },
        { t: '此', d: 0.54 },
        { t: '的', d: 0.50 },
        { t: '模', d: 0.64 },
        { t: '样', d: 1.15 },
      ],
    },
    {
      start: 14.1,
      role: 'backing',
      translation: '(Echoing softly inside the light)',
      syls: [
        { t: '在', d: 0.52 },
        { t: '光', d: 0.72 },
        { t: '里', d: 0.52 },
        { t: '慢', d: 0.54 },
        { t: '慢', d: 0.54 },
        { t: '回', d: 0.62 },
        { t: '响', d: 1.05 },
      ],
    },
    {
      start: 19.3,
      role: 'lead',
      translation: '永远别让这份温柔褪色',
      syls: [
        { t: 'Let', d: 0.36 },
        { t: 'every', d: 0.46 },
        { t: 'heartbeat', d: 1.35 },
        { t: 'Illuminate', d: 2.05, sp: false },
      ],
    },
    {
      start: 24.1,
      role: 'backing',
      translation: '（直至永恒）',
      syls: [{ t: '(Forevermore)', d: 2.25, sp: false }],
    },
  ]);

  return [
    {
      id: 'mix-gloria',
      title: 'Gloria · 单行交错',
      artist: '中英混排整段对照 · Track 01',
      album: 'Beyond iOS 26.1',
      badge: '中英混排',
      description: '用中英混排和空格分段检查连续扫光与长音判定',
      duration: 29.0,
      coverDataUrl: createArtworkDataUrl(
        ['#26101e', '#6e1d3a', '#1c122e', '#ff5d7a'],
        'G',
        'MIXED SCRIPT TEST'
      ),
      lines: mixedLines,
      isMock: true,
      bpm: 76,
      chordProgression: [
        [60, 64, 67, 71],
        [57, 60, 64, 69],
        [53, 57, 60, 64],
        [55, 59, 62, 67],
      ],
    },
    {
      id: 'zh-long',
      title: '夜色长鸣',
      artist: '纯中文动态阈值基准 · Track 02',
      album: 'All-Language Lyric Benchmark',
      badge: '纯中文',
      description: '对照 8 字禁用、单字拖腔与满足时值的 4 字长音',
      duration: 26.2,
      coverDataUrl: createArtworkDataUrl(
        ['#0f1638', '#2a1859', '#091f38', '#4f7cff'],
        '夜',
        'ZH SUSTAIN BENCHMARK'
      ),
      lines: zhLines,
      isMock: true,
      bpm: 72,
      chordProgression: [
        [57, 60, 64, 71],
        [53, 57, 60, 67],
        [55, 59, 62, 69],
        [52, 55, 59, 64],
      ],
    },
    {
      id: 'en-beyond7',
      title: 'Beyond Seven',
      artist: '7 / 8 / 9 字母长词对照 · Track 03',
      album: 'Kerning & Wave Study',
      badge: '超长英文',
      description: '用短行 Shine 和较长的英文歌词对照上浮与普通扫光',
      duration: 23.0,
      coverDataUrl: createArtworkDataUrl(
        ['#2e1a09', '#7d3a12', '#1f0e14', '#ffb648'],
        '7+',
        'GOLDEN HOUR STUDY'
      ),
      lines: enLongLines,
      isMock: true,
      bpm: 74,
      chordProgression: [
        [58, 62, 65, 69],
        [53, 57, 60, 65],
        [55, 58, 62, 67],
        [51, 55, 58, 62],
      ],
    },
    {
      id: 'duet-echo',
      title: '星河回响',
      artist: '主唱 + 右对齐和声 + 双语 · Track 04',
      album: 'Spatial Typography',
      badge: '和声双语',
      description: '验证主唱左对齐、伴唱右对齐小字号、紧贴翻译副行与 GPU 景深',
      duration: 27.5,
      coverDataUrl: createArtworkDataUrl(
        ['#08242c', '#10545e', '#17143b', '#38e8c6'],
        '✦',
        'LEAD + BACKING + SUB'
      ),
      lines: duetLines,
      isMock: true,
      bpm: 70,
      chordProgression: [
        [54, 58, 61, 66],
        [59, 63, 66, 70],
        [56, 59, 63, 68],
        [52, 56, 59, 63],
      ],
    },
  ];
}
