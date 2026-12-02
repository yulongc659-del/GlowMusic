export type LyricRole = 'lead' | 'backing';

export type LangTag = 'zh' | 'en' | 'other';

export interface LyricSyllable {
  id: string;
  text: string;
  startTime: number; // seconds
  endTime: number; // seconds
  lang: LangTag;
  hasTrailingSpace: boolean;
}

export interface LyricLine {
  id: string;
  index: number;
  startTime: number; // seconds
  endTime: number; // seconds
  role: LyricRole;
  alignment?: 'left' | 'right';
  translation?: string;
  syllables: LyricSyllable[];
}

export type RGBColor = [number, number, number]; // normalized 0..1

export interface ExtractedPalette {
  colors: [RGBColor, RGBColor, RGBColor, RGBColor, RGBColor, RGBColor];
  highlightColor: RGBColor; // vivid highlight for optical bloom tint
}

export interface LyricTrack {
  id: string;
  title: string;
  artist: string;
  album: string;
  badge: string;
  description: string;
  duration: number;
  coverDataUrl: string;
  lines: LyricLine[];
  isMock?: boolean;
  audioUrl?: string;
  bpm?: number;
  chordProgression?: number[][]; // MIDI notes for ambient synth
}
