// usage: node web/build.mjs [data-dir] [--plugin dir]... [--serve], after `zig build wasm`, writes zig-out/web
// data-dir (or $NIFTIVIEW_DATA): templates/ and atlases/ (*.nii.gz), else the page uses the public
// repository's. The page fetches its wasm, so not file://: --serve serves it on localhost:8000.
// A plugin dir is copied next to the page (its own index.html, a standalone page, is left out) and its
// plugin.html (script tags; they call window.niftiview.registerTool) goes at the end of the body
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
const here = new URL('.', import.meta.url);
const out = new URL('../zig-out/web/', here).pathname;
fs.rmSync(out, { recursive: true, force: true });
fs.mkdirSync(out, { recursive: true });
fs.copyFileSync(new URL('../zig-out/bin/niftiview.wasm', here), path.join(out, 'niftiview.wasm'));
const icon = fs.readFileSync(new URL('../src/native/icon.png', here));
const args = process.argv.slice(2);
const plugins = args.flatMap((a, i) => (args[i - 1] === '--plugin' ? [path.resolve(a)] : []));
// the viewer module goes into the page's script (one file, no 'self' scripts in the CSP)
const viewer = fs.readFileSync(new URL('viewer.mjs', here), 'utf8').replace(/^export /m, '');
let html = fs.readFileSync(new URL('index.template.html', here), 'utf8')
  .replace('__ICON_BASE64__', () => icon.toString('base64'))
  .replace(/^\/\*__VIEWER__.*\*\/$/m, () => viewer);
fs.mkdirSync(path.join(out, 'data'));
fs.writeFileSync(path.join(out, 'data', 'index.txt'), ''); // no data: an empty index, no 404
for (const dir of plugins) {
  for (const f of fs.readdirSync(dir)) {
    if (f === 'index.html' || f === 'plugin.html' || f.startsWith('.')) continue;
    if (fs.existsSync(path.join(out, f))) throw new Error(`plugin ${dir}: ${f} is the viewer's own`);
    fs.cpSync(path.join(dir, f), path.join(out, f), { recursive: true });
  }
  const tags = fs.readFileSync(path.join(dir, 'plugin.html'), 'utf8');
  html = html.replace('</body>', () => tags + '</body>');
}
if (plugins.length) html = html.replace("script-src 'unsafe-inline'", "script-src 'self' 'unsafe-inline'");
fs.writeFileSync(path.join(out, 'index.html'), html);
let report = plugins.length ? `, plugins: ${plugins.map((p) => path.basename(p)).join(' ')}` : '';
const data = args.find((a, i) => a !== '--serve' && a !== '--plugin' && args[i - 1] !== '--plugin') ||
  process.env.NIFTIVIEW_DATA;
if (data) {
  const index = [];
  for (const kind of ['templates', 'atlases']) {
    const src = path.join(data, kind);
    if (!fs.existsSync(src)) continue;
    fs.mkdirSync(path.join(out, 'data', kind), { recursive: true });
    for (const f of fs.readdirSync(src).sort()) {
      if (!f.endsWith('.nii.gz')) continue;
      fs.copyFileSync(path.join(src, f), path.join(out, 'data', kind, f));
      index.push(`${kind}/${f}`);
    }
  }
  fs.writeFileSync(path.join(out, 'data', 'index.txt'), index.join('\n') + '\n');
  report += `, data/: ${index.length} files`;
}
const kib = (n) => `${(n / 1024).toFixed(0)} KiB`;
const wasmSize = fs.statSync(path.join(out, 'niftiview.wasm')).size;
console.log(`zig-out/web: index.html ${kib(html.length)}, niftiview.wasm ${kib(wasmSize)}${report}`);
if (args.includes('--serve')) {
  const types = {
    '.html': 'text/html', '.wasm': 'application/wasm', '.txt': 'text/plain', '.gz': 'application/gzip',
    '.js': 'text/javascript', '.mjs': 'text/javascript', '.json': 'application/json',
  };
  http.createServer((req, res) => {
    const rel = decodeURIComponent(new URL(req.url, 'http://x').pathname).replace(/\/$/, '/index.html');
    const f = path.join(out, rel);
    if (!f.startsWith(out) || !fs.existsSync(f) || !fs.statSync(f).isFile()) {
      return res.writeHead(404).end();
    }
    res.writeHead(200, { 'Content-Type': types[path.extname(f)] || 'application/octet-stream' });
    fs.createReadStream(f).pipe(res);
  }).listen(8000, () => console.log('serving on http://localhost:8000/'));
}
