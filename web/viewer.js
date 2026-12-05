// Deep-zoom viewer: tiles from a JPEG pyramid, a before/after split, and the trust overlay.
// Zoom is device pixels per image pixel, so 100% shows every pixel of the merge.

export class Viewer {
  constructor(canvas, opts) {
    this.canvas = canvas;
    this.ctx = canvas.getContext('2d');
    this.o = opts;
    this.W = opts.width;
    this.H = opts.height;
    this.levels = opts.levels || 0;
    this.ts = opts.tileSize || 512;
    this.zoom = 1;
    this.cx = this.W / 2;
    this.cy = this.H / 2;
    this.fitted = true;
    this.split = this.levels > 0;
    this.splitX = 0.5;
    this.trust = false;
    this.cache = new Map();
    this.inflight = 0;
    this.frame = 0;
    this.pointers = new Map();
    this.dirty = true;
    this.dead = false;
    // sizes of each pyramid level (each halves, rounding up)
    this.levelSize = [];
    let w = this.W, h = this.H;
    for (let l = 0; l < Math.max(1, this.levels); l++) { this.levelSize.push([w, h]); w = Math.max(1, Math.ceil(w / 2)); h = Math.max(1, Math.ceil(h / 2)); }

    this.preview = new Image();
    this.preview.onload = () => this.invalidate();
    this.preview.src = opts.previewURL;
    if (opts.trustURL) {
      this.trustImg = new Image();
      this.trustImg.onload = () => { this.trustLayer = this.colorize(this.trustImg); this.invalidate(); };
      this.trustImg.src = opts.trustURL;
    }

    this.resize = this.resize.bind(this);
    this.ro = new ResizeObserver(() => this.resize());
    this.ro.observe(canvas.parentElement);
    this.bindInput();
    this.resize();
    this.fit(false);
    const loop = () => {
      if (this.dead) return;
      if (this.dirty) { this.dirty = false; this.draw(); }
      this.raf = requestAnimationFrame(loop);
    };
    this.raf = requestAnimationFrame(loop);
    setTimeout(() => this.changed(true), 0);
  }

  destroy() {
    this.dead = true;
    cancelAnimationFrame(this.raf);
    this.ro.disconnect();
    window.removeEventListener('keydown', this.onKey);
    this.cache.clear();
  }

  invalidate() { this.dirty = true; }

  get dpr() { return window.devicePixelRatio || 1; }

  resize() {
    const r = this.canvas.parentElement.getBoundingClientRect();
    const w = Math.max(1, Math.round(r.width * this.dpr)), h = Math.max(1, Math.round(r.height * this.dpr));
    if (w === this.canvas.width && h === this.canvas.height) return;
    this.canvas.width = w;
    this.canvas.height = h;
    if (this.fitted) this.fit(false); else this.clamp();
    this.invalidate();
  }

  fitZoom() { return Math.min(this.canvas.width / this.W, this.canvas.height / this.H) * 0.97; }

  fit(notify = true) {
    this.zoom = this.fitZoom();
    this.cx = this.W / 2;
    this.cy = this.H / 2;
    this.fitted = true;
    this.changed(notify);
  }

  /** Zoom to `z`; around the most detailed spot when coming from the fitted view. */
  zoomTo(z) {
    if (this.fitted && this.o.best) { this.cx = this.o.best[0] * this.W; this.cy = this.o.best[1] * this.H; }
    this.zoom = z;
    this.fitted = false;
    this.clamp();
    this.changed(true);
  }

  zoomAt(factor, sx, sy) {
    const minZ = this.fitZoom() * 0.5, maxZ = 16;
    const nz = Math.min(maxZ, Math.max(minZ, this.zoom * factor));
    if (nz === this.zoom) return;
    // keep the image point under (sx, sy) where it is
    const ix = this.cx + (sx - this.canvas.width / 2) / this.zoom;
    const iy = this.cy + (sy - this.canvas.height / 2) / this.zoom;
    this.zoom = nz;
    this.cx = ix - (sx - this.canvas.width / 2) / nz;
    this.cy = iy - (sy - this.canvas.height / 2) / nz;
    this.fitted = Math.abs(nz - this.fitZoom()) < 1e-6;
    this.clamp();
    this.changed(true);
  }

