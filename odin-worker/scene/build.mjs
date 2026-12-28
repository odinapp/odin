// Bundles scene.js, three.js and the app's stickers into ../public/scene.js. Run "npm run build:scene" after a change
// here or in lib/design/sticker_art.dart, and commit the result: deploying does not build it.
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { build } from 'esbuild';

const here = (path) => fileURLToPath(new URL(path, import.meta.url));
const USED = ['lock', 'photo', 'film', 'doc', 'heart', 'camera', 'folder', 'star'];

const dart = readFileSync(here('../../lib/design/sticker_art.dart'), 'utf8');
const stickers = {};
for (const [, name, silhouette, art] of dart.matchAll(/^  (\w+)\(\n\s+'([^']+)',\n\s+'([^']+)',\n\s+\)/gm)) {
  if (USED.includes(name)) stickers[name] = { silhouette, art };
}
const missing = USED.filter((name) => !stickers[name]);
if (missing.length) throw new Error(`sticker_art.dart changed shape: no ${missing.join(', ')}`);

await build({
  entryPoints: [here('scene.js')],
  outfile: here('../public/scene.js'),
  define: { STICKERS: JSON.stringify(stickers) },
  bundle: true,
  minify: true,
  format: 'esm',
  target: 'es2022',
  legalComments: 'eof',
});
