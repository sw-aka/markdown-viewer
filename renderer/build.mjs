// Bundles the renderer into the app's resources. Run `npm run build` after
// changing anything under src/ and commit the output (the Xcode build does
// not run Node).
import { build } from 'esbuild';
import { cpSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = dirname(fileURLToPath(import.meta.url));
const out = join(root, '..', 'MarkdownViewer', 'Resources', 'Renderer');
const mod = (p) => join(root, 'node_modules', p);

rmSync(out, { recursive: true, force: true });
mkdirSync(join(out, 'vendor', 'mathjax'), { recursive: true });

// Bundles one entry point and returns the paths of everything in it.
async function bundle(entry, outfile, globalName) {
  const { metafile } = await build({
    entryPoints: [join(root, 'src', entry)],
    bundle: true,
    minify: true,
    format: 'iife',
    globalName,
    target: 'safari18',
    outfile: join(out, outfile),
    legalComments: 'none',
    logLevel: 'warning',
    metafile: true,
  });
  return Object.keys(metafile.inputs);
}
const inputs = [
  ...await bundle('main.js', 'renderer.js'),
  // Loaded by main.js when a document has a map or a 3D model.
  ...await bundle('enrich/map.js', 'vendor/map.js', 'mdvMap'),
  ...await bundle('enrich/stl.js', 'vendor/stl.js', 'mdvSTL'),
];

const read = (p) => readFileSync(p, 'utf8');
const css = [
  '/* github-markdown-css (MIT) */',
  read(mod('github-markdown-css/github-markdown.css')),
  '/* highlight.js GitHub themes (BSD-3-Clause) */',
  `@media (prefers-color-scheme: light) {\n${read(mod('highlight.js/styles/github.css'))}\n}`,
  `@media (prefers-color-scheme: dark) {\n${read(mod('highlight.js/styles/github-dark.css'))}\n}`,
  '/* Leaflet (BSD-2-Clause) */',
  read(mod('leaflet/dist/leaflet.css')),
  read(join(root, 'src', 'app.css')),
].join('\n');
writeFileSync(join(out, 'renderer.css'), css);

cpSync(join(root, 'src', 'index.html'), join(out, 'index.html'));
cpSync(mod('mermaid/dist/mermaid.min.js'), join(out, 'vendor', 'mermaid.min.js'));
cpSync(mod('mathjax/es5/tex-svg-full.js'), join(out, 'vendor', 'mathjax', 'tex-svg-full.js'));

// The licenses of everything the app contains, for LICENSE's neighbour in the
// app bundle. Mermaid is prebuilt; its source map names the packages inside it.
const packageName = (path) => path.match(/.*node_modules\/((?:@[^/]+\/)?[^/]+)/)?.[1];
const mermaidMap = JSON.parse(read(mod('mermaid/dist/mermaid.min.js.map')));
// It has its own versions of them, which can differ from the installed ones.
const installed = (name) => JSON.parse(read(mod(join(name, 'package.json')))).version;
// MathJax is prebuilt without a source map. Check these when it changes.
if (installed('mathjax') !== '3.2.2') throw new Error('Update the list of components inside MathJax.');
const outsideNpm = [
  'speech-rule-engine@4.0.6', 'mj-context-menu@0.6.1', 'mhchemparser@4.1.1', 'octicons@19.44.0',
  `Sparkle@${read(join(root, '..', 'scripts', 'bootstrap-sparkle.sh')).match(/^version=(.+)$/m)[1]}`,
];
const nested = inputs.filter((path) => path.split('node_modules/').length > 2);
if (nested.length) throw new Error(`Name the version of these nested packages: ${nested.join(', ')}`);
const bundled = new Set([
  ...[...new Set(inputs.map(packageName).filter(Boolean)),
    'github-markdown-css', 'mermaid', '@mermaid-js/parser', 'mathjax'].map((name) => `${name}@${installed(name)}`),
  // Its parser is prebuilt as well, and names its packages in comments.
  ...[...mermaidMap.sources, ...mermaidMap.sourcesContent.map((text) => text ?? '')].flatMap((text) => (
    [...text.matchAll(/\.pnpm\/((?:@[^+/\s]+\+)?[^@/\s]+)@(\d[^_(/\s]*)/g)].map(([, name, version]) => `${name.replace('+', '/')}@${version}`))),
  ...outsideNpm,
]);
// License texts of code that is not installed as an npm package of its own,
// or not in that version.
const extra = new Map(readdirSync(join(root, 'licenses')).map((file) => [
  file.replace(/\.txt$/, '').replace('+', '/'), read(join(root, 'licenses', file)),
]));
const byText = new Map();
const addNotice = (id, text) => {
  const key = text.replace(/\r\n/g, '\n').replace(/[ \t]+$/gm, '').trim();
  byText.set(key, [...(byText.get(key) ?? []), id.replace(/(.)@/, '$1 ')]);
};
for (const id of bundled) {
  if (extra.has(id)) continue;
  const [, name, version] = id.match(/^(.+)@(.+)$/);
  const files = existsSync(mod(name)) && installed(name) === version
    ? readdirSync(mod(name)).filter((f) => /^(licen[cs]e|notice)(-mit)?(\.(txt|md))?$/i.test(f)).sort() : [];
  if (!files.length) throw new Error(`No license text for ${id}: add renderer/licenses/${id.replace('/', '+')}.txt`);
  addNotice(id, files.map((f) => read(mod(join(name, f))).trim()).join('\n\n'));
}
for (const [id, text] of extra) {
  if (!bundled.has(id)) throw new Error(`Outdated: renderer/licenses/${id.replace('/', '+')}.txt`);
  addNotice(id, text);
}
const notices = [...byText].map(([text, names]) => [names.sort(), text]).sort(([a], [b]) => (a[0].toLowerCase() < b[0].toLowerCase() ? -1 : 1));
writeFileSync(join(root, '..', 'THIRD-PARTY-NOTICES.txt'), [
  'Markdown Viewer contains the third-party software listed below. Each component',
  'keeps its own license. This file is generated by renderer/build.mjs.',
  '',
  'The source code of the JavaScript components is available from',
  'https://www.npmjs.com under the names and versions given here. That includes',
  'elkjs (Eclipse Public License 2.0), which is part of Mermaid and is also at',
  'https://github.com/kieler/elkjs. Sparkle is at https://github.com/sparkle-project/Sparkle.',
  ...notices.flatMap(([names, text]) => ['', '='.repeat(78), names.join('\n'), '='.repeat(78), '', text]),
  '',
].join('\n'));

console.log(`Renderer written to ${out}`);