  clamp() {
    const vw = this.canvas.width / this.zoom, vh = this.canvas.height / this.zoom;
    this.cx = vw >= this.W ? this.W / 2 : Math.min(this.W - vw / 2, Math.max(vw / 2, this.cx));
    this.cy = vh >= this.H ? this.H / 2 : Math.min(this.H - vh / 2, Math.max(vh / 2, this.cy));
  }

  toggleSplit() { this.split = this.levels > 0 && !this.split; this.changed(true); return this.split; }
  toggleTrust() { this.trust = !!this.trustImg && !this.trust; this.changed(true); return this.trust; }

  changed(notify) {
    this.invalidate();
    if (notify !== false && this.o.onChange) this.o.onChange({ zoom: this.zoom, fitted: this.fitted, split: this.split, trust: this.trust });
  }

  // ---------------------------------------------------------------- drawing

  toScreen(ix, iy) {
    return [(ix - this.cx) * this.zoom + this.canvas.width / 2, (iy - this.cy) * this.zoom + this.canvas.height / 2];
  }

  draw() {
    const { ctx, canvas } = this;
    this.frame++;
    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.clearRect(0, 0, canvas.width, canvas.height);
    const [x0, y0] = this.toScreen(0, 0);
    const dw = this.W * this.zoom, dh = this.H * this.zoom;
    ctx.imageSmoothingEnabled = true;
    ctx.imageSmoothingQuality = this.zoom < 1 ? 'high' : 'low';
    // drop shadow frame
    ctx.fillStyle = '#000';
    ctx.fillRect(x0, y0, dw, dh);
    const splitPx = this.split ? Math.round(this.splitX * canvas.width) : -1;
    const sides = this.split ? [['before', 0, splitPx], ['merged', splitPx, canvas.width]] : [['merged', 0, canvas.width]];
    const wanted = [];
    for (const [kind, sx0, sx1] of sides) {
      if (sx1 <= sx0) continue;
      ctx.save();
      ctx.beginPath();
      ctx.rect(sx0, 0, sx1 - sx0, canvas.height);
      ctx.clip();
      if (this.preview.complete && this.preview.naturalWidth) ctx.drawImage(this.preview, x0, y0, dw, dh);
      if (this.levels > 0) this.drawTiles(kind, sx0, sx1, wanted);
      ctx.restore();
    }
    if (this.trust && this.trustLayer) {
      ctx.save();
      ctx.imageSmoothingEnabled = true;
      ctx.imageSmoothingQuality = 'high';
      ctx.drawImage(this.trustLayer, x0, y0, dw, dh);
      ctx.restore();
    }
    if (this.split) this.drawHandle(splitPx);
    this.load(wanted);
  }

