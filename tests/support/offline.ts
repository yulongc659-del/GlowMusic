import { beforeEach, vi } from 'vitest';

beforeEach(() => {
  // The default is a hard failure. An integration test can replace fetch with
  // a strict local route table. jsdom never loads external resources by default.
  vi.stubGlobal('fetch', (input: RequestInfo | URL) => {
    throw new Error('Unexpected network request in offline test: ' + String(input));
  });
});
