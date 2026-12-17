import { afterEach, beforeEach, vi } from 'vitest';

let unexpected: string[];
beforeEach(() => {
  unexpected = [];
  // Individual integration tests may replace this with a strict local
  // transport. jsdom does not load external resources by default.
  vi.stubGlobal('fetch', (input: RequestInfo | URL) => {
    const url = String(input);
    unexpected.push(url);
    throw new Error('Unexpected network request in offline test: ' + url);
  });
});

afterEach(() => {
  if (unexpected.length) throw new Error('Unexpected offline fetch attempts: ' + unexpected.join(', '));
});