  drawTiles(kind, sx0, sx1, wanted) {
    const { ctx } = this;
    const level = Math.max(0, Math.min(this.levels - 1, Math.floor(Math.log2(1 / this.zoom) + 1e-9)));
    // draw the coarser loaded levels first, so nothing goes blank while the right level loads
    for (let l = Math.min(this.levels - 1, level + 2); l >= level; l--) {
      const [lw, lh] = this.levelSize[l];
      const fx = this.W / lw, fy = this.H / lh;
      const cols = Math.ceil(lw / this.ts), rows = Math.ceil(lh / this.ts);
      const ix0 = this.cx + (sx0 - this.canvas.width / 2) / this.zoom, ix1 = this.cx + (sx1 - this.canvas.width / 2) / this.zoom;
      const iy0 = this.cy - this.canvas.height / 2 / this.zoom, iy1 = this.cy + this.canvas.height / 2 / this.zoom;
      const tx0 = Math.max(0, Math.floor(ix0 / fx / this.ts)), tx1 = Math.min(cols - 1, Math.floor(ix1 / fx / this.ts));
      const ty0 = Math.max(0, Math.floor(iy0 / fy / this.ts)), ty1 = Math.min(rows - 1, Math.floor(iy1 / fy / this.ts));
      for (let ty = ty0; ty <= ty1; ty++) {
        for (let tx = tx0; tx <= tx1; tx++) {
          const key = `${kind}/${l}/${tx}_${ty}`;
          const t = this.cache.get(key);
          if (l === level && (!t || t.state === 'queued')) wanted.push({ key, kind, l, tx, ty, d: Math.hypot(tx - (tx0 + tx1) / 2, ty - (ty0 + ty1) / 2) });
          if (!t || t.state !== 'ok') continue;
          t.used = this.frame;
          const [sx, sy] = this.toScreen(tx * this.ts * fx, ty * this.ts * fy);
          const w = t.img.naturalWidth * fx * this.zoom, h = t.img.naturalHeight * fy * this.zoom;
          // overlap by a fraction of a pixel so seams never show
          ctx.drawImage(t.img, Math.floor(sx), Math.floor(sy), Math.ceil(w + (sx - Math.floor(sx))) + 0.5, Math.ceil(h + (sy - Math.floor(sy))) + 0.5);
        }
      }
    }
  }

  drawHandle(x) {
    const { ctx, canvas } = this;
    const d = this.dpr;
    ctx.save();
    ctx.fillStyle = 'rgba(255,255,255,0.95)';
    ctx.fillRect(x - d, 0, 2 * d, canvas.height);
    const cy = canvas.height / 2, r = 17 * d;
    ctx.beginPath();
    ctx.arc(x, cy, r, 0, Math.PI * 2);
    ctx.shadowColor = 'rgba(0,0,0,0.4)';
    ctx.shadowBlur = 8 * d;
    ctx.fill();
    ctx.shadowBlur = 0;
    ctx.fillStyle = '#1b1a20';
    ctx.font = `${13 * d}px -apple-system, system-ui, sans-serif`;
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    ctx.fillText('↔', x, cy + 0.5 * d);
    ctx.restore();
  }

  load(wanted) {
    wanted.sort((a, b) => a.d - b.d);
    for (const w of wanted) {
      if (this.inflight >= 8) break;
      if (this.cache.has(w.key) && this.cache.get(w.key).state !== 'queued') continue;
      const img = new Image();
      const entry = { img, state: 'loading', used: this.frame };
      this.cache.set(w.key, entry);
      this.inflight++;
      img.onload = () => { entry.state = 'ok'; this.inflight--; this.invalidate(); };
      img.onerror = () => { entry.state = 'error'; this.inflight--; this.invalidate(); };
      img.src = this.o.tileURL(w.kind, w.l, w.tx, w.ty);
    }
    if (this.cache.size > 600) {
      const old = [...this.cache.entries()].filter(([, v]) => v.state !== 'loading').sort((a, b) => a[1].used - b[1].used);
      for (const [k] of old.slice(0, this.cache.size - 450)) this.cache.delete(k);
    }
  }

  /** The trust map (gray: share of frames that agreed) as a heat map: teal where all agreed, red where few did. */
  colorize(img) {
    const c = document.createElement('canvas');
    c.width = img.naturalWidth;
    c.height = img.naturalHeight;
    const g = c.getContext('2d');
    g.drawImage(img, 0, 0);
    const d = g.getImageData(0, 0, c.width, c.height);
    const p = d.data;
    for (let i = 0; i < p.length; i += 4) {
      const t = p[i] / 255;
      let r, gg, b;
      if (t > 0.5) { r = (1 - t) * 2 * 255; gg = 180 + (t - 0.5) * 2 * 30; b = (t - 0.5) * 2 * 200; } else { r = 255; gg = t * 2 * 180; b = 0; }
      p[i] = r; p[i + 1] = gg; p[i + 2] = b; p[i + 3] = 255 * (0.22 + 0.5 * (1 - t));
    }
    g.putImageData(d, 0, 0);
    return c;
  }

  // ---------------------------------------------------------------- input

