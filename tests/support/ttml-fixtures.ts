import { readFileSync } from 'node:fs';
import { URL } from 'node:url';

export function readTtml(file: string) {
  return readFileSync(new URL('../fixtures/ttml/' + file, import.meta.url), 'utf8');
}
