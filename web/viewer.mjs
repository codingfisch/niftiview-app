// The platform layer of the wasm viewer, for any page that embeds it (index.template.html, the
// niftiwidget Jupyter widget): forwards DOM events to the wasm App (src/app.zig), blits its
// framebuffer and does what the app asks for (file pickers, DICOM series, overlay buffers, export).
// No viewer logic here. `createViewer(container, X, opts)` puts a canvas and two hidden file inputs
// into `container` (the caller sizes and shows the canvas) and returns the viewer: one wasm App
// (nv_app_start) on the exports `X` of an instance of niftiview.wasm, kept until `close()`.
// opts (all optional):
//   fetchData(kind, name)  a library file ("templates" or "atlases") as a File (default: none)
//   say(msg, opened)       a message for the user (default: alert)
//   onShown(title)         after the first image opened (e.g. to show the canvas)
//   keyTarget              where keys are read (default: the canvas, focused on a click; keys stop
//                          there so that the page's own shortcuts do not see them)
//   dropTarget             where files may be dropped (default: `container`)
//   fullscreenElement      what the fullscreen button shows (default: `container`)
export function createViewer(container, X, opts = {}) {
  const cv = document.createElement("canvas");
  cv.style.cssText = "touch-action:none; -webkit-touch-callout:none; user-select:none; image-rendering:pixelated; outline:none";
  cv.dataset.jpSuppressContextMenu = "";   // right-drag is window/level: no JupyterLab context menu
  const picker = () => { const i = document.createElement("input"); i.type = "file"; i.multiple = true; i.hidden = true; return i; };
  const file = picker(), ovfile = picker();
  container.append(cv, file, ovfile);
  const keyTarget = opts.keyTarget || cv, dropTarget = opts.dropTarget || container;
  const fsElement = opts.fullscreenElement || container;
  if (keyTarget === cv) cv.tabIndex = 0;
  const gl = cv.getContext("webgl2", { alpha: false, antialias: false, depth: false }), ctx = gl ? null : cv.getContext("2d");
  let scheduled = false, opened = false, opening = false, alive = true;   // opening: an open has started (a DICOM folder converts for a while before `opened`)
  let library = { templates: [], atlases: [] };   // names for fetchData
  const say = msg => opts.say ? opts.say(msg, opened) : alert(msg);
  const byName = (a, b) => { const x = a.webkitRelativePath || a.name, y = b.webkitRelativePath || b.name; return x < y ? -1 : x > y ? 1 : 0; };
  const mem = (p, n) => new Uint8Array(X.memory.buffer, p, n);
  const put = (buf) => { const p = X.malloc(buf.length || 1); if (p) mem(p, buf.length).set(buf); return p; };
  const encode = s => { const b = new TextEncoder().encode(s), p = put(b); return [p, b.length]; };
  const cstr = p => { const m = new Uint8Array(X.memory.buffer, p); return new TextDecoder().decode(m.subarray(0, m.indexOf(0))); };
  // a buffer wasm made (malloc'd, its length written to a u32 at `lp`): copied and freed
  const take = make => {
    const lp = X.malloc(4), p = make(lp) >>> 0, n = new Uint32Array(X.memory.buffer, lp, 1)[0]; X.free(lp);
    if (!p) return null;
    const data = new Uint8Array(X.memory.buffer.slice(p, p + n)); X.free(p); return data;
  };

  const h = X.nv_app_start(cv.width, cv.height);   // on the placeholder volume, which the first file replaces
  if (!h) throw new Error("cannot start viewer (out of memory)");

  // NIfTI pairs / Analyze images (x.hdr + x.img, also .gz / .zst): the .img stands for both (its
  // `hdr` is the .hdr), a matched .hdr is dropped
  const pairKey = f => { const m = f.name.match(/^(.*)\.(hdr|img)(\.gz|\.zst)?$/i); return m && [(f.webkitRelativePath || f.name).slice(0, -f.name.length) + m[1], m[2].toLowerCase()]; };
  function pairUp(files) {
    const keys = files.map(pairKey), hdrs = new Map(), imgs = new Set();
    keys.forEach((k, i) => k && (k[1] === "hdr" ? hdrs.set(k[0], files[i]) : imgs.add(k[0])));
    return files.filter((f, i) => { const k = keys[i]; if (k && k[1] === "img") f.hdr = hdrs.get(k[0]); return !(k && k[1] === "hdr" && imgs.has(k[0])); });
  }
  // runs a load of `f` (one of the 4), handing wasm the .hdr of a pair first; wasm does not keep it
  async function withHdr(f, load) {
    if (!f.hdr) return load();
    const hp = put(new Uint8Array(await f.hdr.arrayBuffer()));
    if (hp) X.nv_set_hdr(hp, f.hdr.size);
    try { return load(); } finally { if (hp) X.free(hp); }
  }

  // The framebuffer as an ImageData viewing wasm memory (no copy); rebuilt when the framebuffer
  // moves, memory grows or the canvas is resized (which clears it). Otherwise only the regions the
  // app rewrote are put.
  let img = null, dirtyP = 0;
  const maxDirty = 64;
  function draw() {
    scheduled = false;
    if (!alive) return;
    const t0 = performance.now();
    const p = X.nv_app_draw(h) >>> 0;
    if (!p) return;
    X.nv_app_frame_ms(h, performance.now() - t0);
    const w = cv.width, ht = cv.height;
    dirtyP ||= X.malloc(maxDirty * 16);   // before the check: it can grow memory, which detaches img's buffer
    if (img && img.data.buffer === X.memory.buffer && img.data.byteOffset === p && img.width === w && img.height === ht) {
      const n = dirtyP ? X.nv_app_dirty(h, dirtyP, maxDirty) : -1;
      if (n >= 0) {
        const r = new Uint32Array(X.memory.buffer, dirtyP, n * 4);
        for (let k = 0; k < n * 4; k += 4) blit(r[k], r[k + 1], r[k + 2], r[k + 3]);
        return gl?.drawArrays(gl.TRIANGLES, 0, 3);
      }
    } else img = new ImageData(new Uint8ClampedArray(X.memory.buffer, p, w * ht * 4), w, ht);
    blit(0, 0, w, ht);
    gl?.drawArrays(gl.TRIANGLES, 0, 3);
  }
  // With WebGL2 (in Safari much faster than putImageData) a region goes into a texture straight from
  // wasm memory and one triangle draws the texture 1:1. The view spans only the region's bytes:
  // WebKit copies the whole view per call.
  function blit(x, y, rw, rh) {
    if (!gl) return ctx.putImageData(img, 0, 0, x, y, rw, rh);
    const w = img.width, v = new Uint8Array(X.memory.buffer, img.data.byteOffset + (y * w + x) * 4, ((rh - 1) * w + rw) * 4);
    gl.pixelStorei(gl.UNPACK_ROW_LENGTH, w);
    if (rw < w || rh < img.height) return gl.texSubImage2D(gl.TEXTURE_2D, 0, x, y, rw, rh, gl.RGBA, gl.UNSIGNED_BYTE, v);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, rw, rh, 0, gl.RGBA, gl.UNSIGNED_BYTE, v);
    gl.viewport(0, 0, rw, rh);
  }
  function glInit() {
    const prog = gl.createProgram();
    for (const [type, src] of [[gl.VERTEX_SHADER, "void main() { gl_Position = vec4(float(gl_VertexID & 1) * 4.0 - 1.0, float(gl_VertexID >> 1) * 4.0 - 1.0, 0, 1); }"],
      [gl.FRAGMENT_SHADER, "uniform sampler2D t; out vec4 c; void main() { c = vec4(texelFetch(t, ivec2(gl_FragCoord.x, float(textureSize(t, 0).y) - gl_FragCoord.y), 0).rgb, 1); }"]]) {
      const s = gl.createShader(type); gl.shaderSource(s, "#version 300 es\nprecision highp float;\n" + src); gl.compileShader(s); gl.attachShader(prog, s);
    }
    gl.linkProgram(prog); gl.useProgram(prog);
    gl.bindTexture(gl.TEXTURE_2D, gl.createTexture()); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
  }
  if (gl) {
    glInit();
    cv.addEventListener("webglcontextlost", e => e.preventDefault());   // so that it is restored
    cv.addEventListener("webglcontextrestored", () => { glInit(); img = null; refresh(); });
  }
  let repeatT = 0;   // the timer of a held -/+ button (EV.repeat, nv_app_repeat_ms)
  // the event kinds of nv_app_event (src/wasm.zig)
  const EV = { resize: 0, down: 1, move: 2, up: 3, wheel: 4, scale: 5, peek: 6, right: 7, repeat: 8, double: 9 };
  function send(kind, a = 0, b = 0) {
    if (!alive) return;
    X.nv_app_event(h, kind, a, b);
    if (kind === EV.down || kind === EV.up || kind === EV.repeat) {
      clearTimeout(repeatT);
      const ms = X.nv_app_repeat_ms(h);
      repeatT = ms >= 0 ? setTimeout(() => send(EV.repeat), ms) : 0;
    }
    update();
  }
  const refresh = () => send(EV.resize, cv.width, cv.height);
  // after an event: draw on the next frame, and do what the app asked for (its requests, app.Request,
  // by name)
  function update() {
    if (!scheduled) { scheduled = true; requestAnimationFrame(draw); }
    const ap = X.malloc(4);
    for (let p; (p = X.nv_app_request(h, ap) >>> 0);) request(cstr(p), new Uint32Array(X.memory.buffer, ap, 1)[0]);
    X.free(ap);
  }
  function request(name, arg) {
    ({
      open_file: () => file.click(),
      add_overlay: () => ovfile.click(),
      series: () => openSeries(arg),
      save_picture: savePicture,
      fullscreen: () => arg ? fsElement.requestFullscreen?.().catch(() => X.nv_app_set_fullscreen(h, 0)) : document.fullscreenElement && document.exitFullscreen(),
      open_url: openHomepage,
      open_template: () => openTemplate(arg),
      add_atlas: () => addAtlas(arg),
      drop_image: () => openDropped(openFiles),
      drop_grid: () => openDropped(appendFiles),
      drop_overlay: () => openDropped(addOverlays),
      drop_cancel: () => { dropped = null; },
      tool: () => runTool(arg),
    })[name]?.();
  }
  const pos = e => { const r = cv.getBoundingClientRect(); return [Math.round((e.clientX - r.left) * cv.width / r.width), Math.round((e.clientY - r.top) * cv.height / r.height)]; };
  // the canvas's pixels follow its size on screen, null while it is hidden (the size stays). At least
  // 96 x 16 CSS pixels: the app does not draw narrower than about 92 (a smaller box shows it
  // squeezed). UI scale = devicePixelRatio x 100 (zoom changes it and fires resize)
  const size = () => {
    const r = cv.getBoundingClientRect(), s = devicePixelRatio;
    return r.width && r.height ? [Math.max(Math.ceil(96 * s), Math.round(r.width * s)), Math.max(Math.ceil(16 * s), Math.round(r.height * s))] : null;
  };
  function resize() {
    const wh = alive && size();
    if (!wh) return;
    img = null; [cv.width, cv.height] = wh;   // resizing clears the canvas
    send(EV.scale, Math.round(devicePixelRatio * 100));
    refresh();
  }

  // after a base image was opened: the viewer shows, named `title`
  function shown(title) {
    opened = true;
    opts.onShown?.(title);
    const [np, nn] = encode(title); X.nv_app_cell_title(h, 0, np, nn); X.free(np);
    resize();
  }

  async function openFiles(files, sort = true) {
    files = pairUp([...files]); if (!files.length) return;
    opening = true;
    // NIfTI files are shown directly, several side by side (sorted by name, unless `sort` is false);
    // anything nv_app_open cannot read is tried as DICOM
    if (files.length > 1 && sort) files.sort(byName);
    const buf = new Uint8Array(await files[0].arrayBuffer()), p = put(buf);
    if (!p) return say("out of memory (file too large for 32-bit wasm?)");
    const r = await withHdr(files[0], () => X.nv_app_open(h, p, buf.length));   // on success wasm owns p
    if (r === 0) { shown(files[0].name); return addCells(files.slice(1)); }
    X.free(p);
    if (r === 3) return say("out of memory (file too large for 32-bit wasm?)");
    return openDicom(files);
  }

  let addingCells = Promise.resolve();
  // further images of the grid, after the cells there are (Max samples of them are shown per page;
  // files that are no NIfTI are left out)
  async function addCells(files) {
    let done;
    const prev = addingCells;
    addingCells = new Promise(r => done = r);
    await prev;
    try {
      for (const f of files) {
        if (X.nv_app_cells(h) >= X.nv_app_max_cells(h)) break;
        const buf = new Uint8Array(await f.arrayBuffer()), p = put(buf);
        if (!p) { alert("out of memory"); break; }
        const c = await withHdr(f, () => X.nv_app_cell_add(h, p, buf.length));   // on success wasm owns p
        if (c < 0) { X.free(p); continue; }
        const [np, nn] = encode(f.name); X.nv_app_cell_title(h, c, np, nn); X.free(np);
      }
      refresh();
    } finally { done(); }
  }
  // "Add to grid" (the drop popup)
  const appendFiles = files => addCells(pairUp([...files]).sort(byName));
  async function overlayCell(slot, k, file) {
    const buf = new Uint8Array(await file.arrayBuffer()), p = put(buf);
    if (!p) return alert("out of memory");
    if (await withHdr(file, () => X.nv_app_overlay_cell(h, slot, k, p, buf.length)) < 0) { X.free(p); return alert(file.name + ": cannot add overlay"); }
    const [np, nn] = encode(file.name); X.nv_app_overlay_cell_name(h, slot, k, np, nn); X.free(np);
  }
  // an overlay layer, one file over every image, one file per image paired by name order, or one
  // image repeated once per file
  async function addOverlays(files) {
    files = pairUp([...files]).sort(byName);
    if (!files.length) return;
    if (X.nv_app_cells(h) === 1 && files.length > 1)
      while (X.nv_app_cells(h) < Math.min(files.length, X.nv_app_max_cells(h)) && X.nv_app_cell_dup(h) >= 0);   // with its title
    const n = X.nv_app_cells(h);
    if (files.length !== 1 && files.length < n) return alert(files.length + " overlay files for " + n + " images: give one, or one per image");
    const slot = await addOverlay(files[0]);
    if (slot === undefined || slot < 0) return;
    if (files.length > 1) for (let c = 1; c < n; c++) await overlayCell(slot, c, files[c]);
    refresh();
  }

  // a DICOM folder: its files are converted, then the viewer holds the result and the files (the
  // series switch within it: nv_app_series)
  async function openDicom(files) {
    const ptrs = [];
    const fail = msg => { X.nv_dicom_release(); for (const p of ptrs) X.free(p); say(msg); };
    for (const f of files) {
      const buf = new Uint8Array(await f.arrayBuffer()), p = put(buf);
      if (!p) return fail("out of memory");
      ptrs.push(p);
      if (X.nv_dicom_add(p, buf.length) < 0) return fail("out of memory");
    }
    const k = X.nv_dicom_convert();
    if (k <= 0) return fail(k < 0 ? "not a readable DICOM series" : files.length === 1 ? files[0].name + ": not a NIfTI or DICOM file" : "no DICOM series found");
    const r = X.nv_app_open_dicom(h, 0);
    if (r) return fail(r === 3 ? "out of memory" : "series 0: cannot open");
    shown(files.length === 1 ? files[0].name : files.length + " files");   // the menu names the series
  }
  function openSeries(i) {
    if (X.nv_app_series(h, i)) return alert("series " + i + ": cannot open");
    refresh();
  }

  // its slot; `atlas`: one colour per label value
  async function addOverlay(file, atlas = false) {
    const buf = new Uint8Array(await file.arrayBuffer()), p = put(buf);
    if (!p) return alert("out of memory");
    const slot = await withHdr(file, () => X.nv_app_overlay_add(h, p, buf.length));   // on success wasm owns p
    if (slot < 0) { X.free(p); return alert(file.name + ": cannot add overlay (error " + -slot + ")"); }
    const [np, nn] = encode(file.name); X.nv_app_overlay_name(h, slot, np, nn); X.free(np);
    if (atlas) X.nv_app_overlay_atlas(h, slot);
    refresh();
    return slot;
  }

  // files made by wasm (malloc'd, length written to a u32), made after the save dialog (where the
  // browser has one: Chromium), else a download. `types`: the file types the dialog offers,
  // [description, mime, extension]; `make(lp, name)` gets the chosen file name.
  async function download(make, name, types, err) {
    let handle = null;
    if (window.showSaveFilePicker) try {
      handle = await showSaveFilePicker({ suggestedName: name, types: types.map(([description, mime, ext]) => ({ description, accept: { [mime]: [ext] } })) });
      name = handle.name;
    } catch (e) { if (e.name === "AbortError") return; }   // cancelled; any other failure (no user gesture, sandboxed frame): download instead
    const type = (types.find(t => name.toLowerCase().endsWith(t[2])) || types[0])[1];
    const data = take(lp => make(lp, name));
    if (!data) return alert(err);
    if (handle) try { const w = await handle.createWritable(); await w.write(data); return await w.close(); }
    catch (e) { return alert(err + ": " + e.message); }
    const a = document.createElement("a");
    a.href = URL.createObjectURL(new Blob([data], { type })); a.download = name; a.click();
    setTimeout(() => URL.revokeObjectURL(a.href), 1000);
  }
  // the picture on screen (panels, colour bar, annotations): SVG when the chosen name ends in .svg,
  // else PNG (without a save dialog: PNG)
  const savePicture = () => download((lp, name) => {
    const p = X.nv_app_picture(h, name.toLowerCase().endsWith(".svg") ? 1 : 0, lp);
    refresh();   // the picture was drawn without UI: repaint
    return p;
  }, "niftiview.png", [["PNG image", "image/png", ".png"], ["SVG image", "image/svg+xml", ".svg"]], "cannot save the image");
  const openHomepage = () => window.open(new TextDecoder().decode(take(lp => X.nv_app_homepage(lp))), "_blank", "noopener");
  // dropped folders are walked recursively (webkitGetAsEntry)
  async function entryFiles(entry, out) {
    if (entry.isFile) { out.push(await new Promise((ok, no) => entry.file(ok, no))); return; }
    const rd = entry.createReader();
    for (;;) {
      const batch = await new Promise((ok, no) => rd.readEntries(ok, no));
      if (!batch.length) break;
      for (const c of batch) await entryFiles(c, out);
    }
  }

  // 7: right button (window/level); 9: the second press of a double click (pointerdown has no click
  // count, mousedown's `detail` comes after it). Touch: a finger held still is the right button, two
  // fingers dragged up or down are the wheel (over the sidebar it scrolls)
  let lastDown = { t: -1e9, x: 0, y: 0 };
  const fingers = new Map();   // pointerId -> [clientX, clientY]
  let holdT = 0, holdAt = [0, 0], twoY = null, twoSteps = 0, sbTouch = null;   // twoY: start of a two-finger drag; sbTouch: 1-finger sidebar scroll
  const centre = () => {
    let x = 0, y = 0;
    for (const [fx, fy] of fingers.values()) { x += fx; y += fy; }
    return [x / fingers.size, y / fingers.size];
  };
  const twoStart = () => { [, twoY] = centre(); twoSteps = 0; };   // again when a finger comes or goes
  cv.onpointerdown = e => {
    if (keyTarget === cv) cv.focus({ preventScroll: true });
    cv.setPointerCapture(e.pointerId);
    const touch = e.pointerType === "touch";
    if (touch) {
      fingers.set(e.pointerId, [e.clientX, e.clientY]);
      clearTimeout(holdT);
      if (fingers.size > 1) {
        sbTouch = null;
        if (twoY === null) { send(EV.up); const [x, y] = centre(); send(EV.move, ...pos({ clientX: x, clientY: y })); }
        return twoStart();
      }
      const [px, py] = pos(e);
      if (X.nv_app_sidebar_scrolls(h, px)) {
        sbTouch = { id: e.pointerId, y: e.clientY, steps: 0, scrolled: false, px, py };
        return;
      }
    }
    const tol = touch ? 25 : 5, near = Math.abs(e.clientX - lastDown.x) < tol && Math.abs(e.clientY - lastDown.y) < tol;
    const double = e.button === 0 && near && e.timeStamp - lastDown.t < 500;
    lastDown = e.button === 0 && !double ? { t: e.timeStamp, x: e.clientX, y: e.clientY } : { t: -1e9, x: 0, y: 0 };
    send(e.button === 2 ? EV.right : double ? EV.double : EV.down, ...pos(e));
    if (touch && !double && !repeatT) {   // not on a held -/+ button, it repeats instead
      holdAt = [e.clientX, e.clientY];
      holdT = setTimeout(() => { send(EV.up); send(EV.right, ...pos(e)); navigator.vibrate?.(10); }, 400);
    }
  };
  cv.oncontextmenu = e => { e.preventDefault(); e.stopPropagation(); };
  cv.onpointermove = e => {
    if (e.pointerType === "touch") {
      if (!fingers.has(e.pointerId)) return;
      fingers.set(e.pointerId, [e.clientX, e.clientY]);
      if (twoY !== null) {
        if (fingers.size < 2) return;
        const n = Math.trunc((twoY - centre()[1]) / 20);   // a slice per 20 CSS pixels, upwards = higher
        for (; twoSteps < n; twoSteps++) send(EV.wheel, 1);
        for (; twoSteps > n; twoSteps--) send(EV.wheel, -1);
        return;
      }
      if (sbTouch && e.pointerId === sbTouch.id) {
        const dy = sbTouch.y - e.clientY;
        if (!sbTouch.scrolled && Math.abs(dy) > 10) { sbTouch.scrolled = true; send(EV.move, sbTouch.px, sbTouch.py); }
        if (sbTouch.scrolled) {
          const n = Math.trunc(dy / 24);
          for (; sbTouch.steps < n; sbTouch.steps++) send(EV.wheel, 1);
          for (; sbTouch.steps > n; sbTouch.steps--) send(EV.wheel, -1);
        }
        return;
      }
      if (Math.hypot(e.clientX - holdAt[0], e.clientY - holdAt[1]) > 10) clearTimeout(holdT);
    }
    send(EV.move, ...pos(e));
  };
  cv.onpointerup = cv.onpointercancel = e => {
    if (e.pointerType === "touch") {
      if (!fingers.delete(e.pointerId)) return;
      clearTimeout(holdT);
      if (sbTouch && e.pointerId === sbTouch.id) {
        const t = sbTouch; sbTouch = null;
        if (!t.scrolled && e.type === "pointerup") { send(EV.down, t.px, t.py); send(EV.up); }
        return;
      }
      if (twoY !== null) { if (fingers.size) twoStart(); else twoY = null; return; }   // the rest of it is ignored
    }
    send(EV.up);
  };
  cv.addEventListener("wheel", e => { e.preventDefault(); send(EV.wheel, e.deltaY > 0 ? 1 : -1); }, { passive: false });
  // every key goes to the app (app.key_bindings; it also types into a field being edited), except
  // Space: the peek key, held here
  const onKeyDown = e => {
    if (!opened) return;
    if (keyTarget === cv) e.stopPropagation();
    if (e.key === " ") { e.preventDefault(); if (!e.repeat) send(EV.peek, 1); return; }
    const [p, n] = encode(e.key), r = X.nv_app_key(h, p, n, (e.shiftKey ? 1 : 0) | (e.ctrlKey || e.metaKey ? 2 : 0)); X.free(p);
    if (r === 1) { e.preventDefault(); update(); }   // handled (Cmd/Ctrl+S: the browser's own Save page is skipped); 2 = quit: not in a page
  };
  const onKeyUp = e => { if (keyTarget === cv) e.stopPropagation(); if (opened && e.key === " ") send(EV.peek, 0); };
  const onFullscreen = () => { X.nv_app_set_fullscreen(h, document.fullscreenElement === fsElement ? 1 : 0); resize(); };
  // Dropped files wait here while the app's drop popup asks what to do with them (on "Add overlay..."
  // it answers at once); the answer is a request "drop_image", "drop_grid", "drop_overlay" or
  // "drop_cancel". Before an image shows they open as the image. The files and folder entries are
  // taken during the event (the browser empties dataTransfer after it); folders are walked when
  // chosen.
  let dropped = null;
  const onDragOver = e => { e.preventDefault(); e.stopPropagation(); };
  const onDrop = e => {
    e.preventDefault(); e.stopPropagation();
    const files = [...e.dataTransfer.files], entries = [...e.dataTransfer.items || []].map(i => i.webkitGetAsEntry && i.webkitGetAsEntry()).filter(Boolean);
    if (!files.length) return;
    if (!opened) return openEntries({ files, entries }, openFiles);
    dropped = { files, entries };
    X.nv_app_drop_pending(h, ...pos(e));
    update();
  };
  const openDropped = open => { const d = dropped; dropped = null; if (d) openEntries(d, open); };
  // `open` (openFiles, appendFiles or addOverlays) gets the files, those in dropped folders included
  async function openEntries(d, open) {
    let files = d.files;
    if (d.entries.some(i => i.isDirectory)) {
      files = [];
      try { for (const it of d.entries) await entryFiles(it, files); } catch (err) { return say("cannot read folder: " + err.message); }
    }
    return open(files);
  }
  // window: the page's own (removed by close)
  const listeners = [[keyTarget, "keydown", onKeyDown], [keyTarget, "keyup", onKeyUp], [dropTarget, "dragover", onDragOver],
    [dropTarget, "drop", onDrop], [window, "resize", resize], [document, "fullscreenchange", onFullscreen]];
  for (const [t, ev, f] of listeners) t.addEventListener(ev, f);
  const ro = new ResizeObserver(() => { const wh = size(); if (wh && (wh[0] !== cv.width || wh[1] !== cv.height)) resize(); });
  ro.observe(cv);
  file.onchange = e => { openFiles(e.target.files); e.target.value = ""; };
  ovfile.onchange = e => { const fs = [...e.target.files]; e.target.value = ""; addOverlays(fs); };

  // Templates and atlases: names set by the page, fetched when chosen (opts.fetchData)
  function setLibrary(lib) {
    library = lib;
    const [tp, tn] = encode(lib.templates.join("\n")), [ap, an] = encode(lib.atlases.join("\n"));
    X.nv_app_set_library(h, tp, tn, ap, an); X.free(tp); X.free(ap);
    refresh();
  }
  async function openTemplate(i) {
    const name = library.templates[i]; if (name === undefined || !opts.fetchData) return;
    try { await openFiles([await opts.fetchData("templates", name)]); } catch (err) { say(name + ": " + err.message); }
  }
  async function addAtlas(i) {
    const name = library.atlases[i]; if (name === undefined || !opts.fetchData) return;
    try { await addOverlay(await opts.fetchData("atlases", name), true); } catch (err) { alert(name + ": " + err.message); }
  }
  // Tools: plugins register buttons for the sidebar. A click runs `run({name, data})` on the shown
  // image as an uncompressed .nii (`name`: its title), one tool at a time; the tool shows its results
  // with the functions of `api`.
  const tools = [];
  let toolBusy = false;
  function setTools() {
    const [p, n] = encode(tools.map(t => t.name.replace(/\n/g, " ")).join("\n")); X.nv_app_set_tools(h, p, n); X.free(p);
    refresh();
  }
  function toolStatus(text) {
    const [p, n] = encode(text); X.nv_app_tool_status(h, p, n); X.free(p);
    refresh();
  }
  function readCell(k = -1) {
    const lp = X.malloc(4), p = X.nv_app_cell_nifti(h, k, lp) >>> 0, n = new Uint32Array(X.memory.buffer, lp, 1)[0];
    const np = p ? X.nv_app_cell_name(h, k, lp) >>> 0 : 0, nn = new Uint32Array(X.memory.buffer, lp, 1)[0];
    const name = np ? new TextDecoder().decode(mem(np, nn)) : "image";
    X.free(lp);
    if (!p) throw new Error("out of memory");
    const data = new Uint8Array(X.memory.buffer.slice(p, p + n)); X.free(p);
    return { name, data };
  }
  async function runTool(i) {
    const t = tools[i];
    if (!t || !opened) return;
    if (toolBusy) return toolStatus("busy, try again when it is done");
    await addingCells;
    let cell;
    try { cell = readCell(-1); } catch (err) { return alert(err.message); }
    toolBusy = true;
    try { await t.run(cell); } catch (err) { toolStatus(t.name + ": " + (err.message || err)); }
    finally { toolBusy = false; }
  }
  const toFile = (data, name) => data instanceof File ? data : new File([data], name);
  // the plugin API (window.niftiview of the page)
  const api = {
    registerTool(name, run) { tools.push({ name, run }); setTools(); },
    status: toolStatus,   // the line under the tool buttons; "" hides it
    cellCount: () => X.nv_app_cells(h),
    cell: k => readCell(k),
    // NIfTI bytes (any format the viewer reads) or a File; the overlay goes over every image
    addOverlay: (data, name) => addOverlay(toFile(data, name)),
    setCellOverlay: async (slot, k, data, name) => { await overlayCell(slot, k, toFile(data, name)); refresh(); },
    addImage: (data, name) => addCells([toFile(data, name)]),   // into the grid
    open: (data, name) => openFiles([toFile(data, name)]),   // instead of what is shown
  };

  refresh();
  return {
    X, h, canvas: cv, fileInput: file, overlayInput: ovfile, api,
    get opened() { return opened; },
    get opening() { return opening; },
    openFiles, addCells, addOverlay, setLibrary, openTemplate, addAtlas,
    pickFiles: () => file.click(),
    // the preferences (colormap, annotations, ...) as JSON text, and applying such text: 0, 1 bad
    // text, 3 out of memory
    config: () => { const d = take(lp => X.nv_app_config(h, lp)); return d && new TextDecoder().decode(d); },
    applyConfig(text) { const [p, n] = encode(text), r = X.nv_app_config_apply(h, p, n); X.free(p); refresh(); return r; },
    close() {   // releases the viewer and everything it shows; the elements stay
      if (!alive) return;
      alive = false;
      ro.disconnect();
      clearTimeout(repeatT); clearTimeout(holdT);
      for (const [t, ev, f] of listeners) t.removeEventListener(ev, f);
      addingCells.then(() => X.nv_close(h));
    },
  };
}
