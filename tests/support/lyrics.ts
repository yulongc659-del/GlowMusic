import type { LyricLine } from '../../src/core/lyrics/types';

export const ttml = (paragraphs: string) =>
  '<tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata"><body><div>' +
  paragraphs + '</div></body></tt>';

export function lyricText(line: LyricLine) {
  return line.syllables.map((token) => token.text + (token.hasTrailingSpace ? ' ' : '')).join('').trim();
}
