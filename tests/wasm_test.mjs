// usage: node tests/wasm_test.mjs app <nifti dir> | dicom <dicom dir>...
// after `zig build wasm && zig build probe -Doptimize=ReleaseFast`; one process per run (DICOM
// folders run out of 32-bit address space). The viewer's frames (one plane 1:1, crosshair and text
// off) must equal `niftiview-probe --rgba` byte for byte; planes with aspect != 1 only have to draw
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';

const root = new URL('../zig-out/bin/', import.meta.url);
const wasm = fs.readFileSync(new URL('niftiview.wasm', root));
const { instance } = await WebAssembly.instantiate(wasm, {});
const x = instance.exports;
const probe = new URL('niftiview-probe', root).pathname;
const PLANES = ['axial', 'coronal', 'sagittal'], PLANE_KEY = ['a', 'c', 's'];
const tmpdir = fs.mkdtempSync(path.join(os.tmpdir(), 'niftiview_wasm_test'));
process.on('exit', () => fs.rmSync(tmpdir, { recursive: true, force: true }));
const tmp = path.join(tmpdir, 'out.rgba');

let n = 0, fails = 0;
const check = (ok, what) => { n++; if (!ok) { fails++; console.log('FAIL', what); } return ok; };
const done = (extra) => {
  console.log(`${n - fails}/${n} checks passed${extra ? ', ' + extra : ''}`);
  process.exit(fails ? 1 : 0);
};
// the caller frees the pointer, or hands it to wasm
const put = (bytes) => {
  const p = x.malloc(bytes.length || 1) >>> 0;
  new Uint8Array(x.memory.buffer, p, bytes.length).set(bytes);
  return p;
};
const key = (h, name, shift = false) => {
  const b = Buffer.from(name), p = put(b);
  x.nv_app_key(h, p, b.length, shift ? 1 : 0);
  x.free(p);
};
const cstr = (p) => {
  const m = new Uint8Array(x.memory.buffer, p);
  return Buffer.from(m.subarray(0, m.indexOf(0))).toString();
};

function info(h) {
  const ip = x.malloc(64); x.nv_info(h, ip);
  // copied: memory growth detaches views
  const dv = new DataView(x.memory.buffer.slice(ip, ip + 64)); x.free(ip);
  const u32 = (o) => dv.getUint32(o, true);
  const planes = [0, 1, 2].map((pl) => ({ w: u32(8 + pl * 16), h: u32(12 + pl * 16),
    slices: u32(16 + pl * 16), aspect: dv.getFloat32(20 + pl * 16, true) }));
  return { frames: u32(0), planes };
}

// the frame (copied), or null when the draw fails or the plane's pixels are not square
function drawPlane(h, pl, what) {
  const { w, h: ht, aspect } = info(h).planes[pl];
  key(h, PLANE_KEY[pl]); x.nv_app_event(h, 0, w, ht);
  const fp = x.nv_app_draw(h) >>> 0;
  if (!check(fp !== 0, `${what} ${PLANES[pl]}: draw`) || Math.abs(aspect - 1) > 1e-6) return null;
  return { w, h: ht, px: Buffer.from(new Uint8Array(x.memory.buffer, fp, w * ht * 4)) };
}

function equalsCli(frame, args, what) {
  execFileSync(probe, [...args, '--rgba', tmp], { stdio: 'ignore' });
  const ref = fs.readFileSync(tmp);
  const size = ref.readUInt32LE(0) === frame.w && ref.readUInt32LE(4) === frame.h;
  return check(size && frame.px.equals(ref.subarray(8)), `${what}: pixels differ`);
}

