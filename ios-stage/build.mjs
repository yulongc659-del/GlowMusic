import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { build } from 'vite';

const root = fileURLToPath(new URL('../', import.meta.url));
const template = await readFile(new URL('stage-ios.html', import.meta.url), 'utf8');
const result = await build({
  root,
  configFile: false,
  publicDir: false,
  build: {
    write: false,
    target: 'es2022',
    rollupOptions: {
      input: fileURLToPath(new URL('../src/ios-stage/index.ts', import.meta.url)),
      output: { format: 'iife', inlineDynamicImports: true },
    },
  },
});

const bundle = Array.isArray(result) ? result[0] : result;
const [script] = bundle?.output ?? [];
if (bundle?.output.length !== 1 || script?.type !== 'chunk' ||
    (Array.isArray(result) && result.length !== 1) || !template.includes('<!-- stage-script -->')) {
  throw new Error('Expected an HTML template and one self-contained JavaScript bundle.');
}

// A classic inline script also works when WebKit opens this single file from the app bundle.
const code = script.code.replace(/<\/script/gi, (match) => '<\\/' + match.slice(2));
const outDir = new URL('dist/', import.meta.url);
await mkdir(outDir, { recursive: true });
await writeFile(new URL('stage-ios.html', outDir), template.replace('<!-- stage-script -->', () => `<script>${code}</script>`));