  bindInput() {
    const c = this.canvas;
    const pos = (e) => { const r = c.getBoundingClientRect(); return [(e.clientX - r.left) * this.dpr, (e.clientY - r.top) * this.dpr]; };
    let mode = null, last = null, pinch = null, moved = false;
    c.addEventListener('pointerdown', (e) => {
      c.setPointerCapture(e.pointerId);
      const p = pos(e);
      this.pointers.set(e.pointerId, p);
      moved = false;
      if (this.pointers.size === 2) {
        const [a, b] = [...this.pointers.values()];
        pinch = { d: Math.hypot(a[0] - b[0], a[1] - b[1]), z: this.zoom };
        mode = 'pinch';
        return;
      }
      const near = this.split && Math.abs(p[0] - this.splitX * c.width) < 18 * this.dpr;
      mode = near ? 'split' : 'pan';
      last = p;
      c.classList.toggle('dragging', mode === 'pan');
    });
    c.addEventListener('pointermove', (e) => {
      const p = pos(e);
      if (!this.pointers.has(e.pointerId)) {
        c.style.cursor = this.split && Math.abs(p[0] - this.splitX * c.width) < 18 * this.dpr ? 'ew-resize' : '';
        return;
      }
      this.pointers.set(e.pointerId, p);
      if (mode === 'pinch' && this.pointers.size === 2) {
        const [a, b] = [...this.pointers.values()];
        const d = Math.hypot(a[0] - b[0], a[1] - b[1]);
        const mid = [(a[0] + b[0]) / 2, (a[1] + b[1]) / 2];
        if (pinch && pinch.d > 0) this.zoomAt((pinch.z * (d / pinch.d)) / this.zoom, mid[0], mid[1]);
        moved = true;
      } else if (mode === 'split') {
        this.splitX = Math.min(0.98, Math.max(0.02, p[0] / c.width));
        this.invalidate();
        moved = true;
      } else if (mode === 'pan' && last) {
        const dx = p[0] - last[0], dy = p[1] - last[1];
        if (Math.abs(dx) + Math.abs(dy) > 0) moved = true;
        this.cx -= dx / this.zoom;
        this.cy -= dy / this.zoom;
        this.fitted = false;
        this.clamp();
        this.invalidate();
        last = p;
      }
    });
    const end = (e) => {
      this.pointers.delete(e.pointerId);
      if (this.pointers.size < 2) pinch = null;
      if (this.pointers.size === 0) { mode = null; c.classList.remove('dragging'); if (moved) this.changed(true); }
      else if (this.pointers.size === 1) { mode = 'pan'; last = [...this.pointers.values()][0]; }
    };
    c.addEventListener('pointerup', end);
    c.addEventListener('pointercancel', end);
    c.addEventListener('wheel', (e) => {
      e.preventDefault();
      const [sx, sy] = pos(e);
      const k = e.ctrlKey ? 0.012 : 0.0022;
      const delta = e.deltaMode === 1 ? e.deltaY * 16 : e.deltaY;
      this.zoomAt(Math.exp(-delta * k), sx, sy);
    }, { passive: false });
    c.addEventListener('dblclick', (e) => {
      const [sx, sy] = pos(e);
      if (this.fitted) {
        const ix = this.cx + (sx - c.width / 2) / this.zoom, iy = this.cy + (sy - c.height / 2) / this.zoom;
        this.cx = ix; this.cy = iy; this.zoom = 1; this.fitted = false; this.clamp(); this.changed(true);
      } else this.fit(true);
    });
    this.onKey = (e) => {
      if (e.target.closest && e.target.closest('input, select, textarea')) return;
      const W = c.width / 2, H = c.height / 2;
      if (e.key === '+' || e.key === '=') this.zoomAt(1.5, W, H);
      else if (e.key === '-') this.zoomAt(1 / 1.5, W, H);
      else if (e.key === '0') this.fit(true);
      else if (e.key === '1') this.zoomTo(1);
      else if (e.key === '2') this.zoomTo(2);
      else return;
      e.preventDefault();
    };
    window.addEventListener('keydown', this.onKey);
  }
}
