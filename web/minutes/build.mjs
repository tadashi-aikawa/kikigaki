// 通常のSwiftビルドはNode不要。npm ci && npm run build で同梱資産を再生成する。
import { build } from 'esbuild';
import { cp, mkdir, readdir, readFile, writeFile } from 'node:fs/promises';
const out = '../../Sources/Kikigaki/MinutesAssets';
await mkdir(out, { recursive: true });
await build({ entryPoints: ['preview.js'], outfile: `${out}/preview.js`, bundle: true,
  minify: true, format: 'iife', target: 'safari18', legalComments: 'linked' });
// SVGの図のiframeの中で動く。本体とは別のファイルにして、iframeへ本体のコードを読ませない。
await build({ entryPoints: ['canvas.js'], outfile: `${out}/canvas.js`, bundle: true,
  minify: true, format: 'iife', target: 'safari18', legalComments: 'none' });
for (const file of ['preview.css', 'index.html']) await cp(file, `${out}/${file}`);
await cp('node_modules/katex/dist/katex.min.css', `${out}/katex.min.css`);
await cp('node_modules/katex/dist/fonts', `${out}/fonts`, { recursive: true });
const notices = [];
async function licenses(dir) {
  for (const entry of await readdir(dir, { withFileTypes: true })) {
    if (!entry.isDirectory() || entry.name.startsWith('.')) continue;
    const root = `${dir}/${entry.name}`;
    if (entry.name.startsWith('@')) { await licenses(root); continue; }
    for (const file of await readdir(root)) {
      if (/^(licen[sc]e|copying|notice)(\.|$)/i.test(file))
        notices.push(`\n--- ${root}/${file} ---\n${await readFile(`${root}/${file}`, 'utf8')}`);
    }
    try { await licenses(`${root}/node_modules`); } catch (e) { if (e.code !== 'ENOENT') throw e; }
  }
}
await licenses('node_modules');
// 依存の配布物へ埋め込まれ、node_modulesに自前のLICENSEを持たないコードの許諾文。
// DOMPurifyはregenerator-runtime (Babelヘルパー) を内包し、注記はURLだけなので本文をここに置く。
for (const [name, file] of [['babel-helpers (regenerator-runtime in dompurify)', 'licenses/babel-helpers-LICENSE']])
  notices.push(`\n--- ${name}: ${file} ---\n${await readFile(file, 'utf8')}`);
await writeFile(`${out}/THIRD-PARTY-NOTICES.txt`, notices.join('\n'));
