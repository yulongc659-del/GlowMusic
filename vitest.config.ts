import { defineConfig } from 'vitest/config';
import react from '@vitejs/plugin-react';

export default defineConfig({
  plugins: [react()],
  test: {
    include: ['tests/{unit,known-bugs}/**/*.test.{ts,tsx,mjs}'],
    setupFiles: ['./tests/support/offline.ts'],
    restoreMocks: true,
    unstubGlobals: true,
  },
});
