# usage: python tests/viewer_test.py <test> <args...> (each test's arguments are in its comment)
# The platform layer of real builds, the page (zig-out/web in headless Chromium) and the X11 viewer
# (xvfb + XTest): input reaching the viewer, repaints reaching the screen, the page's origin
import os
import sys
import gzip
import time
import ctypes
import shutil
import struct
import hashlib
import pathlib
import tempfile
import functools
import threading
import subprocess
import http.server
import ctypes.util

root = pathlib.Path(__file__).resolve().parents[1]


# (kind, x, y, w, h, label) per line of a sidebar dump (`App.dumpMenu`), divided by `scale`
def parse_dump(text, scale=1):
    out = []
    for line in text.splitlines():
        k, x, y, w, h, label = line.split('\t', 5)
        out.append((k, int(x) / scale, int(y) / scale, int(w) / scale, int(h) / scale, label))
    return out


def _centre(c): return c[1] + c[3] / 2, c[2] + c[4] / 2


def find_ctl(cs, label, kind=None, nth=0):
    found = [c for c in cs if c[5] == label and c[0] != 'text' and kind in (None, c[0])]
    assert len(found) > nth, f"no {kind or 'control'} {label!r} in the sidebar: {cs}"
    return _centre(found[nth])


def find_on_row(cs, row, kind, label=None, nth=0):
    y = next((c[2] for c in cs if c[0] == 'text' and c[5] == row), None)
    assert y is not None, f'no row {row!r} in the sidebar: {cs}'
    found = [c for c in cs if c[2] == y and c[0] == kind and label in (None, c[5])]
    assert len(found) > nth, f"no {kind} {label or ''} on row {row!r}: {cs}"
    return _centre(found[nth])


