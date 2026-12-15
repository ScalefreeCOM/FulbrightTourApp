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
// Apps Script rewrites the HTML it serves and that broke the inlined code (a syntax error in the browser). So the page
// script travels as base64 text, which cannot be altered, and a tiny loader decodes and runs it.
const b64 = Buffer.from(client.outputFiles[0].text, 'utf8').toString('base64');
const js = `(function(){var b="${b64}";var t=new TextDecoder().decode(Uint8Array.from(atob(b),function(c){return c.charCodeAt(0)}));var s=document.createElement("script");s.text=t;document.body.appendChild(s);})();`;
const css = readFileSync('src/ui/styles.css', 'utf8');
const html = readFileSync('src/ui/index.html', 'utf8').replace('/*CSS*/', () => css).replace('/*JS*/', () => js);
writeFileSync('dist/index.html', html);

copyFileSync('appsscript.json', 'dist/appsscript.json');
console.log('Built dist/ (Code.js, index.html, appsscript.json)');
