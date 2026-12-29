/// The JavaScript every hosted app starts with: the `iolocal` calls, and the part of RayNeo's
/// `rapp` that could be told from an app built with it. It runs before the app, takes the one
/// way to Lens (`native`) out of the app's reach, and hands Lens the few functions it calls.
///
/// Nothing here is what keeps an app in: every request is judged again in Swift. An app that
/// breaks these objects breaks only itself.
enum HostedPrelude {
    static let source = #"""
(function (native, meta) {
  'use strict';
  const G = globalThis;
  const { stringify, parse } = JSON;
  const call = (kind, text, number) => {
    const answer = native(kind, text === undefined ? '' : String(text), number === undefined ? 0 : Number(number));
    if (answer.charAt(0) === '!') throw new Error(answer.slice(1));
    return answer;
  };

  // No code is made from text: an app runs only what is in its own file.
  const refuse = () => { throw new Error('An app may not make code from text.'); };
  for (const sort of [function () {}, async function () {}, function* () {}, async function* () {}]) {
    Object.defineProperty(Object.getPrototypeOf(sort), 'constructor', { value: refuse, writable: false, configurable: false });
  }
  for (const name of ['eval', 'Function', 'WebAssembly', 'SharedArrayBuffer', 'Atomics', 'ShadowRealm']) {
    Object.defineProperty(G, name, { value: undefined, writable: false, configurable: false });
  }

  const words = (value) => {
    if (typeof value === 'string') return value;
    if (value instanceof Error) return value.message;
    try { return stringify(value) || String(value); } catch (_) { return String(value); }
  };
  const print = (...values) => { call('log', values.map(words).join(' ').slice(0, 300)); };
  G.console = { log: print, info: print, warn: print, error: print, debug: print };

  // Timers. Lens keeps the time; a floor of 100 ms and at most 16 at once.
  const running = new Map();
  let lastTimer = 0;
  const arm = (work, ms, repeat) => {
    if (typeof work !== 'function') throw new TypeError('A timer needs a function.');
    if (running.size >= 16) throw new Error('An app may have 16 timers at once.');
    const wait = Math.min(86400000, Math.max(100, Number(ms) || 0));
    const id = ++lastTimer;
    running.set(id, { work, wait, repeat });
    call('timer', id, wait);
    return id;
  };
  const disarm = (id) => { if (running.delete(id)) call('cancel', id); };
  G.setTimeout = (work, ms) => arm(work, ms, false);
  G.setInterval = (work, ms) => arm(work, ms, true);
  G.clearTimeout = disarm;
  G.clearInterval = disarm;

  // Requests, only when the app has a host it may reach.
  const waiting = new Map();
  let lastRequest = 0;
  const reach = !meta.network ? undefined : (address, init = {}) => new Promise((resolve, reject) => {
    const body = init.body;
    if (body !== undefined && body !== null && typeof body !== 'string') throw new TypeError('A request can only carry text.');
    const headers = {};
    for (const name of Object.keys(init.headers || {})) headers[name] = String(init.headers[name]);
    const id = ++lastRequest;
    call('fetch', stringify({ id, url: String(address), method: String(init.method || 'GET').toUpperCase(), headers, body: body || undefined }));
    waiting.set(id, { resolve, reject });
  });

  // ---- iolocal --------------------------------------------------------------------------

  const handlers = {};
  const tell = (name, value) => { if (handlers[name]) handlers[name](value); };
  const canvas = (ops) => ({
    text(text, x, y, o = {}) { ops.push(['text', String(text), x, y, o.size, o.align, o.tone]); return this; },
    number(text, x, y, o = {}) { ops.push(['number', String(text), x, y, o.height, o.align, o.tone]); return this; },
    line(x0, y0, x1, y1, o = {}) { ops.push(['line', x0, y0, x1, y1, o.width, o.tone]); return this; },
    rect(x, y, w, h, o = {}) { ops.push(['rect', x, y, w, h, o.radius, o.width, o.tone]); return this; },
    arc(cx, cy, r, start, sweep, o = {}) { ops.push(['arc', cx, cy, r, start, sweep, o.width, o.tone]); return this; },
    circle(cx, cy, r, o = {}) { ops.push(['arc', cx, cy, r, 0, 360, o.width, o.tone]); return this; },
    dot(cx, cy, r, o = {}) { ops.push(['dot', cx, cy, r, o.tone]); return this; },
    icon(name, cx, cy, o = {}) { ops.push(['icon', String(name), cx, cy, o.size, o.tone]); return this; },
    bitmap(pixels, x, y, w, h, o = {}) { ops.push(['bitmap', Array.from(pixels), x, y, w, h, o.bits, o.tone]); return this; },
    clip(x, y, w, h) { ops.push(['clip', x, y, w, h]); return this; },
    unclip() { ops.push(['unclip']); return this; },
    brackets(x, y, w, h, o = {}) { ops.push(['brackets', x, y, w, h, o.tone]); return this; },
  });
  const draw = (paint) => {
    const ops = [];
    paint(canvas(ops));
    call('draw', stringify(ops));
  };
  const measure = (text, size) => Number(call('measure', text, size === undefined ? 19 : size));
  const wrap = (text, width, o = {}) =>
    parse(call('wrap', stringify({ text: String(text), width: Number(width), size: o.size || 19, lines: o.lines || 8 })));
  const iolocal = {
    version: 1, width: 540, height: 220, app: { id: meta.id, name: meta.name, version: meta.version },
    on(name, work) {
      if (!['turn', 'press', 'pause', 'resume', 'stop'].includes(name)) throw new Error('There is no event "' + name + '".');
      handlers[name] = work;
    },
    draw, measure, wrap,
    close() { call('close'); },
  };
  if (reach) iolocal.fetch = reach;
  if (meta.calendar) {
    iolocal.calendar = { next: (count) => parse(call('calendar', '', count === undefined ? 3 : count)).map((e) => ({ title: e.title, start: new Date(e.start), end: new Date(e.end) })) };
  }
  G.iolocal = Object.freeze(iolocal);

  // ---- rapp -----------------------------------------------------------------------------
  // Only what could be read off an app built with RayNeo's tools. Everything else is absent,
  // so an app that needs it stops with the name of what is missing.

  const STATE = Symbol('state');
  let screen = null, stale = false;
  const refresh = () => {
    if (stale || !screen) return;
    stale = true;
    Promise.resolve().then(() => { stale = false; paintScreen(); }).catch((error) => { call('crash', words(error)); });
  };
  const state = (first) => {
    const box = { [STATE]: first, set(value) { if (box[STATE] !== value) { box[STATE] = value; refresh(); } } };
    return box;
  };
  const now = (value) => (value !== null && typeof value === 'object' && STATE in value ? value[STATE] : value);
  const px = (value, otherwise) => { const n = Number(now(value)); return value === undefined || !Number.isFinite(n) ? otherwise : n; };

  let into = null;
  const element = (kind, more) => {
    const e = { kind, styles: {}, children: [], ...more, style(styles) { Object.assign(e.styles, styles); return e; } };
    if (!into) throw new Error(kind + ' was used outside buildContent().');
    into.push(e);
    return e;
  };
  const Column = (options, content) => {
    const e = element('Column', { options: options || {} });
    if (typeof content === 'function') {
      const outer = into;
      into = e.children;
      try { content(); } finally { into = outer; }
    }
    return e;
  };
  const Text = (options) => element('Text', { options: typeof options === 'object' && options !== null && !(STATE in options) ? options : { str: options } });
  const Space = (size) => element('Space', { size });
  const withUIConfigure = (component, args, configure) => {
    if (typeof component !== 'function') throw new Error('This app uses a part of rapp that Lens does not have.');
    const e = component(...args);
    if (typeof configure === 'function') configure(e);
    return e;
  };

  // A colour's lightness decides which of the four tones it becomes.
  const tone = (colour) => {
    const c = now(colour);
    if (typeof c !== 'number') return 'text';
    const light = (0.299 * (c >> 16 & 255) + 0.587 * (c >> 8 & 255) + 0.114 * (c & 255)) / 255;
    return light > 0.8 ? 'peak' : light > 0.45 ? 'text' : light > 0.2 ? 'quiet' : 'trace';
  };
  const lineHeight = (size) => size * 1.25;
  // Puts an element at (x, y) no wider than `room`; returns how tall it is.
  const place = (c, e, x, y, room) => {
    if (e.kind === 'Space') return px(e.size, 0);
    const s = e.styles, pad = px(s.padding, 0), width = Math.min(room, px(s.width, room));
    let used = pad;
    if (e.kind === 'Column') {
      for (const child of e.children) used += place(c, child, x + pad, y + used, width - 2 * pad);
    } else {
      const wanted = px(s.fontSize, 18), size = [16, 19, 22].reduce((a, b) => (Math.abs(b - wanted) < Math.abs(a - wanted) ? b : a));
      const fits = s.height === undefined ? 8 : Math.max(1, Math.floor((px(s.height, 0) - 2 * pad) / lineHeight(size)));
      const text = String(now(e.options.str) ?? '');
      const lines = text === '' ? [] : wrap(text, width - 2 * pad, { size, lines: Math.min(fits, px(e.options.maxLines, 8)) });
      for (const line of lines) {
        if (line !== '') c.text(line, x + pad, y + used + lineHeight(size) / 2, { size, tone: tone(s.textColor) });
        used += lineHeight(size);
      }
    }
    return px(s.height, used + pad);
  };
  const paintScreen = () => {
    if (screen) draw((c) => { let y = 0; for (const e of screen.root) y += place(c, e, 0, y, 540); });
  };

  class InputEvent {}
  class KeyEvent extends InputEvent {
    constructor(code, key) { super(); this.code = code; this.key = key; this.repeat = false; }
  }
  class UIScene {
    onCreate() {}
    onResize(_size) {}
    onInputEvent(_event) {}
    buildContent() {}
  }
  const appContext = {
    runScene(Scene) {
      const scene = new Scene();
      scene.onCreate();
      scene.onResize({ width: 540, height: 220 });
      const root = [];
      into = root;
      try { scene.buildContent(); } finally { into = null; }
      screen = { scene, root };
      paintScreen();
    },
  };
  const key = (code, name) => { if (screen) screen.scene.onInputEvent(new KeyEvent(code, name)); };
  const rapp = {
    appContext, UIScene, InputEvent, KeyEvent, Column, Text, Space, state, withUIConfigure,
    timers: { setInterval: G.setInterval, clearInterval: G.clearInterval },
    reportCrash(error) { call('crash', words(error)); },
  };
  if (reach) rapp.fetch = reach;
  // What an app looks for here and does not find is told to Lens, to name it if the app fails.
  G.rapp = new Proxy(rapp, { get(from, name) {
    if (!(name in from) && typeof name === 'string') call('missing', name.slice(0, 40));
    return from[name];
  } });
  G.__appRuntimeMeta = { argv: [] };

  // ---- What Lens calls ------------------------------------------------------------------

  return {
    turn(steps) {
      tell('turn', steps);
      for (let i = 0; i < Math.min(10, Math.abs(steps)); i++) steps > 0 ? key(22, 'ArrowRight') : key(21, 'ArrowLeft');
    },
    press() { tell('press'); key(23, 'Enter'); },
    pause() { tell('pause'); },
    resume() { tell('resume'); },
    stop() { tell('stop'); },
    fire(id) {
      const timer = running.get(id);
      if (!timer) return;
      if (timer.repeat) call('timer', id, timer.wait); else running.delete(id);
      timer.work();
    },
    settle(id, text) {
      const request = waiting.get(id);
      if (!request) return;
      waiting.delete(id);
      const answer = parse(text);
      if (answer.error !== undefined) return request.reject(new Error(answer.error));
      request.resolve({
        ok: answer.status >= 200 && answer.status < 300, status: answer.status,
        headers: { get: (name) => answer.headers[String(name).toLowerCase()] ?? null },
        text: async () => answer.body, json: async () => parse(answer.body),
      });
    },
  };
})
"""#
}