def serve():
    class Quiet(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *a, **k): pass
    handler = functools.partial(Quiet, directory=str(root / 'zig-out' / 'web'))
    srv = http.server.ThreadingHTTPServer(('127.0.0.1', 0), handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, f'http://127.0.0.1:{srv.server_address[1]}/'


# `publicData` in web/index.template.html
PUBLIC_DATA = 'https://raw.githubusercontent.com/codingfisch/niftiview/v2.0.0/bindings/python/niftiview/data/niftis/'


# the sidebar starts closed; the tests find their controls in it
OPEN_SIDEBAR = "localStorage.setItem('niftiview-config', '{\"sidebar\": true}')"


class Viewer:
    def __init__(self, pw, width, height):
        self.srv, self.url = serve()
        self.pg = pw.chromium.launch().new_page(viewport={'width': width, 'height': height}, has_touch=True)
        self.reqs, self.errs = [], []
        self.pg.on('request', lambda r: self.reqs.append(r.url))
        self.pg.on('pageerror', lambda e: self.errs.append(str(e)))
        self.pg.on('console', lambda m: self.errs.append(m.text) if m.type == 'error' else None)
        self.dialogs = []   # the page's alerts (dismissed), e.g. why a file did not open
        self.pg.on('dialog', lambda d: (self.dialogs.append(d.message), d.dismiss()))
        self.pg.add_init_script(OPEN_SIDEBAR)
        self.pg.goto(self.url)

    # not `wait_for_function`: it evaluates a string in the page, which the page's CSP forbids
    def started(self, seconds=60):
        for _ in range(seconds * 5):
            if self.pg.evaluate("() => document.getElementById('cv').style.display === 'block'"):
                break
            self.pg.wait_for_timeout(200)
        else:
            raise AssertionError(
                'viewer did not start: ' +
                self.pg.evaluate("() => document.getElementById('hint').textContent"))
        self.pg.wait_for_timeout(300)

    def snap(self):   # the canvas is WebGL: hash what is on screen
        return hashlib.md5(self.pg.screenshot()).hexdigest()

    def change(self, what, act, seconds=5):
        before = self.snap(); act()
        for _ in range(seconds * 10):
            self.pg.wait_for_timeout(100)
            if self.snap() != before: return
        raise AssertionError(what + ' did not repaint')

    def assert_clean(self, *allowed):
        assert not self.errs, self.errs
        assert all(
            r.startswith((self.url, 'data:', 'blob:', *allowed)) for r in self.reqs), self.reqs

JS = """() => {
  const lp = X.malloc(4), p = X.nv_app_menu_dump(h, lp) >>> 0;
  const n = new Uint32Array(X.memory.buffer, lp, 1)[0]; X.free(lp);
  if (!p) return null;
  const t = new TextDecoder().decode(new Uint8Array(X.memory.buffer, p, n)); X.free(p);
  return [t, devicePixelRatio];
}"""


def controls(pg):
    got = pg.evaluate(JS)
    assert got, 'no sidebar dump (viewer not started?)'
    return parse_dump(*got)


def ctl(pg, label, kind=None, nth=0): return find_ctl(controls(pg), label, kind, nth)


def on_row(pg, row, kind, label=None, nth=0):
    return find_on_row(controls(pg), row, kind, label, nth)


# browser-app <nifti file> [screenshot.png], zig-out/web built without data/ (node web/build.mjs):
# it starts from the public repository's ch2
def cmd_browser_app(argv):
    from playwright.sync_api import sync_playwright
    with sync_playwright() as pw:
        v = Viewer(pw, 900, 600); pg = v.pg; change = v.change
        pg.set_input_files('#file', argv[1]); v.started()
        if len(argv) > 2: pg.screenshot(path=argv[2])
        change('letter key', lambda: pg.keyboard.press('h'))
        change('letter key back', lambda: pg.keyboard.press('h'))
        change('click', lambda: pg.mouse.click(300, 200))
        change('wheel', lambda: (pg.mouse.move(450, 250), pg.mouse.wheel(0, 100)))
        touch = pg.context.new_cdp_session(pg)   # real touches: Chromium makes the pointer events

        def fingers(kind, *pts):
            touch.send('Input.dispatchTouchEvent', {
                'type': kind, 'touchPoints': [{'x': x, 'y': y, 'id': i} for i, (x, y) in enumerate(pts)]})

        def swipe(x, ys):   # two fingers 40 px apart, dragged through `ys`
            fingers('touchStart', (x, ys[0]), (x + 40, ys[0]))
            for y in ys[1:]: fingers('touchMove', (x, y), (x + 40, y))
            fingers('touchEnd')
        change('touch tap', lambda: (fingers('touchStart', (350, 250)), fingers('touchEnd')))
        change('two-finger drag (slices)', lambda: swipe(450, [300, 260, 220, 180]))
        change('touch hold and drag (window)', lambda: (
            fingers('touchStart', (450, 250)), pg.wait_for_timeout(600),
            fingers('touchMove', (450, 200)), fingers('touchMove', (500, 150)), fingers('touchEnd')))
        change('sidebar button (CSS pixels)',
               lambda: pg.mouse.click(*on_row(pg, 'Colormap', 'arrow', '>')))
        change('overlay file input', lambda: pg.set_input_files('#ovfile', argv[1]))
        change('peek (space held)', lambda: pg.keyboard.down(' '))
        change('peek released', lambda: pg.keyboard.up(' '))
        change('named key', lambda: pg.keyboard.press('ArrowUp'))
        change('Shift + named key', lambda: pg.keyboard.press('Shift+ArrowRight'))
        change('Shift + Enter', lambda: pg.keyboard.press('Shift+Enter'))
        change('Shift + letter', lambda: pg.keyboard.press('Shift+O'))   # removes the overlay
        change('image tab', lambda: pg.mouse.click(*ctl(pg, 'Image', 'header')))
        change(
            'text input in a field', lambda:
            (pg.mouse.click(*on_row(pg, 'Value range', 'button')), pg.keyboard.press('Backspace'),
             pg.keyboard.type('9'), pg.keyboard.press('Enter')))
        change('main tab', lambda: pg.mouse.click(*ctl(pg, 'Main', 'header')))
        change(
            'slider drag', lambda:
            (lambda x, y:
             (pg.mouse.move(x, y), pg.mouse.down(), pg.mouse.move(x, y - 50), pg.mouse.up()))
            (*ctl(pg, 'x', 'slider')))
        change('two files side by side', lambda:
               (pg.set_input_files('#file', [argv[1], argv[1]]), pg.wait_for_timeout(500)))
        v.assert_clean(PUBLIC_DATA)
        print('browser app test ok')


# browser-dicom <dicom folder> [screenshot.png], zig-out/web built without data/
def cmd_browser_dicom(argv):
    from playwright.sync_api import sync_playwright
    with sync_playwright() as pw:
        v = Viewer(pw, 1000, 640); pg = v.pg
        pg.set_input_files('#file',
                           sorted(str(f) for f in pathlib.Path(argv[1]).rglob('*') if f.is_file()))
        v.started()
        # the first frame may be the start's ch2 (fetched while the folder converts)
        for _ in range(100):
            if any(c[0] == 'text' and c[5] == 'DICOM series' for c in controls(pg)): break
            pg.wait_for_timeout(100)
        else:
            raise AssertionError(
                f'the DICOM folder did not open (alerts: {v.dialogs}): {controls(pg)}')
        pg.wait_for_timeout(300)
        if len(argv) > 2: pg.screenshot(path=argv[2])
        v.change('series click', lambda: pg.mouse.click(*on_row(pg, 'DICOM series', 'arrow', '>')))
        v.assert_clean(PUBLIC_DATA)
        print('browser app dicom test ok')


# browser-data, zig-out/web built with data (node web/build.mjs <dir with templates/ and atlases/>)
def cmd_browser_data(argv):
    from playwright.sync_api import sync_playwright
    with sync_playwright() as pw:
        v = Viewer(pw, 900, 600); pg = v.pg; reqs = v.reqs
        v.started()
        assert any(r.endswith('data/templates/ch2.nii.gz') for r in reqs), reqs
        lib = pg.evaluate('library')
        assert lib['templates'][0] == 'ch2' and len(lib['atlases']) > 0, lib
        t = lib['templates'].index('mni152') if 'mni152' in lib['templates'] else 1
        v.change('template', lambda: pg.evaluate(f'openTemplate({t})'), 10)
        assert any(r.endswith(f"data/templates/{lib['templates'][t]}.nii.gz") for r in reqs)
        v.change('atlas', lambda: pg.evaluate('addAtlas(0)'), 10)
        assert any(r.endswith(f"data/atlases/{lib['atlases'][0]}.nii.gz") for r in reqs)
        v.assert_clean()
        print('browser data test ok')


# browser-pair <little-endian NIfTI-1 file>: split into x.hdr + x.img (and an Analyze copy), pairs
# must open like the .nii (web/index.template.html `pairUp`, wasm `nv_set_hdr`)
def cmd_browser_pair(argv):
    from playwright.sync_api import sync_playwright

    src = pathlib.Path(argv[1])
    raw = src.read_bytes()
    if raw[:2] == b'\x1f\x8b': raw = gzip.decompress(raw)
    assert struct.unpack_from('<i', raw, 0)[0] == 348, 'needs a little-endian NIfTI-1 file'
    vox = int(struct.unpack_from('<f', raw, 108)[0])
    tmp = pathlib.Path(tempfile.mkdtemp())
    (tmp / 'a.nii').write_bytes(raw)
    for name, magic in (('a', b'ni1\0'), ('b', b'ni1\0'), ('z', b'\0\0\0\0')):   # z: Analyze 7.5
        hdr = bytearray(raw[:348]); struct.pack_into('<f', hdr, 108, 0.0); hdr[344:348] = magic
        (tmp / f'{name}.hdr').write_bytes(hdr); (tmp / f'{name}.img').write_bytes(raw[vox:])
    f = lambda *names: [str(tmp / n) for n in names]
    cells = lambda pg: pg.evaluate('() => X.nv_app_cells(h)')
    W, H = 900, 600
    try:
        with sync_playwright() as pw:
            v = Viewer(pw, W, H); pg = v.pg
            image = lambda: pg.screenshot(clip={'x': 0, 'y': 0, 'width': W, 'height': H - 60})
            pg.set_input_files('#file', f('a.nii')); v.started(); nii = image()
            pg.set_input_files('#file', f('a.hdr', 'a.img')); v.started()
            assert cells(
                pg) == 1, f'pair: {cells(pg)} cells, the .hdr must not be an image of its own'
            assert image() == nii, 'pair looks different from the .nii'
            pg.set_input_files('#file', f('a.img', 'a.hdr')); v.started()   # either order
            assert image() == nii and cells(pg) == 1, 'pair picked .img first'
            v.change('pair as overlay', lambda: pg.set_input_files('#ovfile', f('b.hdr', 'b.img')))
            v.change(
                'two pairs side by side', lambda: (pg.set_input_files(
                    '#file', f('a.hdr', 'a.img', 'b.hdr', 'b.img')), pg.wait_for_timeout(500)))
            assert cells(pg) == 2, f'two pairs: {cells(pg)} cells'
            v.change('Analyze image', lambda: pg.set_input_files('#file', f('z.img', 'z.hdr')))
            assert cells(pg) == 1
            alerts = []   # once an image shows, a failed open keeps it and alerts
            pg.on('dialog', lambda d: alerts.append(d.message))   # Viewer dismisses it
            pg.set_input_files('#file', f('a.hdr')); pg.wait_for_timeout(500)
            assert any('not a NIfTI or DICOM file' in m for m in alerts), f'.hdr alone: {alerts!r}'
            assert cells(pg) == 1, 'the image shown before stays'
            v.assert_clean(PUBLIC_DATA)
        print('browser pair test ok')
    finally:
        shutil.rmtree(tmp)


# xvfb-run -a -s "-screen 0 1100x800x24" python tests/viewer_test.py gui <nifti> [dicom dir] [png]
# needs ImageMagick's import and a ReleaseFast build (some Debug repaints take longer than the 3 s
# waited). No window manager: the window sits at (0, 0), 1000x700
def cmd_gui(argv):
    from PIL import Image

    x11 = ctypes.CDLL(ctypes.util.find_library('X11'))
    xtst = ctypes.CDLL(ctypes.util.find_library('Xtst'))
    x11.XOpenDisplay.restype = ctypes.c_void_p
    x11.XKeysymToKeycode.restype = ctypes.c_ubyte
    x11.XStringToKeysym.restype = ctypes.c_ulong
    for f in (x11.XKeysymToKeycode, xtst.XTestFakeKeyEvent): f.argtypes = None
    dpy = ctypes.c_void_p(x11.XOpenDisplay(None))
    TMP = pathlib.Path(tempfile.mkdtemp(prefix='niftiview_gui_test'))
    SCREEN, MENU, CONFIG = TMP / 'screen.png', TMP / 'menu.tsv', TMP / 'config.json'

    def sync(): x11.XSync(dpy, 0); time.sleep(0.05)   # `change` polls for the repaint itself
    OX, OY = map(int, os.environ.get('NV_OFFSET', '0,0').split(','))
    def move(x, y): xtst.XTestFakeMotionEvent(dpy, 0, x + OX, y + OY, 0); sync()

    def click(x, y):
        move(x, y)
        xtst.XTestFakeButtonEvent(dpy, 1, 1, 0)
        sync()
        xtst.XTestFakeButtonEvent(dpy, 1, 0, 0)
        sync()

    def wheel(x, y, down=True):
        move(x, y)
        b = 5 if down else 4
        xtst.XTestFakeButtonEvent(dpy, b, 1, 0)
        xtst.XTestFakeButtonEvent(dpy, b, 0, 0)
        sync()
    def key(name, shift=False):
        kc = x11.XKeysymToKeycode(dpy, ctypes.c_ulong(x11.XStringToKeysym(name.encode())))
        sh = x11.XKeysymToKeycode(dpy, ctypes.c_ulong(x11.XStringToKeysym(b'Shift_L')))
        if shift: xtst.XTestFakeKeyEvent(dpy, sh, 1, 0)
        xtst.XTestFakeKeyEvent(dpy, kc, 1, 0); xtst.XTestFakeKeyEvent(dpy, kc, 0, 0)
        if shift: xtst.XTestFakeKeyEvent(dpy, sh, 0, 0)
        sync()
    def shot():
        subprocess.run(['import', '-window', 'root', SCREEN], check=True)
        im = Image.open(SCREEN).convert('RGB').crop((OX, OY, OX + 1000, OY + 700))
        return hashlib.md5(im.tobytes()).hexdigest()
    def menu(): return parse_dump(pathlib.Path(MENU).read_text())   # the sidebar as last drawn
    def ctl(label, kind=None): return tuple(map(int, find_ctl(menu(), label, kind)))
    def on_row(row, kind, label=None): return tuple(map(int, find_on_row(menu(), row, kind, label)))
    def field(row, text):
        click(*on_row(row, 'button')); [key('BackSpace') for _ in range(12)]
        for c in text: key(c, c == 'bar')   # "|" needs shift (it is shift+backslash)
        key('Return')
    def drag(x, y, dy):
        move(x, y)
        xtst.XTestFakeButtonEvent(dpy, 1, 1, 0)
        sync()
        move(x, y + dy)
        xtst.XTestFakeButtonEvent(dpy, 1, 0, 0)
        sync()
    def change(what, act):
        before = shot(); act()
        for _ in range(30):   # poll up to 3 s for the repaint
            time.sleep(0.1)
            if shot() != before: return
        raise AssertionError(what + ' did not repaint')
    def start(*files):
        MENU.unlink(missing_ok=True)
        CONFIG.write_text('{"sidebar": true}')   # fresh each start: the viewer saves its own on close
        p = subprocess.Popen(gui + [*files, '--config', str(CONFIG)], env=dict(
            os.environ, NV_MENU_DUMP=str(MENU)))
        for _ in range(300):
            assert p.poll() is None, f'gui exited early on {files}'
            if MENU.exists(): time.sleep(0.3); return p
            time.sleep(0.1)
        p.kill(); raise AssertionError('gui did not draw within 30 s')

    nifti = argv[1]; dicom = argv[2] if len(argv) > 2 and not argv[2].endswith('.png') else None
    out_png = next((a for a in argv[2:] if a.endswith('.png')), None)
    # NV_GUI="wine zig-out/bin/niftiview-gui.exe" runs the Windows build under Wine
    gui = os.environ.get('NV_GUI', '').split() or [str(root / 'zig-out/bin/niftiview-gui')]
    p = start(nifti, '--overlay', nifti)
    try:
        change('pointer click', lambda: click(400, 350))
        change('wheel', lambda: wheel(400, 350))
        change('letter key', lambda: key('m'))
        change('sidebar button', lambda: click(*on_row('Layout', 'arrow', '>')))
        change(
            'typed text (keysyms with and without Shift)',
            lambda: field('Layout',
                          ('a', 'bracketleft', '5', 'bracketright', 'bar', 'c', 'slash', 's')))
        change('peek key (needs the overlay)', lambda: key('space'))
        change('peek key off', lambda: key('space'))
        change('named key', lambda: key('Up'))
        change('Shift + named key', lambda: key('Right', True))
        change('Shift + Enter', lambda: key('Return', True))
        change('image tab', lambda: click(*ctl('Image', 'header')))
        change('number field', lambda: field('Value range', ('2', '0')))
        change('slider drag', lambda: (lambda x, y: drag(x, y, -70))(*ctl('x', 'slider')))
        if out_png: Image.open(SCREEN).save(out_png)
        key('q'); p.wait(timeout=5)
        assert p.returncode == 0, p.returncode
        print('native gui test ok')
    finally:
        if p.poll() is None: p.kill()

    if dicom:
        p = start(dicom)
        try:
            change('series next', lambda: click(*on_row('DICOM series', 'arrow', '>')))
            change('series next again', lambda: click(*on_row('DICOM series', 'arrow', '>')))
            key('q'); p.wait(timeout=5)
            assert p.returncode == 0, p.returncode
            print('native gui dicom test ok')
        finally:
            if p.poll() is None: p.kill()
    shutil.rmtree(TMP)


# make-dicom <out dir>: two MR series for the DICOM tests, 1 mm voxels (aspect 1: wasm_test.mjs
# compares byte for byte), different sizes and grey ramps (switching series repaints)
def cmd_make_dicom(argv):
    import numpy as np
    try:
        from pydicom.dataset import Dataset, FileMetaDataset
        from pydicom.uid import ExplicitVRLittleEndian, MRImageStorage, generate_uid
    except ImportError:
        sys.exit('make-dicom needs pydicom (pip install pydicom); no DICOM folder written')

    SERIES = [(32, 32, 8), (40, 24, 6)]   # rows, columns, slices

    out = argv[1]
    os.makedirs(out, exist_ok=True)
    study = generate_uid()
    for s, (rows, cols, slices) in enumerate(SERIES):
        series = generate_uid()
        y, x = np.mgrid[:rows, :cols]
        for z in range(slices):
            meta = FileMetaDataset()
            meta.MediaStorageSOPClassUID = MRImageStorage
            meta.MediaStorageSOPInstanceUID = generate_uid()
            meta.TransferSyntaxUID = ExplicitVRLittleEndian
            ds = Dataset()
            ds.file_meta = meta
            ds.SOPClassUID, ds.SOPInstanceUID = MRImageStorage, meta.MediaStorageSOPInstanceUID
            ds.StudyInstanceUID, ds.SeriesInstanceUID = study, series
            ds.SeriesNumber, ds.InstanceNumber = s + 1, z + 1
            ds.SeriesDescription = f'series{s + 1}'
            ds.Modality, ds.PatientName, ds.PatientID = 'MR', 'Test', '0'
            ds.Rows, ds.Columns = rows, cols
            ds.PixelSpacing, ds.SliceThickness = [1, 1], 1
            ds.ImagePositionPatient, ds.ImageOrientationPatient = [0, 0, z], [1, 0, 0, 0, 1, 0]
            ds.SamplesPerPixel, ds.PhotometricInterpretation = 1, 'MONOCHROME2'
            ds.BitsAllocated, ds.BitsStored, ds.HighBit, ds.PixelRepresentation = 16, 16, 15, 0
            ds.PixelData = ((x * (s + 1) + y * 3 + z * 20) % 1000).astype(np.uint16).tobytes()
            ds.save_as(os.path.join(out, f's{s}_{z:02d}.dcm'), enforce_file_format=True)
    print(f'{out}: {len(SERIES)} series')


if __name__ == '__main__':
    cmd = globals().get('cmd_' + (sys.argv[1] if len(sys.argv) > 1 else '').replace('-', '_'))
    if cmd is None:
        sys.exit('usage: python tests/viewer_test.py browser-app | browser-dicom | browser-data | '
                 'browser-pair | gui | make-dicom <args...>')
    cmd([sys.argv[0]] + sys.argv[2:])