function appTest(dir) {
  const files = fs.readdirSync(dir).filter((f) => /\.nii(\.gz|\.zst)?$/.test(f)).sort();
  let compared = 0;

  // the CLI at the viewer's voxel (the volume's centre; the CLI's default is the world origin)
  function compare(h, file, pl, what, extra) {
    const { planes } = info(h), centre = [2, 1, 0].map((q) => planes[q].slices >> 1);
    const frame = drawPlane(h, pl, `${file} ${what}`);
    if (!frame) return;
    const origin = ['--coord-sys', 'voxel', '--origin', ...centre.map(String)];
    equalsCli(frame, [file, '--layout', PLANES[pl], ...origin, ...extra], `${file} ${what} ${PLANES[pl]}`);
    compared++;
  }

  for (const f of files) {
    const file = `${dir}/${f}`, bytes = fs.readFileSync(file);
    // on success wasm owns the buffers given to nv_app_open and nv_app_overlay_add
    const h = x.nv_app_start(64, 64), p = put(bytes), code = x.nv_app_open(h, p, bytes.length);
    if (!check(h && code === 0, `${f}: open (error ${code})`)) { x.free(p); x.nv_close(h); continue; }
    key(h, 'x'); key(h, 'h'); // crosshair and text off
    for (let pl = 0; pl < 3; pl++) compare(h, file, pl, 'gray', []);
    key(h, 'm'); // gray -> hilo
    const op = put(bytes), slot = x.nv_app_overlay_add(h, op, bytes.length);
    if (!check(slot === 0, `${f}: overlay slot ${slot}`) && slot < 0) x.free(op);
    const ov = ['--cmap', 'hilo', '--overlay', file];
    for (let pl = 0; pl < 3; pl++) compare(h, file, pl, 'hilo+overlay', ov);
    x.nv_app_overlay_remove(h, slot);
    key(h, 'e');
    // between the limits of the auto window: the CLI's default (the header range, else quantiles 0
    // 0.99, used as they are, not as the ranks of the window's ends, which differ where values tie)
    for (let pl = 0; pl < 3; pl++) compare(h, file, pl, 'equalized', ['--cmap', 'hilo', '--equal-hist']);
    x.nv_close(h);
  }
  // the exports around the drop popup (the popup itself: app_test.zig) and the page's event kinds
  {
    const fbytes = fs.readFileSync(`${dir}/${files[0]}`), W = 900, H = 600;
    const h = x.nv_app_start(W, H), fp = put(fbytes);
    if (!check(h && x.nv_app_open(h, fp, fbytes.length) === 0, 'viewer for the drop test')) x.free(fp);
    x.nv_app_event(h, 0, W, H);
    const request = () => {
      const ap = x.malloc(4), p = x.nv_app_request(h, ap) >>> 0;
      const arg = new Uint32Array(x.memory.buffer, ap, 1)[0];
      x.free(ap);
      return p ? `${cstr(p)} ${arg}` : null;
    };
    for (const [k, want] of [['Enter', 'drop_image 0'], ['Escape', 'drop_cancel 0']]) {
      x.nv_app_drop_pending(h, W / 2, H / 3);
      check(request() === null, 'the drop popup waits');
      key(h, k);
      check(request() === want, `${k} in the drop popup: ${want}`);
    }
    const lp = put(Buffer.from('l'));
    check(x.nv_app_key(h, lp, 1, 2) === 0, 'Ctrl+L is ignored: the browser\'s (no "Go to path" popup)');
    x.free(lp);
    const ev = (kind, a, b) => x.nv_app_event(h, kind, a, b) === 0;
    check(ev(6, 1, 0) && ev(6, 0, 0) && ev(7, W - 20, H / 2), 'peek and right-button events accepted');
    check(ev(8, 0, 0) && x.nv_app_repeat_ms(h) === -1, 'repeat event accepted; no button held: no repeat due');
    check(ev(9, W - 20, H / 2), 'double click event accepted');
    check(x.nv_app_event(h, 1000, 0, 0) === 6, 'unknown event kind refused');
    x.nv_close(h);
  }
  done(`${compared} panels compared`);
}

// every series of each folder (recursive): 3 planes, middle slice, last frame
function dicomTest(dirs) {
  let nseries = 0, compared = 0;
  const walk = (d) => fs.readdirSync(d, { withFileTypes: true })
    .flatMap((e) => e.isDirectory() ? walk(path.join(d, e.name)) : [path.join(d, e.name)]);

  for (const dir of dirs) {
    const bufs = walk(dir).sort().map((f) => fs.readFileSync(f));
    // the file buffers (to free, unless a viewer took them) and the series count
    const convert = () => {
      const ptrs = bufs.map((b) => { const p = put(b); x.nv_dicom_add(p, b.length); return p; });
      return { ptrs, k: x.nv_dicom_convert() };
    };
    const release = (ptrs) => { x.nv_dicom_release(); for (const p of ptrs) x.free(p); };
    const { ptrs, k } = convert();
    check(k > 0, `${dir}: convert returned ${k}`);
    for (let i = 0; i < k; i++) check(cstr(x.nv_dicom_name(i)).startsWith('#'), `${dir} series ${i}: name`);
    const h0 = x.nv_app_start(64, 64);
    check(x.nv_app_open_dicom(h0, k) === 6, `${dir}: series out of range refused`);
    x.nv_close(h0); release(ptrs);
    for (let i = 0; i < k; i++) {
      nseries++;
      // a viewer per series (like a page that opens it) takes the converted folder and the buffers
      const c = convert(), h = x.nv_app_start(64, 64), code = x.nv_app_open_dicom(h, i);
      if (!check(code === 0, `${dir} series ${i}: open (error ${code})`)) {
        release(c.ptrs); x.nv_close(h); continue;
      }
      const { frames, planes } = info(h), fr = frames - 1;
      key(h, 'x'); key(h, 'h');
      for (let j = 0; j < fr; j++) key(h, 'ArrowUp', true);
      for (let pl = 0; pl < 3; pl++) {
        const idx = planes[pl].slices >> 1, frame = drawPlane(h, pl, `${dir} series ${i}`);
        if (!frame) continue;
        const args = [dir, '--series', String(i), '--layout', PLANES[pl], '--slice', String(idx),
          '--frame', String(fr)];
        equalsCli(frame, args, `${dir} series ${i} ${PLANES[pl]} slice ${idx} frame ${fr}`);
        compared++;
      }
      x.nv_close(h); // releases the converted folder and the file buffers
    }
  }
  done(`${nseries} series, ${compared} panels compared`);
}

const [mode, ...rest] = process.argv.slice(2);
if (mode === 'app' && rest.length === 1) appTest(rest[0]);
else if (mode === 'dicom' && rest.length > 0) dicomTest(rest);
else { console.log('usage: node tests/wasm_test.mjs app <nifti dir> | dicom <dicom dir>...'); process.exit(2); }
