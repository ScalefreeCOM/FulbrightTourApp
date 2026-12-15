// Builds dist/: Code.js (server), index.html (page with inlined script and styles), appsscript.json.
import { build } from 'esbuild';
import { copyFileSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';

mkdirSync('dist', { recursive: true });

await build({
  entryPoints: ['src/server/main.ts'],
  outfile: 'dist/Code.js',
  bundle: true,
  format: 'iife',
  target: 'es2020',
  platform: 'neutral',
  legalComments: 'none',
  logLevel: 'info',
  footer: { js: [
    ['doGet', 'e'], ['callApi', 'name, argsJson'], ['installFirstAdmin', ''],
    ['scanInboxTrigger', ''], ['installInboxTrigger', 'programId'], ['removeInboxTrigger', ''],
  ].map(([fn, args]) => `function ${fn}(${args}) { return globalThis.__app.${fn}(${args}); }`).join('\n') },
});

const client = await build({
  entryPoints: ['src/ui/main.ts'],
  bundle: true,
  write: false,
  format: 'iife',
  target: 'es2020',
  platform: 'browser',
  minify: true,
  legalComments: 'none',
  logLevel: 'info',
});
const js = client.outputFiles[0].text.replace(/<\/script/gi, '<\\/script');
const css = readFileSync('src/ui/styles.css', 'utf8');
const html = readFileSync('src/ui/index.html', 'utf8').replace('/*CSS*/', () => css).replace('/*JS*/', () => js);
writeFileSync('dist/index.html', html);

copyFileSync('appsscript.json', 'dist/appsscript.json');
console.log('Built dist/ (Code.js, index.html, appsscript.json)');
