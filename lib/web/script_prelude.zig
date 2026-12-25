//! The web platform's smaller APIs, written in the language they serve:
//! a prelude the bindings run at a page's start, after the interfaces
//! the table installs. Each is defined only when the table did not
//! define it, so a native version can take over any of them. What is
//! here answers what real sites' scripts reached for first
//! (2026-09-28): `URL` and `URLSearchParams` over the native parser,
//! `performance`, base64, text encoding, `Headers`/`Request`/
//! `Response`, `AbortController`, `Blob`/`File`/`FormData`,
//! `DOMParser`, `XMLSerializer`, the observers for a frame's window (the page's own has
//! the real ones, `observers.zig`; a frame is not laid out, so nothing in
//! it is in view and nothing has a size), `crypto`, a `WebSocket` and a
//! `Worker` that
//! never come up, `Image`/`Audio`/`Option`, `CSS`, `screen`, the
//! navigator's and the document's remaining members (`cookie` as an
//! in-memory jar, `currentScript`, `fonts`), `Element.animate`, and
//! an `Intl` that formats plainly.
const std = @import("std");

pub const source =
    \\(function () {
    \\  var g = window;
    \\  var def = function (o, k, v) { Object.defineProperty(o, k, { value: v, writable: true, configurable: true, enumerable: false }); };
    \\  var miss = function (k) { return typeof g[k] === 'undefined'; };
    \\  // The larger APIs (`script_lazy.zig`) come in on first touch: a
    \\  // getter on the global for each name a chunk defines, a stand-in on
    \\  // a prototype for each method, and the first use runs the chunk
    \\  // once in this realm (`__lazy`), which puts the real ones in place.
    \\  var lz = [];
    \\  var lazy = function (i) { if (lz[i] === undefined) { lz[i] = null; lz[i] = __lazy(i)(g) || {}; } return lz[i]; };
    \\  var lazyGlobal = function (i, names) { names.forEach(function (n) { if (!miss(n)) return; Object.defineProperty(g, n, { configurable: true, enumerable: false, get: function () { lazy(i); var d = Object.getOwnPropertyDescriptor(g, n); return d && 'value' in d ? d.value : undefined; }, set: function (v) { def(g, n, v); } }); }); };
    \\  var lazyMethod = function (i, P, names) { names.forEach(function (k) { if (k in P) return; var stub = function () { lazy(i); var f = P[k]; if (f === stub) throw new TypeError(k + ' is not available'); return f.apply(this, arguments); }; def(P, k, stub); }); };
    \\  var lazyGetter = function (i, P, k) { if (k in P) return; var stub = function () { lazy(i); var d = Object.getOwnPropertyDescriptor(P, k); if (!d || d.get === stub) throw new TypeError(k + ' is not available'); return d.get.call(this); }; Object.defineProperty(P, k, { configurable: true, enumerable: true, get: stub }); };
    \\  // The console's other members (Console §1): counters and timers by
    \\  // label, a table and a directory as the value logged, a trace with
    \\  // the stack's frames, groups as their label. None of them throws.
    \\  (function (c) {
    \\    var counts = {}, timers = {}, lab = function (l) { return l === undefined ? 'default' : String(l); };
    \\    def(c, 'count', function count(l) { l = lab(l); counts[l] = (counts[l] || 0) + 1; c.log(l + ': ' + counts[l]); });
    \\    def(c, 'countReset', function countReset(l) { counts[lab(l)] = 0; });
    \\    def(c, 'time', function time(l) { timers[lab(l)] = performance.now(); });
    \\    var since = function (l, end, rest) { l = lab(l); if (timers[l] === undefined) { c.warn("Timer '" + l + "' does not exist"); return; } c.log.apply(c, [l + ': ' + (performance.now() - timers[l]).toFixed(3) + ' ms'].concat(rest)); if (end) delete timers[l]; };
    \\    def(c, 'timeEnd', function timeEnd(l) { since(l, true, []); });
    \\    def(c, 'timeLog', function timeLog(l) { since(l, false, Array.prototype.slice.call(arguments, 1)); });
    \\    def(c, 'table', function table(d) { c.log(d); });
    \\    def(c, 'dir', function dir(d) { c.log('%o', d); });
    \\    def(c, 'dirxml', function dirxml() { c.log.apply(c, arguments); });
    \\    def(c, 'group', function group() { if (arguments.length) c.log.apply(c, arguments); });
    \\    def(c, 'groupCollapsed', function groupCollapsed() { if (arguments.length) c.log.apply(c, arguments); });
    \\    def(c, 'trace', function trace() { var st = (new Error().stack || '').split('\n').slice(2, 6).join('\n'); c.log.apply(c, ['Trace:'].concat(Array.prototype.slice.call(arguments), st ? ['\n' + st] : [])); });
    \\    ['timeStamp', 'profile', 'profileEnd', 'clear'].forEach(function (k) { if (!c[k]) def(c, k, function () {}); });
    \\  })(console);
    \\  // Attribute nodes and NamedNodeMap (chunk 1).
    \\  lazyGlobal(1, ['Attr', 'NamedNodeMap']);
    \\  lazyGetter(1, Element.prototype, 'attributes');
    \\  lazyMethod(1, Element.prototype, ['getAttributeNode', 'getAttributeNodeNS', 'setAttributeNode', 'setAttributeNodeNS', 'removeAttributeNode']);
    \\  lazyMethod(1, Document.prototype, ['createAttribute', 'createAttributeNS']);
    \\  // Intl in English (chunk 2), and the language's locale methods through it.
    \\  lazyGlobal(2, ['Intl']);
    \\  var lazyOverride = function (i, P, k) { var stub = function () { lazy(i); var f = P[k]; if (f === stub) throw new TypeError(k + ' is not available'); return f.apply(this, arguments); }; def(P, k, stub); };
    \\  lazyOverride(2, Number.prototype, 'toLocaleString');
    \\  ['toLocaleString', 'toLocaleDateString', 'toLocaleTimeString'].forEach(function (k) { lazyOverride(2, Date.prototype, k); });
    \\  // The Streams Standard (chunk 0), and the compression streams over
    \\  // std's flate (`__flate`), which the chunk defines when it finds these.
    \\  def(g, '__inflate', function (u8, f) { return __u8(__flate(u8, f)); });
    \\  lazyGlobal(0, ['ReadableStream', 'ReadableStreamDefaultReader', 'ReadableStreamDefaultController', 'ReadableStreamBYOBReader', 'ReadableByteStreamController', 'ReadableStreamBYOBRequest', 'WritableStream', 'WritableStreamDefaultWriter', 'WritableStreamDefaultController', 'TransformStream', 'TransformStreamDefaultController', 'ByteLengthQueuingStrategy', 'CountQueuingStrategy', 'TextEncoderStream', 'TextDecoderStream', 'DecompressionStream']);
    \\  // performance: a monotonic clock from the page's start.
    \\  if (miss('performance')) {
    \\    var t0 = __perfNow();
    \\    var perf = { timeOrigin: t0, now: function () { return __perfNow() - t0; }, mark: function () {}, measure: function () {}, clearMarks: function () {}, clearMeasures: function () {}, clearResourceTimings: function () {}, setResourceTimingBufferSize: function () {}, getEntries: function () { return []; }, getEntriesByType: function () { return []; }, getEntriesByName: function () { return []; }, timing: { navigationStart: t0, domLoading: t0, domInteractive: t0, domContentLoadedEventStart: t0, domContentLoadedEventEnd: t0, domComplete: t0, loadEventStart: t0, loadEventEnd: t0, responseStart: t0, responseEnd: t0, fetchStart: t0, requestStart: t0 }, navigation: { type: 0, redirectCount: 0 }, addEventListener: function () {}, removeEventListener: function () {}, toJSON: function () { return {}; } };
    \\    def(g, 'performance', perf);
    \\  }
    \\  // URL and URLSearchParams over the native parser.
    \\  if (miss('URLSearchParams')) {
    \\    var dec = function (s) { try { return decodeURIComponent(s.replace(/\+/g, ' ')); } catch (e) { return s; } };
    \\    var enc = function (s) { return encodeURIComponent(s).replace(/%20/g, '+'); };
    \\    var USP = function URLSearchParams(init) {
    \\      this._l = []; this._url = null;
    \\      if (init instanceof USP) this._l = init._l.map(function (e) { return [e[0], e[1]]; });
    \\      else if (typeof init === 'string') { if (init[0] === '?') init = init.slice(1); if (init) init.split('&').forEach(function (p) { if (!p) return; var i = p.indexOf('='); this._l.push([dec(i < 0 ? p : p.slice(0, i)), i < 0 ? '' : dec(p.slice(i + 1))]); }, this); }
    \\      else if (init && typeof init === 'object') { if (typeof init[Symbol.iterator] === 'function') { for (var e of init) this._l.push([String(e[0]), String(e[1])]); } else { for (var k in init) this._l.push([k, String(init[k])]); } }
    \\    };
    \\    USP.prototype = {
    \\      constructor: USP,
    \\      append: function (k, v) { this._l.push([String(k), String(v)]); this._u(); },
    \\      'delete': function (k, v) { k = String(k); this._l = this._l.filter(function (e) { return e[0] !== k || (v !== undefined && e[1] !== String(v)); }); this._u(); },
    \\      get: function (k) { k = String(k); for (var i = 0; i < this._l.length; i++) if (this._l[i][0] === k) return this._l[i][1]; return null; },
    \\      getAll: function (k) { k = String(k); return this._l.filter(function (e) { return e[0] === k; }).map(function (e) { return e[1]; }); },
    \\      has: function (k, v) { k = String(k); return this._l.some(function (e) { return e[0] === k && (v === undefined || e[1] === String(v)); }); },
    \\      set: function (k, v) { k = String(k); v = String(v); var i = -1; for (var j = 0; j < this._l.length; j++) if (this._l[j][0] === k) { i = j; break; } if (i < 0) this._l.push([k, v]); else { this._l[i][1] = v; this._l = this._l.filter(function (e, j) { return j <= i || e[0] !== k; }); } this._u(); },
    \\      sort: function () { this._l.sort(function (a, b) { return a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0; }); this._u(); },
    \\      forEach: function (f, t) { this._l.forEach(function (e) { f.call(t, e[1], e[0], this); }, this); },
    \\      keys: function () { return this._l.map(function (e) { return e[0]; })[Symbol.iterator](); },
    \\      values: function () { return this._l.map(function (e) { return e[1]; })[Symbol.iterator](); },
    \\      entries: function () { return this._l.map(function (e) { return [e[0], e[1]]; })[Symbol.iterator](); },
    \\      toString: function () { return this._l.map(function (e) { return enc(e[0]) + '=' + enc(e[1]); }).join('&'); },
    \\      _u: function () { if (this._url) this._url._setSearch(this.toString()); }
    \\    };
    \\    Object.defineProperty(USP.prototype, 'size', { get: function () { return this._l.length; } });
    \\    USP.prototype[Symbol.iterator] = USP.prototype.entries;
    \\    Object.defineProperty(USP.prototype, Symbol.toStringTag, { value: 'URLSearchParams' });
    \\    def(g, 'URLSearchParams', USP);
    \\    var URLC = function URL(input, base) {
    \\      var c = __urlParse(String(input), base === undefined ? undefined : String(base));
    \\      if (!c) throw new TypeError("Failed to construct 'URL': Invalid URL: " + input);
    \\      this._c = c; this._sp = null;
    \\    };
    \\    var parts = ['href', 'protocol', 'username', 'password', 'host', 'hostname', 'port', 'pathname', 'search', 'hash', 'origin'];
    \\    URLC.prototype._rebuild = function (patch) {
    \\      var c = Object.assign({}, this._c, patch);
    \\      if (patch.hostname !== undefined || patch.port !== undefined) c.host = c.hostname + (c.port ? ':' + c.port : '');
    \\      if (patch.host !== undefined) { var i = c.host.lastIndexOf(':'); c.hostname = i < 0 ? c.host : c.host.slice(0, i); c.port = i < 0 ? '' : c.host.slice(i + 1); }
    \\      if (c.search && c.search[0] !== '?') c.search = '?' + c.search;
    \\      if (c.hash && c.hash[0] !== '#') c.hash = '#' + c.hash;
    \\      if (c.pathname && c.pathname[0] !== '/' && c.host) c.pathname = '/' + c.pathname;
    \\      if (c.protocol && c.protocol[c.protocol.length - 1] !== ':') c.protocol = c.protocol + ':';
    \\      var auth = c.username ? c.username + (c.password ? ':' + c.password : '') + '@' : '';
    \\      var href = c.protocol + (c.host || c.protocol === 'file:' ? '//' + auth + c.host : '') + c.pathname + c.search + c.hash;
    \\      var n = __urlParse(href, undefined);
    \\      if (n) this._c = n;
    \\    };
    \\    parts.forEach(function (k) {
    \\      Object.defineProperty(URLC.prototype, k, { enumerable: true, configurable: true, get: function () { return this._c[k]; }, set: function (v) { if (k === 'origin') return; var patch = {}; patch[k] = String(v); if (k === 'href') { var n = __urlParse(String(v), undefined); if (!n) throw new TypeError('Invalid URL'); this._c = n; this._sp = null; return; } this._rebuild(patch); if (k === 'search' && this._sp) { this._sp._url = null; this._sp = null; } } });
    \\    });
    \\    Object.defineProperty(URLC.prototype, 'searchParams', { get: function () { if (!this._sp) { this._sp = new USP(this._c.search); this._sp._url = this; } return this._sp; } });
    \\    URLC.prototype._setSearch = function (q) { this._rebuild({ search: q ? '?' + q : '' }); };
    \\    URLC.prototype.toString = function () { return this._c.href; };
    \\    URLC.prototype.toJSON = function () { return this._c.href; };
    \\    Object.defineProperty(URLC.prototype, Symbol.toStringTag, { value: 'URL' });
    \\    URLC.canParse = function (u, b) { return !!__urlParse(String(u), b === undefined ? undefined : String(b)); };
    \\    URLC.parse = function (u, b) { try { return new URLC(u, b); } catch (e) { return null; } };
    \\    // A blob: URL names its Blob until revoked (File API §8). The engine reads `__blobs` when a
    \\    // script's src or an import names one (`Page.blobText`).
    \\    var blobs = 0, blobReg = Object.create(null);
    \\    def(g, '__blobs', blobReg);
    \\    URLC.createObjectURL = function (b) { if (!b || typeof b._p !== 'string') throw new TypeError("Failed to execute 'createObjectURL': the argument is not a Blob"); var u = 'blob:' + location.origin + '/' + (++blobs); blobReg[u] = b; return u; };
    \\    URLC.revokeObjectURL = function (u) { delete blobReg[String(u)]; };
    \\    def(g, 'URL', URLC);
    \\    def(g, 'webkitURL', URLC);
    \\  }
    \\  // base64
    \\  if (miss('btoa')) {
    \\    var B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    \\    def(g, 'btoa', function (s) { s = String(s); var out = ''; for (var i = 0; i < s.length; i += 3) { var a = s.charCodeAt(i), b = s.charCodeAt(i + 1), c = s.charCodeAt(i + 2); if (a > 255 || b > 255 || c > 255) throw new Error('InvalidCharacterError'); var n = (a << 16) | ((b || 0) << 8) | (c || 0); out += B64[n >> 18] + B64[(n >> 12) & 63] + (isNaN(b) ? '=' : B64[(n >> 6) & 63]) + (isNaN(c) ? '=' : B64[n & 63]); } return out; });
    \\    def(g, 'atob', function (s) { s = String(s).replace(/[\s=]/g, ''); var out = '', bits = 0, acc = 0; for (var i = 0; i < s.length; i++) { var v = B64.indexOf(s[i]); if (v < 0) throw new Error('InvalidCharacterError'); acc = (acc << 6) | v; bits += 6; if (bits >= 8) { bits -= 8; out += String.fromCharCode((acc >> bits) & 255); } } return out; });
    \\  }
    \\  // text encoding (UTF-8)
    \\  if (miss('TextEncoder')) {
    \\    var TE = function TextEncoder() { this.encoding = 'utf-8'; };
    \\    // The engine's encoder (`__utf8enc`; a lone surrogate is U+FFFD's
    \\    // bytes): this pushed each byte to an array (a 5.6 MB one for a 700 KB
    \\    // reply's Blob, 2026-12-19).
    \\    TE.prototype.encode = function (s) { return __utf8enc(s === undefined ? '' : String(s)); };
    \\    TE.prototype.encodeInto = function (s, a) { var b = this.encode(s); var n = Math.min(b.length, a.length); a.set(b.subarray(0, n)); return { read: s.length, written: n }; };
    \\    var TD = function TextDecoder(label, opts) { label = label === undefined ? 'utf-8' : String(label).trim().toLowerCase(); if (label === 'utf8' || label === 'unicode-1-1-utf-8') label = 'utf-8'; this.encoding = label; this.fatal = !!(opts && opts.fatal); this.ignoreBOM = !!(opts && opts.ignoreBOM); this._pend = null; this._mid = false; };
    \\    // Decoding is the engine's (`__utf8`, Encoding §4's UTF-8 decoder):
    \\    // a malformed sequence is U+FFFD, or a TypeError when `fatal`.
    \\    // A streaming decode (`{stream: true}`, Encoding §7.2's decode with
    \\    // its state kept) holds the bytes of a sequence the chunk did not
    \\    // finish for the next call (`__utf8tail`), and a BOM is read only at
    \\    // the stream's start: each chunk was decoded alone, so a character
    \\    // a network chunk cut in two became two U+FFFDs (2026-12-19).
    \\    TD.prototype.decode = function (buf, opts) { var stream = !!(opts && opts.stream); var b = buf === undefined || buf === null ? new Uint8Array(0) : buf instanceof ArrayBuffer ? new Uint8Array(buf) : ArrayBuffer.isView(buf) ? new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength) : null; if (!b) throw new TypeError("Failed to execute 'decode' on 'TextDecoder': The provided value is not of type '(ArrayBuffer or ArrayBufferView)'."); if (this._pend) { var j = new Uint8Array(this._pend.length + b.length); j.set(this._pend); j.set(b, this._pend.length); b = j; this._pend = null; } if (stream) { var k = __utf8tail(b); if (k) { this._pend = b.slice(b.length - k); b = b.subarray(0, b.length - k); } } if (!this.ignoreBOM && !this._mid && b.length >= 3 && b[0] === 0xef && b[1] === 0xbb && b[2] === 0xbf) b = b.subarray(3); this._mid = stream && (this._mid || b.length > 0 || this._pend !== null); if (b.length === 0) return ''; var t = __utf8(b, this.fatal); if (t === null) throw new TypeError("Failed to execute 'decode' on 'TextDecoder': The encoded data was not valid."); return t; };
    \\    def(g, 'TextEncoder', TE); def(g, 'TextDecoder', TD);
    \\  }
    \\  // custom elements: a registry that remembers definitions.
    \\  if (miss('customElements')) {
    \\    var reg = {}, waits = {};
    \\    def(g, 'customElements', { define: function (n, c) { if (reg[n]) throw new Error("NotSupportedError: '" + n + "' has already been defined"); reg[n] = c; if (waits[n]) { waits[n].forEach(function (r) { r(c); }); delete waits[n]; } }, get: function (n) { return reg[n]; }, getName: function (c) { for (var k in reg) if (reg[k] === c) return k; return null; }, whenDefined: function (n) { if (reg[n]) return Promise.resolve(reg[n]); return new Promise(function (r) { (waits[n] = waits[n] || []).push(r); }); }, upgrade: function () {} });
    \\  }
    \\  // Headers, Request, Response and fetch (Fetch §5, §6). A body is kept
    \\  // as it was given — a string, a byte string from the network, bytes,
    \\  // a Blob, a URLSearchParams, FormData or a ReadableStream — and read
    \\  // once: `text()`, `json()`, `arrayBuffer()`, `bytes()`, `blob()` and
    \\  // `formData()` read it whole; `body` is a ReadableStream of its bytes
    \\  // (made on first ask, from the streams chunk), and once a script has
    \\  // that stream the other readers read through it. A body from the
    \\  // network (`NB`) arrives a chunk at a time after the head: the
    \\  // whole-body readers resolve at its end, its stream takes each chunk
    \\  // as it comes (Fetch §4.6 "process response body"). A host that makes
    \\  // requests whole gives it at once (`__fetch`), as one chunk.
    \\  if (miss('Headers')) {
    \\    var H = function Headers(init) { this._m = []; if (init instanceof H) init._m.forEach(function (e) { this.append(e[0], e[1]); }, this); else if (init && typeof init[Symbol.iterator] === 'function') { for (var e of init) { e = Array.from(e); if (e.length !== 2) throw new TypeError("Failed to construct 'Headers': Invalid value"); this.append(e[0], e[1]); } } else if (init && typeof init === 'object') for (var k in init) this.append(k, init[k]); };
    \\    H.prototype = { constructor: H, append: function (k, v) { k = String(k).toLowerCase(); v = String(v).trim(); for (var i = 0; i < this._m.length; i++) if (this._m[i][0] === k) { this._m[i][1] += ', ' + v; return; } this._m.push([k, v]); }, set: function (k, v) { this['delete'](k); this._m.push([String(k).toLowerCase(), String(v).trim()]); }, get: function (k) { k = String(k).toLowerCase(); for (var i = 0; i < this._m.length; i++) if (this._m[i][0] === k) return this._m[i][1]; return null; }, has: function (k) { return this.get(k) !== null; }, 'delete': function (k) { k = String(k).toLowerCase(); this._m = this._m.filter(function (e) { return e[0] !== k; }); }, forEach: function (f, t) { this._m.slice().sort(function (a, b) { return a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0; }).forEach(function (e) { f.call(t, e[1], e[0], this); }, this); }, keys: function () { return this._s().map(function (e) { return e[0]; })[Symbol.iterator](); }, values: function () { return this._s().map(function (e) { return e[1]; })[Symbol.iterator](); }, entries: function () { return this._s().map(function (e) { return [e[0], e[1]]; })[Symbol.iterator](); }, getSetCookie: function () { return []; }, _s: function () { return this._m.slice().sort(function (a, b) { return a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0; }); } };
    \\    H.prototype[Symbol.iterator] = H.prototype.entries;
    \\    Object.defineProperty(H.prototype, Symbol.toStringTag, { value: 'Headers', configurable: true });
    \\    def(g, 'Headers', H);
    \\    var bodies = new WeakMap();
    \\    var enc = function (s) { return new g.TextEncoder().encode(s); };
    \\    var isStream = function (b) { return b && typeof g.ReadableStream === 'function' && b instanceof g.ReadableStream; };
    \\    // A body's bytes, read now from anything but a stream.
    \\    // A network body: chunks as they come (binary strings), its end, and
    \\    // who waits for it; `id` is the request's, for the host's line.
    \\    var NB = function (id) { this.id = id; this.parts = []; this.done = false; this.err = null; this.waits = []; this.ctl = null; };
    \\    NB.prototype.push = function (bin) { if (this.ctl) this.ctl.enqueue(__u8(bin)); else this.parts.push(bin); };
    \\    NB.prototype.close = function () { this.done = true; if (this.ctl) this.ctl.close(); this.flush(); };
    \\    NB.prototype.fail = function (e) { if (this.done) return; this.done = true; this.err = e; if (this.ctl) this.ctl.error(e); this.flush(); };
    \\    NB.prototype.flush = function () { var w = this.waits; this.waits = []; for (var i = 0; i < w.length; i++) w[i](); };
    \\    NB.prototype.whole = function (how) { var self = this; __netNote(this.id, 'read:' + how); return new Promise(function (res, rej) { var f = function () { if (self.err) rej(self.err); else res(self.parts.join('')); }; if (self.done) f(); else self.waits.push(f); }); };
    \\    NB.prototype.stream = function () { __netNote(this.id, 'read:a stream'); var h = lazy(0).fromSource(); for (var i = 0; i < this.parts.length; i++) h.enqueue(__u8(this.parts[i])); this.parts = []; if (this.done) { if (this.err) h.error(this.err); else h.close(); } else this.ctl = h; return h.stream; };
    \\    var bytesNow = function (b) {
    \\      if (b === null) return new Uint8Array(0);
    \\      if (b.nb !== undefined) throw new TypeError('the body is still arriving');
    \\      if (b.bin !== undefined) return __u8(b.bin);
    \\      if (typeof b === 'string') return enc(b);
    \\      if (b instanceof ArrayBuffer) return new Uint8Array(b.slice(0));
    \\      if (ArrayBuffer.isView(b)) return new Uint8Array(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength));
    \\      if (g.Blob && b instanceof g.Blob) return enc(b._p);
    \\      return enc(String(b));
    \\    };
    \\    var urlencoded = function (fd) { var u = new g.URLSearchParams(); fd.forEach(function (v, k) { u.append(k, typeof v === 'string' ? v : (v && v.name) || ''); }); return u.toString(); };
    \\    // A body as given (Fetch §5 "extract a body"), and its content type.
    \\    var extract = function (b) {
    \\      if (b === undefined || b === null) return { b: null, t: null };
    \\      if (typeof b === 'string') return { b: b, t: 'text/plain;charset=UTF-8' };
    \\      if (g.URLSearchParams && b instanceof g.URLSearchParams) return { b: b.toString(), t: 'application/x-www-form-urlencoded;charset=UTF-8' };
    \\      if (g.FormData && b instanceof g.FormData) return { b: urlencoded(b), t: 'application/x-www-form-urlencoded;charset=UTF-8' };
    \\      if (g.Blob && b instanceof g.Blob) return { b: b, t: b.type || null };
    \\      if (b instanceof ArrayBuffer || ArrayBuffer.isView(b) || isStream(b)) return { b: b, t: null };
    \\      return { b: String(b), t: 'text/plain;charset=UTF-8' };
    \\    };
    \\    var B = function (o) { var s = bodies.get(o); if (!s) throw new TypeError('Illegal invocation'); return s; };
    \\    var used = function (s) { return s.used || (isStream(s.b) && lazy(0).isDisturbed(s.b)); };
    \\    // The body's bytes, as a promise; marks it used.
    \\    var consume = function (o) {
    \\      var s = B(o);
    \\      if (used(s)) return Promise.reject(new TypeError('body stream already read'));
    \\      if (isStream(s.b) && lazy(0).isLocked(s.b)) return Promise.reject(new TypeError('body stream is locked'));
    \\      s.used = true;
    \\      if (isStream(s.b)) return lazy(0).readAll(s.b);
    \\      if (s.b !== null && s.b.nb !== undefined) return s.b.nb.whole('bytes').then(function (bin) { return __u8(bin); });
    \\      try { return Promise.resolve(bytesNow(s.b)); } catch (e) { return Promise.reject(e); }
    \\    };
    \\    var Body = {
    \\      text: function text() { var s = B(this); if (!used(s) && s.b !== null && !isStream(s.b) && (typeof s.b === 'string' || s.b.bin !== undefined)) { s.used = true; return Promise.resolve(typeof s.b === 'string' ? s.b : __utf8(s.b.bin)); } if (!used(s) && s.b !== null && s.b.nb !== undefined) { s.used = true; return s.b.nb.whole('text').then(function (bin) { return __utf8(bin); }); } return consume(this).then(function (u) { return __utf8(u); }); },
    \\      json: function json() { var s = B(this), nb = s.b !== null && s.b.nb !== undefined ? s.b.nb : null, ct = this.headers.get('content-type') || ''; if (nb && !used(s)) { s.used = true; return nb.whole('json').then(function (bin) { try { return JSON.parse(__utf8(bin)); } catch (e) { __netNote(nb.id, 'json: the body (' + (ct || 'no type') + ', ' + bin.length + ' bytes) is not JSON: ' + e.message); throw e; } }); } return this.text().then(function (t) { return JSON.parse(t); }); },
    \\      arrayBuffer: function arrayBuffer() { return consume(this).then(function (u) { return u.buffer.byteLength === u.byteLength ? u.buffer : u.buffer.slice(u.byteOffset, u.byteOffset + u.byteLength); }); },
    \\      bytes: function bytes() { return consume(this); },
    \\      blob: function blob() { var t = this.headers.get('content-type') || ''; return this.text().then(function (x) { return new g.Blob([x], { type: t }); }); },
    \\      formData: function formData() { var t = this.headers.get('content-type') || ''; return this.text().then(function (x) { if (t.indexOf('application/x-www-form-urlencoded') < 0) throw new TypeError("Failed to execute 'formData': only url-encoded bodies are read here"); var fd = new g.FormData(); new g.URLSearchParams(x).forEach(function (v, k) { fd.append(k, v); }); return fd; }); }
    \\    };
    \\    var bodyProps = function (P) {
    \\      Object.keys(Body).forEach(function (k) { def(P, k, Body[k]); });
    \\      Object.defineProperty(P, 'body', { configurable: true, enumerable: true, get: function () { var s = B(this); if (s.b === null) return null; if (!isStream(s.b)) { if (s.b.nb !== undefined && !s.used) { s.b = s.b.nb.stream(); return s.b; } var u = s.used || s.b.nb !== undefined ? new Uint8Array(0) : bytesNow(s.b); s.b = lazy(0).fromBytes(u); if (s.used) lazy(0).readAll(s.b).catch(function () {}); } return s.b; } });
    \\      Object.defineProperty(P, 'bodyUsed', { configurable: true, enumerable: true, get: function () { return used(B(this)); } });
    \\    };
    \\    var tee = function (s) { if (s.b !== null && s.b.nb !== undefined) s.b = s.b.nb.stream(); if (!isStream(s.b)) return s.b; var two = s.b.tee(); s.b = two[0]; return two[1]; };
    \\    var Rq = function Request(input, init) {
    \\      if (!(this instanceof Rq)) throw new TypeError("Failed to construct 'Request': Please use the 'new' operator");
    \\      init = init || {};
    \\      var from = input instanceof Rq ? input : null;
    \\      this.url = from ? from.url : new g.URL(String(input), location.href).href;
    \\      this.method = String(init.method || (from ? from.method : 'GET')).toUpperCase();
    \\      this.headers = new H(init.headers || (from ? from.headers : undefined));
    \\      var x = init.body !== undefined ? extract(init.body) : { b: from ? tee(B(from)) : null, t: null };
    \\      if (x.b !== null && (this.method === 'GET' || this.method === 'HEAD')) throw new TypeError("Failed to construct 'Request': Request with GET/HEAD method cannot have body.");
    \\      if (x.t && !this.headers.has('content-type')) this.headers.set('content-type', x.t);
    \\      bodies.set(this, { b: x.b, used: false });
    \\      this.credentials = init.credentials || (from ? from.credentials : 'same-origin'); this.mode = init.mode || (from ? from.mode : 'cors'); this.cache = init.cache || 'default'; this.redirect = init.redirect || 'follow'; this.referrer = 'about:client'; this.referrerPolicy = ''; this.integrity = ''; this.keepalive = !!init.keepalive; this.destination = '';
    \\      this.signal = init.signal || (from ? from.signal : (g.AbortController ? new g.AbortController().signal : null));
    \\    };
    \\    bodyProps(Rq.prototype);
    \\    def(Rq.prototype, 'clone', function clone() { var s = B(this); if (used(s)) throw new TypeError("Failed to execute 'clone' on 'Request': Request body is already used"); return new Rq(this, { body: s.b === null ? undefined : tee(s), method: this.method }); });
    \\    Object.defineProperty(Rq.prototype, Symbol.toStringTag, { value: 'Request', configurable: true });
    \\    def(g, 'Request', Rq);
    \\    var Rs = function Response(body, init) {
    \\      if (!(this instanceof Rs)) throw new TypeError("Failed to construct 'Response': Please use the 'new' operator");
    \\      init = init || {};
    \\      var st = init.status === undefined ? 200 : init.status | 0;
    \\      if (st < 200 || st > 599) throw new RangeError("Failed to construct 'Response': The status provided (" + st + ") is outside the range [200, 599].");
    \\      var x = extract(body);
    \\      if (x.b !== null && (st === 204 || st === 205 || st === 304)) throw new TypeError("Failed to construct 'Response': Response with null body status cannot have body");
    \\      this.status = st; this.ok = st >= 200 && st < 300; this.statusText = init.statusText === undefined ? '' : String(init.statusText);
    \\      this.headers = new H(init.headers);
    \\      if (x.t && !this.headers.has('content-type')) this.headers.set('content-type', x.t);
    \\      this.type = 'default'; this.url = ''; this.redirected = false;
    \\      bodies.set(this, { b: x.b, used: false });
    \\    };
    \\    bodyProps(Rs.prototype);
    \\    def(Rs.prototype, 'clone', function clone() { var s = B(this); if (used(s)) throw new TypeError("Failed to execute 'clone' on 'Response': Response body is already used"); var r = Object.create(Rs.prototype); r.status = this.status; r.ok = this.ok; r.statusText = this.statusText; r.headers = new H(this.headers); r.type = this.type; r.url = this.url; r.redirected = this.redirected; bodies.set(r, { b: tee(s), used: false }); return r; });
    \\    Object.defineProperty(Rs.prototype, Symbol.toStringTag, { value: 'Response', configurable: true });
    \\    Rs.error = function () { var r = Object.create(Rs.prototype); r.status = 0; r.ok = false; r.statusText = ''; r.headers = new H(); r.type = 'error'; r.url = ''; r.redirected = false; bodies.set(r, { b: null, used: false }); return r; };
    \\    Rs.json = function (d, init) { var r = new Rs(JSON.stringify(d), init); r.headers.set('content-type', 'application/json'); return r; };
    \\    Rs.redirect = function (u, s) { s = s === undefined ? 302 : s; if ([301, 302, 303, 307, 308].indexOf(s) < 0) throw new RangeError('Invalid status code'); var r = new Rs(null, { status: s }); r.headers.set('location', new g.URL(String(u), location.href).href); return r; };
    \\    def(g, 'Response', Rs);
    \\    var abortReason = function (sig) { return sig.reason !== undefined ? sig.reason : new DOMException('signal is aborted without reason', 'AbortError'); };
    \\    // The page host's answers to the requests a script started without
    \\    // waiting, by id: a head, a chunk, the end (`Page.netDeliver`).
    \\    var sinks = {};
    \\    var hdrLines = function (m) { return m.map(function (e) { return e[0] + ': ' + e[1]; }).join('\r\n'); };
    \\    // A response's headers as the host let them through ("name: value"
    \\    // lines; Fetch §4.1 step 14's filtered response): all of a
    \\    // same-origin answer's but its cookies, a cross-origin one's
    \\    // safelisted and exposed ones. The type alone from a host that
    \\    // sends none.
    \\    var respHeaders = function (type, lines) { var h = new H(); if (lines) lines.split('\r\n').forEach(function (l) { var i = l.indexOf(':'); if (i > 0) h.append(l.slice(0, i), l.slice(i + 1)); }); if (type && !h.has('content-type')) h.append('content-type', type); return h; };
    \\    def(g, '__netDeliver', function (id, k, a, b, c, d, e, f) { var s = sinks[id]; if (!s) return; if (k === 0) s.head(a, b, c, d, e, f); else if (k === 1) s.chunk(a); else { delete sinks[id]; s.end(a); } });
    \\    // A consumer of a fetch's response that throws (`then`'s callback)
    \\    // is said in the host's line for the request: a page that swallows
    \\    // the rejection otherwise leaves no trace of it.
    \\    var watchThen = function (pr, id) { var then = pr.then; def(pr, 'then', function (f, r) { return then.call(this, typeof f === 'function' ? function (v) { try { return f(v); } catch (e) { __netNote(id, 'threw: ' + (e && e.message !== undefined ? e.message : String(e))); throw e; } } : f, r); }); return pr; };
    \\    // fetch (Fetch §5.6): the request goes out through the page host
    \\    // without waiting (`__netStart`): the promise resolves with the
    \\    // head, the body follows (`NB`); a signal aborts it while it is on
    \\    // its way (Fetch §5.6 step 11, "abort the fetch() call"). A host that
    \\    // makes requests whole: at once, through `__fetch`.
    \\    def(g, 'fetch', function fetch(input, init) {
    \\      var id = -1;
    \\      var pr = new Promise(function (resolve, reject) {
    \\        var rq = new Rq(input, init);
    \\        if (rq.signal && rq.signal.aborted) { reject(abortReason(rq.signal)); return; }
    \\        var s = B(rq), body;
    \\        if (s.b === null) body = undefined;
    \\        else if (typeof s.b === 'string') body = s.b;
    \\        else if (isStream(s.b)) { reject(new TypeError('fetch: a stream as a request body is not sent from this page')); return; }
    \\        else body = __utf8(bytesNow(s.b));
    \\        var nb = null, over = false;
    \\        // The script's own headers go with it (an `Accept` a server
    \\        // chooses its answer's type by); the host keeps what a page may set.
    \\        id = __netStart(rq.url, rq.method, body, (rq.keepalive ? 1 : 0) | (rq.credentials === 'omit' ? 4 : rq.credentials === 'include' ? 8 : 0) | (rq.mode === 'no-cors' ? 16 : 0), hdrLines(rq.headers._m));
    \\        if (id >= 0) {
    \\          sinks[id] = {
    \\            head: function (st, url, redirected, type, lines, opaque) {
    \\              var res = Object.create(Rs.prototype);
    \\              // An opaque answer (a no-cors request's cross-origin one,
    \\              // Fetch §3.1.4): it came, and nothing more is known.
    \\              if (opaque) { res.status = 0; res.ok = false; res.statusText = ''; res.headers = new H(); res.type = 'opaque'; res.url = ''; res.redirected = false; bodies.set(res, { b: null, used: false }); resolve(res); return; }
    \\              res.status = st; res.ok = st >= 200 && st < 300; res.statusText = stText[st] || ''; res.headers = respHeaders(type, lines);
    \\              res.type = 'basic'; res.url = url; res.redirected = redirected;
    \\              nb = new NB(id);
    \\              bodies.set(res, { b: rq.method === 'HEAD' || st === 204 || st === 304 ? null : { nb: nb }, used: false });
    \\              resolve(res);
    \\            },
    \\            chunk: function (bin) { if (nb) nb.push(bin); },
    \\            end: function (err) { over = true; if (!err) { if (nb) nb.close(); return; } var e = new TypeError('Failed to fetch: ' + err); if (nb) nb.fail(e); else reject(e); }
    \\          };
    \\          if (rq.signal) rq.signal.addEventListener('abort', function () { if (over) return; over = true; delete sinks[id]; __netAbort(id); var r = abortReason(rq.signal); if (nb) nb.fail(r); else reject(r); });
    \\          return;
    \\        }
    \\        var r = __fetch(rq.url, rq.method, body);
    \\        var res = Object.create(Rs.prototype);
    \\        res.status = r.status; res.ok = r.status >= 200 && r.status < 300; res.statusText = r.statusText; res.headers = new H(r.type ? { 'content-type': r.type } : undefined);
    \\        res.type = 'basic'; res.url = r.url; res.redirected = r.redirected;
    \\        bodies.set(res, { b: rq.method === 'HEAD' || r.status === 204 || r.status === 304 ? null : { bin: r.bytes }, used: false });
    \\        // The response is delivered as a task of its own, as the network's
    \\        // is: a signal aborted before then rejects the fetch with its
    \\        // reason (the request itself went out at once; its body is here).
    \\        __postTask(function () { if (rq.signal && rq.signal.aborted) reject(abortReason(rq.signal)); else resolve(res); });
    \\      });
    \\      return id >= 0 ? watchThen(pr, id) : pr;
    \\    });
    \\    // XMLHttpRequest's send when the request goes out without waiting
    \\    // (XHR §3.5.6): readyState 2 with the head, 3 and `progress` as the
    \\    // body comes, 4 and `load` at its end; a synchronous one takes its
    \\    // request alone, inside the script, before send returns. False: the
    \\    // host makes requests whole (the native goes on as before).
    \\    var xset = function (x, k, v, en) { try { Object.defineProperty(x, k, { value: v, writable: true, configurable: true, enumerable: en !== false }); } catch (e) {} };
    \\    var xfire = function (x, t, loaded, total) { var e = new Event(t); if (loaded !== undefined) { e.loaded = loaded; e.total = total; e.lengthComputable = total > 0; } x.dispatchEvent(e); };
    \\    var stText = { 200: 'OK', 201: 'Created', 204: 'No Content', 301: 'Moved Permanently', 302: 'Found', 304: 'Not Modified', 400: 'Bad Request', 401: 'Unauthorized', 403: 'Forbidden', 404: 'Not Found', 500: 'Internal Server Error' };
    \\    def(g, '__xhrSend', function (x, method, url, body, sync) {
    \\      var id = __netStart(url, method, body === null || body === undefined ? undefined : String(body), x.withCredentials ? 8 : 0, hdrLines(x.__h || []));
    \\      if (id < 0) return false;
    \\      // The text so far, decoded when read: each chunk decoded all that
    \\      // came before it (a 700 KB reply in 4 KB chunks, 60 MB of decoding).
    \\      var parts = [], n = 0, lazyText = false, seen = -1, seenText = '';
    \\      xset(x, '__netId', id, false);
    \\      if (!sync) xfire(x, 'loadstart', 0, 0);
    \\      sinks[id] = {
    \\        head: function (status, rurl, redirected, type, lines) { xset(x, 'status', status); xset(x, 'statusText', stText[status] || ''); xset(x, 'responseURL', rurl); xset(x, '__ctype', type, false); xset(x, '__hdrs', lines || '', false); xset(x, 'readyState', 2); xfire(x, 'readystatechange'); },
    \\        chunk: function (bin) { parts.push(bin); n += bin.length; var rt = x.responseType || ''; if ((rt === '' || rt === 'text') && n <= (1 << 20) && !lazyText) { lazyText = true; try { Object.defineProperty(x, 'responseText', { configurable: true, enumerable: true, get: function () { if (seen !== n) { seen = n; seenText = __utf8(parts.join('')); } return seenText; } }); } catch (e) {} } xset(x, 'readyState', 3); xfire(x, 'readystatechange'); if (!sync) xfire(x, 'progress', n, 0); },
    \\        end: function (err) {
    \\          xset(x, '__netId', -1, false);
    \\          if (err) { xset(x, 'readyState', 4); xset(x, 'status', 0); xset(x, 'statusText', ''); xfire(x, 'readystatechange'); xfire(x, 'error', 0, 0); xfire(x, 'loadend', 0, 0); return; }
    \\          var bin = parts.join(''), text = __utf8(bin), rt = x.responseType || '', resp = text;
    \\          xset(x, 'responseText', rt === '' || rt === 'text' ? text : '');
    \\          if (rt === 'json') { try { resp = JSON.parse(text); } catch (e) { resp = null; __netNote(id, 'json: the body (' + (x.__ctype || 'no type') + ', ' + bin.length + ' bytes) is not JSON: ' + e.message); } }
    \\          else if (rt === 'arraybuffer') resp = __u8(bin).buffer;
    \\          else if (rt === 'blob' && g.Blob) resp = new g.Blob([text], { type: x.__ctype || '' });
    \\          xset(x, 'response', resp);
    \\          __netNote(id, 'read:' + (rt || 'text') + (sync ? ' (synchronous)' : ''));
    \\          xset(x, 'readyState', 4); xfire(x, 'readystatechange'); xfire(x, 'load', n, n); xfire(x, 'loadend', n, n);
    \\        }
    \\      };
    \\      if (sync) __netWait(id);
    \\      return true;
    \\    });
    \\    // setRequestHeader (XHR §3.5.2): kept for send; a name given twice
    \\    // joins its values.
    \\    if (g.XMLHttpRequest) def(g.XMLHttpRequest.prototype, 'setRequestHeader', function setRequestHeader(k, v) { k = String(k).toLowerCase(); v = String(v).trim(); var hs = this.__h || []; for (var i = 0; i < hs.length; i++) if (hs[i][0] === k) { hs[i][1] += ', ' + v; return; } hs.push([k, v]); xset(this, '__h', hs, false); });
    \\    def(g, '__xhrAbort', function (x) {
    \\      var id = x.__netId;
    \\      if (typeof id !== 'number' || id < 0) return;
    \\      delete sinks[id]; __netAbort(id); xset(x, '__netId', -1, false);
    \\      xset(x, 'readyState', 4); xfire(x, 'readystatechange'); xfire(x, 'abort', 0, 0); xfire(x, 'loadend', 0, 0);
    \\      xset(x, 'readyState', 0); xset(x, 'status', 0); xset(x, 'statusText', '');
    \\    });
    \\    // navigator.sendBeacon (Beacon §3.2): a POST that goes out without
    \\    // waiting and whose answer nobody takes; false when it cannot be
    \\    // queued (more than 64 KB, a URL a page cannot request, a host that
    \\    // makes requests whole: it would block the page).
    \\    def(g, '__sendBeacon', function (url, data) {
    \\      var x = extract(data), body;
    \\      if (x.b === null) body = undefined; else if (typeof x.b === 'string') body = x.b; else if (isStream(x.b)) return false; else body = __utf8(bytesNow(x.b));
    \\      if (body !== undefined && body.length > 65536) return false;
    \\      try { return __netStart(new g.URL(String(url), location.href).href, 'POST', body, 2) >= 0; } catch (e) { return false; }
    \\    });
    \\  }
    \\  if (miss('AbortController')) {
    \\    // An AbortSignal is an EventTarget (GitHub's fetch helper calls
    \\    // EventTarget.prototype.addEventListener on one: "Illegal
    \\    // invocation" on a plain object, 2026-09-28): a native one when the
    \\    // page has the interface, re-pointed at our prototype.
    \\    var hasET = typeof EventTarget === 'function';
    \\    var AS = function AbortSignal() { var s = hasET ? new EventTarget() : {}; Object.setPrototypeOf(s, AS.prototype); s.aborted = false; s.reason = undefined; s.onabort = null; s._l = []; return s; };
    \\    AS.prototype = Object.create(hasET ? EventTarget.prototype : Object.prototype);
    \\    AS.prototype.constructor = AS;
    \\    if (!hasET) { AS.prototype.addEventListener = function (t, f) { if (t === 'abort') this._l.push(f); }; AS.prototype.removeEventListener = function (t, f) { this._l = this._l.filter(function (x) { return x !== f; }); }; AS.prototype.dispatchEvent = function (ev) { var ls = this._l.slice(); for (var i = 0; i < ls.length; i++) ls[i].call(this, ev); return true; }; }
    \\    AS.prototype.throwIfAborted = function () { if (this.aborted) throw this.reason; };
    \\    AS.abort = function (r) { var s = new AS(); s.aborted = true; s.reason = r === undefined ? new DOMException('signal is aborted without reason', 'AbortError') : r; return s; };
    \\    AS.timeout = function (ms) { var s = new AS(); setTimeout(function () { s._fire(new DOMException('signal timed out', 'TimeoutError')); }, ms); return s; };
    \\    AS.any = function (sigs) { var s = new AS(); for (var i = 0; i < sigs.length; i++) { if (sigs[i].aborted) { s.aborted = true; s.reason = sigs[i].reason; break; } sigs[i].addEventListener('abort', function () { s._fire(this.reason); }); } return s; };
    \\    AS.prototype._fire = function (r) { if (this.aborted) return; this.aborted = true; this.reason = r === undefined ? new DOMException('signal is aborted without reason', 'AbortError') : r; var ev = (typeof Event === 'function') ? new Event('abort') : { type: 'abort', target: this }; if (typeof this.onabort === 'function') this.onabort(ev); this.dispatchEvent(ev); };
    \\    var AC = function AbortController() { this.signal = new AS(); };
    \\    AC.prototype.abort = function (r) { this.signal._fire(r); };
    \\    def(g, 'AbortSignal', AS); def(g, 'AbortController', AC);
    \\  }
    \\  if (miss('Blob')) {
    \\    // A Blob keeps its text; its byte parts are decoded as one stream (a
    \\    // character a chunk boundary cut stays whole) and its size is the
    \\    // text's UTF-8 length, counted when asked.
    \\    var Bl = function Blob(parts, opts) { var td = null, out = []; (parts || []).forEach(function (p) { if (p && (p instanceof ArrayBuffer || ArrayBuffer.isView(p))) { td = td || new TextDecoder(); out.push(td.decode(p, { stream: true })); return; } if (td) { out.push(td.decode()); td = null; } out.push(p instanceof Bl ? p._p : String(p)); }); if (td) out.push(td.decode()); this._p = out.join(''); this._n = -1; this.type = (opts && opts.type) || ''; };
    \\    Object.defineProperty(Bl.prototype, 'size', { configurable: true, enumerable: true, get: function () { if (this._n < 0) this._n = __utf8enc(this._p).length; return this._n; } });
    \\    Bl.prototype.text = function () { return Promise.resolve(this._p); };
    \\    Bl.prototype.arrayBuffer = function () { return Promise.resolve(new TextEncoder().encode(this._p).buffer); };
    \\    Bl.prototype.slice = function (a, b, t) { return new Bl([this._p.slice(a, b)], { type: t }); };
    \\    Bl.prototype.stream = function () { return lazy(0).fromBytes(new TextEncoder().encode(this._p)); };
    \\    Bl.prototype.bytes = function () { return Promise.resolve(new TextEncoder().encode(this._p)); };
    \\    def(g, 'Blob', Bl);
    \\    var Fl = function File(parts, name, opts) { Bl.call(this, parts, opts); this.name = String(name); this.lastModified = Date.now(); };
    \\    Fl.prototype = Object.create(Bl.prototype); Fl.prototype.constructor = Fl;
    \\    def(g, 'File', Fl);
    \\  }
    \\  if (miss('FormData')) {
    \\    var FD = function FormData(form) { this._l = []; if (form && form.elements) for (var i = 0; i < form.elements.length; i++) { var el = form.elements[i]; if (el.name && !el.disabled && (el.type !== 'checkbox' && el.type !== 'radio' || el.checked)) this._l.push([el.name, el.value]); } };
    \\    FD.prototype = { constructor: FD, append: function (k, v) { this._l.push([String(k), v]); }, set: function (k, v) { this['delete'](k); this.append(k, v); }, get: function (k) { for (var i = 0; i < this._l.length; i++) if (this._l[i][0] === k) return this._l[i][1]; return null; }, getAll: function (k) { return this._l.filter(function (e) { return e[0] === k; }).map(function (e) { return e[1]; }); }, has: function (k) { return this.get(k) !== null; }, 'delete': function (k) { this._l = this._l.filter(function (e) { return e[0] !== k; }); }, forEach: function (f, t) { this._l.forEach(function (e) { f.call(t, e[1], e[0], this); }, this); }, keys: function () { return this._l.map(function (e) { return e[0]; })[Symbol.iterator](); }, values: function () { return this._l.map(function (e) { return e[1]; })[Symbol.iterator](); }, entries: function () { return this._l.map(function (e) { return [e[0], e[1]]; })[Symbol.iterator](); } };
    \\    FD.prototype[Symbol.iterator] = FD.prototype.entries;
    \\    def(g, 'FormData', FD);
    \\  }
    \\  if (miss('DOMParser')) {
    \\    var DP = function DOMParser() {};
    \\    DP.prototype.parseFromString = function (s, type) { var d = document.implementation.createHTMLDocument(''); def(d, '__contentType', type === undefined ? 'text/html' : String(type)); if (type && type.indexOf('xml') >= 0) { var r = d.createElement('div'); r.innerHTML = s; return d; } d.documentElement.innerHTML = s; return d; };
    \\    def(g, 'DOMParser', DP);
    \\  }
    \\  // XMLSerializer (DOM Parsing §3.2, the XML serialization, not
    \\  // well-formed-checked): a site's partial loader serializes each reply
    \\  // it inserts, and without the interface its feed never got past the
    \\  // first reply (2026-12-17). An element keeps its namespace as a
    \\  // default `xmlns` where it differs from its parent's; an HTML element
    \\  // with no children is `<p></p>`, a void one `<br />`, any other empty
    \\  // element `<x/>`; a template serializes its contents.
    \\  if (miss('XMLSerializer')) {
    \\    var XS = function XMLSerializer() {};
    \\    var xesc = function (t, attr) {
    \\      t = String(t).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
    \\      return attr ? t.replace(/"/g, '&quot;').replace(/\t/g, '&#9;').replace(/\n/g, '&#10;').replace(/\r/g, '&#13;') : t;
    \\    };
    \\    var xvoid = /^(area|base|basefont|bgsound|br|col|embed|frame|hr|img|input|keygen|link|menuitem|meta|param|source|track|wbr)$/;
    \\    var xhtml = 'http://www.w3.org/1999/xhtml';
    \\    var xser = function (n, ns, out) {
    \\      var k, c;
    \\      switch (n.nodeType) {
    \\        case 1:
    \\          var own = n.namespaceURI, local = n.localName, name = n.prefix ? n.prefix + ':' + local : local;
    \\          out.push('<' + name);
    \\          if (own !== ns) out.push(' xmlns="' + xesc(own || '', true) + '"');
    \\          var ats = __attrs(n);
    \\          for (k = 1; k < ats.length; k += 5) out.push(' ' + ats[k] + '="' + xesc(ats[k + 4], true) + '"');
    \\          var kids = own === xhtml && local === 'template' && n.content ? n.content.childNodes : n.childNodes;
    \\          if (kids.length === 0) { out.push(own === xhtml ? (xvoid.test(local) ? ' />' : '></' + name + '>') : '/>'); return; }
    \\          out.push('>');
    \\          for (k = 0; k < kids.length; k++) xser(kids[k], own, out);
    \\          out.push('</' + name + '>');
    \\          return;
    \\        case 3: out.push(xesc(n.data)); return;
    \\        case 4: out.push('<![CDATA[' + n.data + ']]>'); return;
    \\        case 7: out.push('<?' + n.target + ' ' + n.data + '?>'); return;
    \\        case 8: out.push('<!--' + n.data + '-->'); return;
    \\        case 10: out.push('<!DOCTYPE ' + n.name + (n.publicId ? ' PUBLIC "' + n.publicId + '"' : n.systemId ? ' SYSTEM' : '') + (n.systemId ? ' "' + n.systemId + '"' : '') + '>'); return;
    \\        case 9: case 11: for (c = n.firstChild; c; c = c.nextSibling) xser(c, ns, out); return;
    \\        default: return;
    \\      }
    \\    };
    \\    XS.prototype.serializeToString = function (node) {
    \\      if (!(node instanceof Node)) throw new TypeError("Failed to execute 'serializeToString' on 'XMLSerializer': parameter 1 is not of type 'Node'.");
    \\      var out = [];
    \\      xser(node, null, out);
    \\      return out.join('');
    \\    };
    \\    def(g, 'XMLSerializer', XS);
    \\  }
    \\  // requestIdleCallback: the page's own window runs the callbacks in its embedder's idle time
    \\  // (`__idleWant` asks for it, `__idleRun(deadline)` is called with it and answers how many wait);
    \\  // a frame's runs each from a timer with 50 ms to spare.
    \\  if (miss('requestIdleCallback') && typeof __idleWant === 'function') {
    \\    var iq = [], iseq = 0;
    \\    def(g, 'requestIdleCallback', function (cb, o) {
    \\      if (typeof cb !== 'function') throw new TypeError("Failed to execute 'requestIdleCallback' on 'Window': parameter 1 is not of type 'Function'.");
    \\      var e = { id: ++iseq, cb: cb, t: 0 };
    \\      iq.push(e);
    \\      if (o && o.timeout > 0) e.t = setTimeout(function () { var k = iq.indexOf(e); if (k < 0) return; iq.splice(k, 1); cb({ didTimeout: true, timeRemaining: function () { return 0; } }); }, o.timeout);
    \\      __idleWant();
    \\      return e.id;
    \\    });
    \\    def(g, 'cancelIdleCallback', function (id) { for (var k = 0; k < iq.length; k++) if (iq[k].id === id) { if (iq[k].t) clearTimeout(iq[k].t); iq.splice(k, 1); return; } });
    \\    def(g, '__idleRun', function (end) {
    \\      var run = iq, dl = { didTimeout: false, timeRemaining: function () { return Math.max(0, end - performance.now()); } };
    \\      iq = [];
    \\      for (var k = 0; k < run.length; k++) {
    \\        if (k > 0 && performance.now() >= end) { iq = run.slice(k).concat(iq); break; }
    \\        var e = run[k];
    \\        if (e.t) clearTimeout(e.t);
    \\        try { e.cb(dl); } catch (x) { reportError(x); }
    \\      }
    \\      return iq.length;
    \\    });
    \\  }
    \\  if (miss('requestIdleCallback')) {
    \\    def(g, 'requestIdleCallback', function (cb, o) { return setTimeout(function () { cb({ didTimeout: false, timeRemaining: function () { return 50; } }); }, (o && o.timeout) ? Math.min(o.timeout, 1) : 1); });
    \\    def(g, 'cancelIdleCallback', function (id) { clearTimeout(id); });
    \\  }
    \\  // Observers, for a frame's window (the page's own has the real ones):
    \\  // against the frame's own viewport, by its geometry (a host that lays
    \\  // frames out answers it; one that does not says 0x0, not in view),
    \\  // at the first turn after `observe` and after each scroll and resize
    \\  // of the frame — a threshold of 0 only, an entry when the target
    \\  // comes into view or leaves it. A resize observer reports each
    \\  // target's size then and when it changes at a resize.
    \\  var obsRect = function (el) { var r = el.getBoundingClientRect ? el.getBoundingClientRect() : null; return r ? { x: r.left, y: r.top, width: r.width, height: r.height, top: r.top, left: r.left, right: r.right, bottom: r.bottom } : { x: 0, y: 0, width: 0, height: 0, top: 0, left: 0, right: 0, bottom: 0 }; };
    \\  if (miss('IntersectionObserver')) {
    \\    var ioAll = [], ioCheck = function () { ioAll.forEach(function (s) { s._check(); }); };
    \\    g.addEventListener('scroll', ioCheck); g.addEventListener('resize', ioCheck);
    \\    // Thresholds (IntersectionObserver §2.2): numbers in [0, 1], sorted;
    \\    // an entry when the target's ratio crosses one or it comes or goes.
    \\    var IO = function IntersectionObserver(cb, o) { var th = o && o.threshold !== undefined ? o.threshold : 0; th = (Array.isArray(th) ? th.slice() : [th]).map(Number); if (th.some(function (t) { return !(t >= 0 && t <= 1); })) throw new RangeError("Failed to construct 'IntersectionObserver': Threshold values must be numbers between 0 and 1"); th.sort(function (a, b) { return a - b; }); if (!th.length) th = [0]; this._cb = cb; this.root = (o && o.root) || null; this.rootMargin = (o && o.rootMargin) || '0px'; this.thresholds = th; this._t = []; this._on = []; };
    \\    IO.prototype = { constructor: IO, observe: function (el) { if (this._t.indexOf(el) >= 0) return; this._t.push(el); this._on.push(null); if (ioAll.indexOf(this) < 0) ioAll.push(this); var s = this; setTimeout(function () { if (g.__frameLaid !== false) s._check(); }, 0); }, unobserve: function (el) { var i = this._t.indexOf(el); if (i >= 0) { this._t.splice(i, 1); this._on.splice(i, 1); } }, disconnect: function () { this._t = []; this._on = []; }, takeRecords: function () { return []; },
    \\      _check: function () { var out = [], vw = g.innerWidth, vh = g.innerHeight; for (var i = 0; i < this._t.length; i++) { var el = this._t[i], b = obsRect(el); var on = el.isConnected && b.width + b.height > 0 && b.right >= 0 && b.bottom >= 0 && b.left <= vw && b.top <= vh; var x0 = Math.max(0, b.left), y0 = Math.max(0, b.top), x1 = Math.min(vw, b.right), y1 = Math.min(vh, b.bottom); var area = b.width * b.height, ratio = on ? (area > 0 ? Math.max(0, x1 - x0) * Math.max(0, y1 - y0) / area : 1) : 0, th = this.thresholds, k = 0; while (k < th.length && th[k] <= ratio) k++; var key = (on ? 1000 : 0) + k; if (this._on[i] === key) continue; this._on[i] = key; var ix = on ? { x: x0, y: y0, width: x1 - x0, height: y1 - y0, top: y0, left: x0, right: x1, bottom: y1 } : { x: 0, y: 0, width: 0, height: 0, top: 0, left: 0, right: 0, bottom: 0 }; out.push({ target: el, isIntersecting: on, intersectionRatio: ratio, time: performance.now(), boundingClientRect: b, intersectionRect: ix, rootBounds: { x: 0, y: 0, width: vw, height: vh, top: 0, left: 0, right: vw, bottom: vh } }); } if (out.length) this._cb(out, this); } };
    \\    def(g, 'IntersectionObserver', IO);
    \\    var IOE = function IntersectionObserverEntry() {};
    \\    // A site decides whether to load its polyfill by these names on the prototype.
    \\    ['target', 'isIntersecting', 'intersectionRatio', 'time', 'boundingClientRect', 'intersectionRect', 'rootBounds'].forEach(function (k) { IOE.prototype[k] = k === 'isIntersecting' ? false : k === 'intersectionRatio' || k === 'time' ? 0 : null; });
    \\    def(g, 'IntersectionObserverEntry', IOE);
    \\  }
    \\  // Constraint validation's custom half (HTML §4.10.20.3): a control remembers the message a script
    \\  // gives it and is invalid while it has one. The built-in checks (required, pattern, type) are not made.
    \\  ['HTMLInputElement', 'HTMLSelectElement', 'HTMLTextAreaElement', 'HTMLButtonElement', 'HTMLFieldSetElement', 'HTMLOutputElement', 'HTMLObjectElement'].forEach(function (n) {
    \\    var C = g[n]; if (!C || C.prototype.setCustomValidity) return;
    \\    var P = C.prototype, msgs = new WeakMap();
    \\    var msg = function (e) { return msgs.get(e) || ''; };
    \\    def(P, 'setCustomValidity', function setCustomValidity(m) { if (!arguments.length) throw new TypeError('setCustomValidity: 1 argument required'); msgs.set(this, String(m)); });
    \\    Object.defineProperty(P, 'validationMessage', { configurable: true, enumerable: true, get: function () { return msg(this); } });
    \\    Object.defineProperty(P, 'willValidate', { configurable: true, enumerable: true, get: function () { return !this.disabled && n !== 'HTMLFieldSetElement' && n !== 'HTMLOutputElement' && n !== 'HTMLObjectElement'; } });
    \\    Object.defineProperty(P, 'validity', { configurable: true, enumerable: true, get: function () { var c = !!msg(this); return { valueMissing: false, typeMismatch: false, patternMismatch: false, tooLong: false, tooShort: false, rangeUnderflow: false, rangeOverflow: false, stepMismatch: false, badInput: false, customError: c, valid: !c }; } });
    \\    var check = function () { if (!msg(this) || this.disabled) return true; this.dispatchEvent(new Event('invalid', { cancelable: true })); return false; };
    \\    def(P, 'checkValidity', function checkValidity() { return check.call(this); });
    \\    def(P, 'reportValidity', function reportValidity() { return check.call(this); });
    \\  });
    \\  // What kinds of script this engine runs (a module loader's polyfill asks before it takes over).
    \\  if (g.HTMLScriptElement && !g.HTMLScriptElement.supports) {
    \\    Object.defineProperty(g.HTMLScriptElement, 'supports', { value: function supports(t) { return t === 'classic' || t === 'module' || t === 'importmap'; }, writable: true, configurable: true });
    \\  }
    \\  if (miss('ResizeObserver')) {
    \\    var roAll = [], roCheck = function () { roAll.forEach(function (s) { s._check(); }); };
    \\    g.addEventListener('resize', roCheck);
    \\    // The host laid the frame out (again): both kinds look.
    \\    if (typeof ioCheck === 'function') Object.defineProperty(g, '__obsCheck', { value: function () { ioCheck(); roCheck(); }, configurable: true });
    \\    var RO = function ResizeObserver(cb) { this._cb = cb; this._t = []; this._sz = []; };
    \\    RO.prototype = { constructor: RO, observe: function (el) { if (this._t.indexOf(el) >= 0) return; this._t.push(el); this._sz.push(null); if (roAll.indexOf(this) < 0) roAll.push(this); var s = this; setTimeout(function () { if (g.__frameLaid !== false) s._check(); }, 0); }, unobserve: function (el) { var i = this._t.indexOf(el); if (i >= 0) { this._t.splice(i, 1); this._sz.splice(i, 1); } }, disconnect: function () { this._t = []; this._sz = []; },
    \\      _check: function () { var out = []; for (var i = 0; i < this._t.length; i++) { var el = this._t[i], b = obsRect(el), k = b.width + 'x' + b.height; if (this._sz[i] === k) continue; this._sz[i] = k; var box = [{ inlineSize: b.width, blockSize: b.height }]; out.push({ target: el, contentRect: { x: 0, y: 0, width: b.width, height: b.height, top: 0, left: 0, right: b.width, bottom: b.height }, borderBoxSize: box, contentBoxSize: box, devicePixelContentBoxSize: box }); } if (out.length) this._cb(out, this); } };
    \\    def(g, 'ResizeObserver', RO);
    \\  }
    \\  if (miss('ReportingObserver')) { var RpO = function ReportingObserver() {}; RpO.prototype = { observe: function () {}, disconnect: function () {}, takeRecords: function () { return []; } }; def(g, 'ReportingObserver', RpO); }
    \\  if (miss('crypto')) {
    \\    def(g, 'crypto', { getRandomValues: function (a) { for (var i = 0; i < a.length; i++) a[i] = Math.floor(Math.random() * 4294967296); return a; }, randomUUID: function () { var h = '0123456789abcdef', s = ''; for (var i = 0; i < 36; i++) s += (i === 8 || i === 13 || i === 18 || i === 23) ? '-' : i === 14 ? '4' : i === 19 ? h[8 + Math.floor(Math.random() * 4)] : h[Math.floor(Math.random() * 16)]; return s; }, subtle: { digest: function () { return Promise.reject(new Error('NotSupportedError')); } } });
    \\  }
    \\  // A socket or worker that never comes up: the page goes on without.
    \\  if (miss('WebSocket')) {
    \\    var WS = function WebSocket(url) { this.url = String(url); this.readyState = 0; this.onopen = this.onclose = this.onerror = this.onmessage = null; this._l = {}; var s = this; setTimeout(function () { s.readyState = 3; var ev = { type: 'error', target: s }; if (s.onerror) s.onerror(ev); (s._l.error || []).forEach(function (f) { f(ev); }); ev = { type: 'close', code: 1006, reason: '', wasClean: false, target: s }; if (s.onclose) s.onclose(ev); (s._l.close || []).forEach(function (f) { f(ev); }); }, 0); };
    \\    WS.prototype = { constructor: WS, send: function () {}, close: function () { this.readyState = 3; }, addEventListener: function (t, f) { (this._l[t] = this._l[t] || []).push(f); }, removeEventListener: function (t, f) { if (this._l[t]) this._l[t] = this._l[t].filter(function (x) { return x !== f; }); }, dispatchEvent: function () { return true; } };
    \\    WS.CONNECTING = 0; WS.OPEN = 1; WS.CLOSING = 2; WS.CLOSED = 3;
    \\    def(g, 'WebSocket', WS);
    \\  }
    \\  if (miss('Worker')) { var Wk = function Worker() { this.onmessage = this.onerror = null; }; Wk.prototype = { postMessage: function () {}, terminate: function () {}, addEventListener: function () {}, removeEventListener: function () {} }; def(g, 'Worker', Wk); def(g, 'SharedWorker', Wk); }
    \\  if (miss('BroadcastChannel')) { var BC = function BroadcastChannel(n) { this.name = n; this.onmessage = null; }; BC.prototype = { postMessage: function () {}, close: function () {}, addEventListener: function () {}, removeEventListener: function () {} }; def(g, 'BroadcastChannel', BC); }
    \\  // Posted messages (HTML §9.4/§9.5): a MessageChannel's two ports
    \\  // and the window's postMessage deliver a `message` event as a task
    \\  // of the loop's next turn (__postTask), the data cloned. React's
    \\  // scheduler runs its work this way. A port delivers whether or not
    \\  // it was started.
    \\  if (miss('MessageEvent')) {
    \\    var ME = function MessageEvent(type, init) { var e = new Event(type, init); init = init || {}; Object.setPrototypeOf(e, ME.prototype); Object.defineProperty(e, 'data', { value: init.data === undefined ? null : init.data, enumerable: true, configurable: true }); Object.defineProperty(e, 'origin', { value: init.origin === undefined ? '' : String(init.origin), enumerable: true, configurable: true }); Object.defineProperty(e, 'lastEventId', { value: init.lastEventId === undefined ? '' : String(init.lastEventId), enumerable: true, configurable: true }); Object.defineProperty(e, 'source', { value: init.source === undefined ? null : init.source, enumerable: true, configurable: true }); Object.defineProperty(e, 'ports', { value: init.ports || [], enumerable: true, configurable: true }); return e; };
    \\    ME.prototype = Object.create(Event.prototype, { constructor: { value: ME, writable: true, configurable: true } });
    \\    def(g, 'MessageEvent', ME);
    \\  }
    \\  var postClone = function (v) { return typeof g.structuredClone === 'function' ? g.structuredClone(v) : v; };
    \\  if (miss('MessageChannel')) {
    \\    var MP = function MessagePort() { var t = new EventTarget(); Object.setPrototypeOf(t, MP.prototype); t.onmessage = null; t.onmessageerror = null; def(t, '_other', null); def(t, '_closed', false); return t; };
    \\    MP.prototype = Object.create(EventTarget.prototype, { constructor: { value: MP, writable: true, configurable: true } });
    \\    def(MP.prototype, 'postMessage', function (data) { var to = this._other; if (!to || this._closed) return; var d = postClone(data); __postTask(function () { if (!to._closed) to.dispatchEvent(new g.MessageEvent('message', { data: d })); }); });
    \\    def(MP.prototype, 'start', function () {});
    \\    def(MP.prototype, 'close', function () { this._closed = true; });
    \\    def(g, 'MessagePort', MP);
    \\    def(g, 'MessageChannel', function MessageChannel() { this.port1 = new MP(); this.port2 = new MP(); this.port1._other = this.port2; this.port2._other = this.port1; });
    \\  }
    \\  if (miss('postMessage')) def(g, 'postMessage', function postMessage(data, target) { var o = location.origin; var t = typeof target === 'object' && target !== null ? target.targetOrigin : target; if (t === undefined) t = '/'; t = String(t); if (t !== '*' && t !== '/' && t !== o) return; var d = postClone(data); __postTask(function () { g.dispatchEvent(new g.MessageEvent('message', { data: d, origin: o, source: g })); }); });
    \\  // A window of another origin (HTML §7.2.3): a Proxy over nothing,
    \\  // each of whose steps asks the engine (`__xoGet`, `__xoSet`,
    \\  // `__xoKeys`, `__xoDeny`), which checks the calling realm's origin
    \\  // itself. A window message's clone into this realm (its transferred
    \\  // ports moved here) and its delivery. The engine takes these three
    \\  // when the prelude is done and removes them from the window.
    \\  (function () {
    \\    var xg = __xoGet, xs = __xoSet, xk = __xoKeys, xd = __xoDeny, Px = Proxy;
    \\    def(g, '__xoMake', function (idx) {
    \\      var p = new Px({}, {
    \\        get: function (t, k) { return xg(idx, k, p, false); },
    \\        has: function (t, k) { return xg(idx, k, p, true); },
    \\        set: function (t, k, v) { return xs(idx, k, v); },
    \\        getOwnPropertyDescriptor: function (t, k) { if (!xg(idx, k, p, true)) return undefined; return { value: xg(idx, k, p, false), writable: false, enumerable: false, configurable: true }; },
    \\        ownKeys: function () { return xk(idx); },
    \\        defineProperty: function () { return xd(idx); },
    \\        deleteProperty: function () { return xd(idx); },
    \\        getPrototypeOf: function () { return null; },
    \\        setPrototypeOf: function () { return false; },
    \\        preventExtensions: function () { return false; },
    \\        isExtensible: function () { return true; }
    \\      });
    \\      return p;
    \\    });
    \\    var isPort = function (t) { return t && typeof t === 'object' && typeof t.postMessage === 'function' && Object.prototype.hasOwnProperty.call(t, '_other'); };
    \\    def(g, '__msgHelpers', [function (data, transfer) {
    \\      var ports = [], moved = [], list = transfer === undefined || transfer === null ? [] : Array.prototype.slice.call(transfer);
    \\      for (var i = 0; i < list.length; i++) {
    \\        var t = list[i];
    \\        if (!isPort(t)) continue;
    \\        var np = new g.MessagePort(), o = t._other;
    \\        np._other = o; if (o) o._other = np; t._other = null; t._closed = true;
    \\        ports.push(np); moved.push([t, np]);
    \\      }
    \\      var swap = function (v) { for (var j = 0; j < moved.length; j++) if (moved[j][0] === v) return moved[j][1]; return v; };
    \\      var d = isPort(data) ? swap(data) : (data === undefined || data === null || typeof data !== 'object' && typeof data !== 'function' ? data : g.structuredClone(data));
    \\      return [d, Object.freeze(ports)];
    \\    }, function (data, origin, source, ports) {
    \\      g.dispatchEvent(new g.MessageEvent('message', { data: data, origin: origin, source: source, ports: ports }));
    \\    }]);
    \\  })();
    \\  if (miss('Notification')) { var Nt = function Notification() {}; Nt.permission = 'denied'; Nt.requestPermission = function () { return Promise.resolve('denied'); }; def(g, 'Notification', Nt); }
    \\  if (miss('Image')) def(g, 'Image', function Image(w, h) { var i = document.createElement('img'); if (w !== undefined) i.width = w; if (h !== undefined) i.height = h; return i; });
    \\  if (miss('Audio')) def(g, 'Audio', function Audio(src) { var a = document.createElement('audio'); if (src !== undefined) a.src = src; return a; });
    \\  if (miss('Option')) def(g, 'Option', function Option(text, value, defaultSelected, selected) { var o = document.createElement('option'); if (text !== undefined) o.text = text; if (value !== undefined) o.value = value; if (defaultSelected) o.defaultSelected = true; if (selected) o.selected = true; return o; });
    \\  // CSS.supports answers what the style parser keeps (`__cssSupports`);
    \\  // CSS.escape is CSSOM §2.1.1's serialize-an-identifier.
    \\  if (miss('CSS')) {
    \\    var cssEsc = function (s) {
    \\      if (!arguments.length) throw new TypeError("Failed to execute 'escape' on 'CSS': 1 argument required, but only 0 present.");
    \\      s = String(s); var out = '', n = s.length, first = n ? s.charCodeAt(0) : 0;
    \\      for (var i = 0; i < n; i++) {
    \\        var c = s.charCodeAt(i);
    \\        if (c === 0) { out += '�'; continue; }
    \\        if ((c >= 1 && c <= 31) || c === 127 || (i === 0 && c >= 48 && c <= 57) || (i === 1 && c >= 48 && c <= 57 && first === 45)) { out += '\\' + c.toString(16) + ' '; continue; }
    \\        if (i === 0 && n === 1 && c === 45) { out += '\\-'; continue; }
    \\        if (c >= 128 || c === 45 || c === 95 || (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122)) { out += s[i]; continue; }
    \\        out += '\\' + s[i];
    \\      }
    \\      return out;
    \\    };
    \\    var unit = function (u) { return function (v) { return { value: Number(v), unit: u, toString: function () { return this.value + u; } }; }; };
    \\    def(g, 'CSS', { supports: function supports(a, b) { if (!arguments.length) throw new TypeError("Failed to execute 'supports' on 'CSS': 1 argument required, but only 0 present."); return arguments.length > 1 ? __cssSupports(String(a), String(b)) : __cssSupports(String(a)); }, escape: cssEsc, px: unit('px'), em: unit('em'), rem: unit('rem'), percent: unit('%'), number: unit(''), registerProperty: function () {}, highlights: new Map() });
    \\  }
    \\  // The viewport is set after this runs: the screen reads it when asked.
    \\  var vw = function () { return g.innerWidth || 1024; }, vh = function () { return g.innerHeight || 768; };
    \\  if (miss('screen')) { var scr = { availLeft: 0, availTop: 0, colorDepth: 24, pixelDepth: 24, orientation: { angle: 0, addEventListener: function () {}, removeEventListener: function () {} } }; Object.defineProperties(scr, { width: { get: vw }, height: { get: vh }, availWidth: { get: vw }, availHeight: { get: vh } }); Object.defineProperty(scr.orientation, 'type', { get: function () { return vw() >= vh() ? 'landscape-primary' : 'portrait-primary'; } }); def(g, 'screen', scr); }
    \\  if (miss('getSelection')) def(g, 'getSelection', function () { return { rangeCount: 0, type: 'None', anchorNode: null, focusNode: null, isCollapsed: true, toString: function () { return ''; }, removeAllRanges: function () {}, addRange: function () {}, getRangeAt: function () { throw new Error('IndexSizeError'); } }; });
    \\  if (miss('print')) def(g, 'print', function () {});
    \\  if (miss('stop')) def(g, 'stop', function () {});
    \\  if (miss('name')) g.name = '';
    \\  if (miss('status')) g.status = '';
    \\  if (miss('origin')) def(g, 'origin', location.origin);
    \\  if (miss('isSecureContext')) def(g, 'isSecureContext', location.protocol === 'https:');
    \\  if (miss('crossOriginIsolated')) def(g, 'crossOriginIsolated', false);
    \\  if (miss('visualViewport')) { var vv = { offsetLeft: 0, offsetTop: 0, pageLeft: 0, pageTop: 0, scale: 1, addEventListener: function () {}, removeEventListener: function () {} }; Object.defineProperties(vv, { width: { get: vw }, height: { get: vh } }); def(g, 'visualViewport', vv); }
    \\  if (miss('speechSynthesis')) def(g, 'speechSynthesis', { speak: function () {}, cancel: function () {}, getVoices: function () { return []; }, addEventListener: function () {} });
    \\  if (miss('scheduler')) def(g, 'scheduler', { postTask: function (f) { return new Promise(function (r) { setTimeout(function () { r(f()); }, 0); }); }, yield: function () { return Promise.resolve(); } });
    \\  // the navigator's remaining members
    \\  var n = navigator;
    \\  var nd = function (k, v) { if (typeof n[k] === 'undefined') def(n, k, v); };
    \\  nd('vendor', ''); nd('vendorSub', ''); nd('product', 'Gecko'); nd('productSub', '20100101'); nd('appName', 'Netscape'); nd('appVersion', '5.0 (moss)'); nd('appCodeName', 'Mozilla');
    \\  nd('hardwareConcurrency', 1); nd('maxTouchPoints', 0); nd('doNotTrack', null); nd('deviceMemory', 1); nd('pdfViewerEnabled', false); nd('webdriver', false);
    \\  nd('plugins', { length: 0, item: function () { return null; }, namedItem: function () { return null; }, refresh: function () {} }); nd('mimeTypes', { length: 0, item: function () { return null; }, namedItem: function () { return null; } });
    \\  nd('sendBeacon', function sendBeacon(url, data) { return typeof g.__sendBeacon === 'function' ? g.__sendBeacon(url, data) : false; });
    \\  nd('javaEnabled', function () { return false; });
    \\  nd('vibrate', function () { return false; });
    \\  nd('permissions', { query: function () { return Promise.resolve({ state: 'denied', onchange: null, addEventListener: function () {} }); } });
    \\  nd('clipboard', { writeText: function () { return Promise.reject(new Error('NotAllowedError')); }, readText: function () { return Promise.reject(new Error('NotAllowedError')); } });
    \\  nd('mediaDevices', { enumerateDevices: function () { return Promise.resolve([]); }, getUserMedia: function () { return Promise.reject(new Error('NotAllowedError')); } });
    \\  // The origin's quota is the host's 5 MiB; its data is never evicted
    \\  // (only the user clears it), so it is persistent already.
    \\  nd('storage', { estimate: function () { return Promise.resolve({ quota: 5242880, usage: __storageUsage() }); }, persist: function () { return Promise.resolve(true); }, persisted: function () { return Promise.resolve(true); } });
    \\  g.__storageEvent = function (k, o, n, u) { var e = new StorageEvent('storage', { key: k, oldValue: o, newValue: n, url: u, storageArea: g.localStorage }); g.dispatchEvent(e); };
    \\  nd('locks', { request: function (n, o, f) { return Promise.resolve((typeof o === 'function' ? o : f)({ name: n, mode: 'exclusive' })); } });
    \\  nd('getBattery', function () { return Promise.resolve({ charging: true, level: 1, chargingTime: 0, dischargingTime: Infinity, addEventListener: function () {} }); });
    \\  // the document's remaining members
    \\  var D = Document.prototype;
    \\  var dd = function (k, desc) { if (!(k in D) && !(k in document)) Object.defineProperty(D, k, desc); };
    \\  // The host's jar, for the document it served this page; another
    \\  // document (a DOMParser's, a frame's) has no cookies.
    \\  dd('cookie', { configurable: true, get: function () { return this === g.document ? __cookie() : ''; }, set: function (v) { if (this === g.document) __cookieSet(String(v)); } });
    \\  dd('currentScript', { configurable: true, get: function () { return __currentScript(this); } });
    \\  // contentType (DOM §4.5) where it is known: the page's document and a
    \\  // DOMParser's (the type it was asked for). A frame's or a created
    \\  // XML document's type is not kept (every document is parsed as HTML
    \\  // here), and says undefined rather than a wrong type.
    \\  dd('contentType', { configurable: true, get: function () { var top = g.top; return this.__contentType || (top && this === top.document ? 'text/html' : undefined); } });
    \\  if (!Document.parseHTMLUnsafe) Object.defineProperty(Document, 'parseHTMLUnsafe', { configurable: true, writable: true, value: function parseHTMLUnsafe(html) { return __parseHTMLUnsafe(html); } });
    \\  dd('fonts', { configurable: true, get: function () { return { ready: Promise.resolve(this.fonts), status: 'loaded', size: 0, check: function () { return true; }, load: function () { return Promise.resolve([]); }, add: function () {}, addEventListener: function () {}, removeEventListener: function () {}, forEach: function () {} }; } });
    \\  dd('scrollingElement', { configurable: true, get: function () { return this.documentElement; } });
    \\  dd('timeline', { configurable: true, get: function () { return { currentTime: performance.now() }; } });
    \\  dd('visibilityState', { configurable: true, get: function () { return 'visible'; } });
    \\  dd('hasStorageAccess', { configurable: true, value: function () { return Promise.resolve(true); } });
    \\  dd('requestStorageAccess', { configurable: true, value: function () { return Promise.resolve(); } });
    \\  dd('exitFullscreen', { configurable: true, value: function () { return Promise.resolve(); } });
    \\  dd('elementFromPoint', { configurable: true, value: function () { return null; } });
    \\  dd('elementsFromPoint', { configurable: true, value: function () { return []; } });
    \\  dd('caretPositionFromPoint', { configurable: true, value: function () { return null; } });
    \\  dd('startViewTransition', { configurable: true, value: function (f) { if (f) f(); return { finished: Promise.resolve(), ready: Promise.resolve(), updateCallbackDone: Promise.resolve(), skipTransition: function () {} }; } });
    \\  var E = Element.prototype;
    \\  var ed = function (k, v) { if (!(k in E)) def(E, k, v); };
    \\  ed('animate', function () { var a = { finished: Promise.resolve(), ready: Promise.resolve(), playState: 'finished', currentTime: 0, playbackRate: 1, cancel: function () {}, play: function () {}, pause: function () {}, finish: function () {}, reverse: function () {}, addEventListener: function () {}, removeEventListener: function () {}, oncancel: null, onfinish: null }; return a; });
    \\  ed('getAnimations', function () { return []; });
    \\  ed('requestFullscreen', function () { return Promise.reject(new Error('NotAllowedError')); });
    \\  ed('requestPointerLock', function () {});
    \\  ed('setPointerCapture', function () {});
    \\  ed('releasePointerCapture', function () {});
    \\  ed('hasPointerCapture', function () { return false; });
    \\  ed('attachShadow', function (init) { var host = this; var root = document.createDocumentFragment(); root.host = host; root.mode = (init && init.mode) || 'open'; root.innerHTML = ''; root.adoptedStyleSheets = []; root.getElementById = function (id) { return root.querySelector('#' + id); }; if (root.mode === 'open') def(host, 'shadowRoot', root); return root; });
    \\  ed('checkVisibility', function () { return true; });
    \\  ed('scrollIntoViewIfNeeded', function () { this.scrollIntoView(); });
    \\  // ARIA's reflected attributes (ARIA §10.1 AriaMixin): `role` and
    \\  // `ariaX` read and write `aria-x`, null when it is absent.
    \\  ['role', 'ariaAtomic', 'ariaAutoComplete', 'ariaBrailleLabel', 'ariaBrailleRoleDescription', 'ariaBusy', 'ariaChecked', 'ariaColCount', 'ariaColIndex', 'ariaColIndexText', 'ariaColSpan', 'ariaCurrent', 'ariaDescription', 'ariaDisabled', 'ariaExpanded', 'ariaHasPopup', 'ariaHidden', 'ariaInvalid', 'ariaKeyShortcuts', 'ariaLabel', 'ariaLevel', 'ariaLive', 'ariaModal', 'ariaMultiLine', 'ariaMultiSelectable', 'ariaOrientation', 'ariaPlaceholder', 'ariaPosInSet', 'ariaPressed', 'ariaReadOnly', 'ariaRelevant', 'ariaRequired', 'ariaRoleDescription', 'ariaRowCount', 'ariaRowIndex', 'ariaRowIndexText', 'ariaRowSpan', 'ariaSelected', 'ariaSetSize', 'ariaSort', 'ariaValueMax', 'ariaValueMin', 'ariaValueNow', 'ariaValueText'].forEach(function (k) {
    \\    if (k in E) return;
    \\    var a = k === 'role' ? 'role' : 'aria-' + k.slice(4).toLowerCase();
    \\    Object.defineProperty(E, k, { configurable: true, enumerable: true, get: function () { return this.getAttribute(a); }, set: function (v) { if (v === null) this.removeAttribute(a); else this.setAttribute(a, v); } });
    \\  });
    \\  var HE = HTMLElement.prototype;
    \\  // dataset: the data-* attributes as a live map, camelCase to kebab.
    \\  if (!('dataset' in HE)) {
    \\    var kebab = function (k) { return String(k).replace(/[A-Z]/g, function (c) { return '-' + c.toLowerCase(); }); };
    \\    var camel = function (n) { return n.replace(/-([a-z])/g, function (m, c) { return c.toUpperCase(); }); };
    \\    var dsKeys = function (el) { return el.getAttributeNames().filter(function (n) { return n.indexOf('data-') === 0; }).map(function (n) { return camel(n.slice(5)); }); };
    \\    Object.defineProperty(HE, 'dataset', { configurable: true, get: function () {
    \\      var el = this;
    \\      if (el.__dataset) return el.__dataset;
    \\      var ds = new Proxy({}, {
    \\        get: function (t, k) { if (typeof k === 'symbol') return undefined; if (k === 'toJSON') return function () { var o = {}; dsKeys(el).forEach(function (n) { o[n] = el.getAttribute('data-' + kebab(n)); }); return o; }; var v = el.getAttribute('data-' + kebab(k)); return v === null ? undefined : v; },
    \\        set: function (t, k, v) { el.setAttribute('data-' + kebab(k), String(v)); return true; },
    \\        has: function (t, k) { return typeof k !== 'symbol' && el.hasAttribute('data-' + kebab(k)); },
    \\        deleteProperty: function (t, k) { el.removeAttribute('data-' + kebab(k)); return true; },
    \\        ownKeys: function () { return dsKeys(el); },
    \\        getOwnPropertyDescriptor: function (t, k) { var v = el.getAttribute('data-' + kebab(k)); return v === null ? undefined : { value: v, writable: true, enumerable: true, configurable: true }; }
    \\      });
    \\      def(el, '__dataset', ds);
    \\      return ds;
    \\    } });
    \\  }
    \\  if (!('dataset' in SVGElement.prototype)) Object.defineProperty(SVGElement.prototype, 'dataset', Object.getOwnPropertyDescriptor(HE, 'dataset'));
    \\  // Collections are arrays here; the names still resolve and match.
    \\  if (miss('NodeList')) { var NL = function NodeList() {}; NL.prototype = Array.prototype; def(g, 'NodeList', NL); }
    \\  if (miss('HTMLCollection')) { var HC = function HTMLCollection() {}; HC.prototype = Array.prototype; def(g, 'HTMLCollection', HC); }
    \\  // Collections are arrays here, so their `item` and `namedItem` live on the array's prototype (not enumerable).
    \\  if (!('item' in Array.prototype)) def(Array.prototype, 'item', function (i) { i = i >>> 0; return i < this.length ? this[i] : null; });
    \\  if (!('namedItem' in Array.prototype)) def(Array.prototype, 'namedItem', function (n) { n = String(n); if (!n) return null; for (var i = 0; i < this.length; i++) { var e = this[i]; if (e && e.getAttribute && (e.id === n || e.getAttribute('name') === n)) return e; } return null; });
    \\  if (miss('DOMStringMap')) def(g, 'DOMStringMap', function DOMStringMap() {});
    \\  // Element interfaces the table does not name: each an alias of the
    \\  // nearest it does (a button is an input here; the rest HTMLElement),
    \\  // so `instanceof` and `customElements.define(..., { extends })` work.
    \\  var alias = function (name, base) { if (miss(name)) def(g, name, base); };
    \\  ['HTMLButtonElement', 'HTMLSelectElement', 'HTMLTextAreaElement'].forEach(function (n) { alias(n, HTMLInputElement); });
    \\  alias('HTMLAreaElement', HTMLAnchorElement);
    \\  // The hyperlink element utils (HTML §4.6.3: HTMLHyperlinkElementUtils)
    \\  // on <a> and <area>: the parts of the resolved `href`, '' when it
    \\  // does not parse; a setter changes that part and writes the whole
    \\  // URL back to the attribute (a script makes an anchor to parse a
    \\  // URL: a widget read `pathname` of one, 2026-12-19).
    \\  if (typeof HTMLAnchorElement === 'function' && !('pathname' in HTMLAnchorElement.prototype)) {
    \\    var hlUrl = function (el) { var h = el.getAttribute('href'); if (h === null) return null; try { return new g.URL(h, el.ownerDocument && el.ownerDocument.baseURI || location.href); } catch (e) { return null; } };
    \\    ['protocol', 'username', 'password', 'host', 'hostname', 'port', 'pathname', 'search', 'hash'].forEach(function (k) {
    \\      Object.defineProperty(HTMLAnchorElement.prototype, k, { configurable: true, enumerable: true,
    \\        get: function () { var u = hlUrl(this); if (!u) return k === 'protocol' ? ':' : ''; return u[k]; },
    \\        set: function (v) { var u = hlUrl(this); if (!u) return; u[k] = v; this.setAttribute('href', u.href); } });
    \\    });
    \\    Object.defineProperty(HTMLAnchorElement.prototype, 'origin', { configurable: true, enumerable: true, get: function () { var u = hlUrl(this); return u ? u.origin : ''; } });
    \\    def(HTMLAnchorElement.prototype, 'toString', function toString() { return this.href; });
    \\  }
    \\  ['HTMLDivElement', 'HTMLSpanElement', 'HTMLParagraphElement', 'HTMLHeadingElement', 'HTMLUListElement', 'HTMLOListElement', 'HTMLLIElement', 'HTMLBodyElement', 'HTMLHeadElement', 'HTMLHtmlElement', 'HTMLLinkElement', 'HTMLStyleElement', 'HTMLTitleElement', 'HTMLBRElement', 'HTMLHRElement', 'HTMLPreElement', 'HTMLQuoteElement', 'HTMLLabelElement', 'HTMLFieldSetElement', 'HTMLLegendElement', 'HTMLDataListElement', 'HTMLOutputElement', 'HTMLProgressElement', 'HTMLMeterElement', 'HTMLDetailsElement', 'HTMLDialogElement', 'HTMLMenuElement', 'HTMLNavElement', 'HTMLIFrameElement', 'HTMLFrameElement', 'HTMLEmbedElement', 'HTMLObjectElement', 'HTMLParamElement', 'HTMLVideoElement', 'HTMLAudioElement', 'HTMLMediaElement', 'HTMLSourceElement', 'HTMLTrackElement', 'HTMLCanvasElement', 'HTMLMapElement', 'HTMLPictureElement', 'HTMLTableCaptionElement', 'HTMLTableColElement', 'HTMLTimeElement', 'HTMLDataElement', 'HTMLSlotElement', 'HTMLModElement', 'HTMLBaseElement', 'HTMLUnknownElement', 'HTMLDListElement', 'HTMLOptGroupElement', 'HTMLMarqueeElement', 'HTMLFontElement', 'HTMLDirectoryElement', 'HTMLFrameSetElement'].forEach(function (n) { alias(n, HTMLElement); });
    \\  ['SVGSVGElement', 'SVGGraphicsElement', 'SVGGElement', 'SVGPathElement', 'SVGCircleElement', 'SVGUseElement', 'SVGImageElement', 'SVGLineElement', 'SVGPolygonElement', 'SVGDefsElement', 'SVGSymbolElement', 'SVGTextElement', 'SVGAnimateElement', 'SVGForeignObjectElement'].forEach(function (n) { alias(n, SVGElement); });
    \\  ['CharacterData', 'ProcessingInstruction', 'CDATASection', 'XMLDocument', 'HTMLDocument'].forEach(function (n) { alias(n, typeof Document !== 'undefined' && n.indexOf('Document') >= 0 ? Document : Node); });
    \\  // A DOMMatrix that carries a 2D transform's six numbers (no geometry
    \\  // is done with it here beyond that).
    \\  if (miss('DOMMatrix')) {
    \\    var DM = function DOMMatrix(init) { var m = [1, 0, 0, 1, 0, 0]; if (typeof init === 'string' && init && init !== 'none') { var mm = init.match(/matrix\(([^)]*)\)/); if (mm) m = mm[1].split(',').map(Number); } else if (Array.isArray(init) && init.length >= 6) m = init.slice(0, 6); this.a = m[0]; this.b = m[1]; this.c = m[2]; this.d = m[3]; this.e = m[4]; this.f = m[5]; this.m11 = this.a; this.m12 = this.b; this.m21 = this.c; this.m22 = this.d; this.m41 = this.e; this.m42 = this.f; this.m13 = 0; this.m14 = 0; this.m23 = 0; this.m24 = 0; this.m31 = 0; this.m32 = 0; this.m33 = 1; this.m34 = 0; this.m43 = 0; this.m44 = 1; this.is2D = true; this.isIdentity = this.a === 1 && this.b === 0 && this.c === 0 && this.d === 1 && this.e === 0 && this.f === 0; };
    \\    DM.prototype = { constructor: DM, translate: function (x, y) { return new DM([this.a, this.b, this.c, this.d, this.e + (x || 0), this.f + (y || 0)]); }, scale: function (x, y) { y = y === undefined ? x : y; return new DM([this.a * x, this.b * x, this.c * y, this.d * y, this.e, this.f]); }, multiply: function (o) { return new DM([this.a * o.a + this.c * o.b, this.b * o.a + this.d * o.b, this.a * o.c + this.c * o.d, this.b * o.c + this.d * o.d, this.a * o.e + this.c * o.f + this.e, this.b * o.e + this.d * o.f + this.f]); }, inverse: function () { var det = this.a * this.d - this.b * this.c; if (!det) return new DM([NaN, NaN, NaN, NaN, NaN, NaN]); return new DM([this.d / det, -this.b / det, -this.c / det, this.a / det, (this.c * this.f - this.d * this.e) / det, (this.b * this.e - this.a * this.f) / det]); }, transformPoint: function (p) { p = p || {}; var x = p.x || 0, y = p.y || 0; return { x: this.a * x + this.c * y + this.e, y: this.b * x + this.d * y + this.f, z: 0, w: 1 }; }, toString: function () { return 'matrix(' + [this.a, this.b, this.c, this.d, this.e, this.f].join(', ') + ')'; }, toJSON: function () { return { a: this.a, b: this.b, c: this.c, d: this.d, e: this.e, f: this.f, is2D: true }; } };
    \\    DM.fromMatrix = function (o) { return new DM(o ? [o.a, o.b, o.c, o.d, o.e, o.f] : undefined); };
    \\    def(g, 'DOMMatrix', DM); def(g, 'DOMMatrixReadOnly', DM); def(g, 'WebKitCSSMatrix', DM);
    \\    def(g, 'DOMPoint', function DOMPoint(x, y, z, w) { this.x = x || 0; this.y = y || 0; this.z = z || 0; this.w = w === undefined ? 1 : w; });
    \\    def(g, 'DOMRect', function DOMRect(x, y, w, h) { this.x = x || 0; this.y = y || 0; this.width = w || 0; this.height = h || 0; this.left = this.x; this.top = this.y; this.right = this.x + this.width; this.bottom = this.y + this.height; });
    \\    def(g, 'DOMRectReadOnly', g.DOMRect);
    \\  }
    \\  var NP = Node.prototype;
    \\  if (!('getRootNode' in NP)) def(NP, 'getRootNode', function () { var n = this; while (n.parentNode) n = n.parentNode; return n; });
    \\  if (!('isConnected' in NP)) Object.defineProperty(NP, 'isConnected', { configurable: true, get: function () { return this.getRootNode() === this.ownerDocument || this === this.ownerDocument; } });
    \\  var EP = Element.prototype;
    \\  if (!('replaceChildren' in EP)) def(EP, 'replaceChildren', function () { while (this.firstChild) this.removeChild(this.firstChild); for (var i = 0; i < arguments.length; i++) this.appendChild(typeof arguments[i] === 'string' ? document.createTextNode(arguments[i]) : arguments[i]); });
    \\  if (!('insertAdjacentHTML' in EP)) def(EP, 'insertAdjacentHTML', function (where, html) { var t = document.createElement('template'); t.innerHTML = html; var frag = t.content || t; var nodes = Array.prototype.slice.call(frag.childNodes); var el = this; where = String(where).toLowerCase(); nodes.forEach(function (n) { if (where === 'beforebegin') el.parentNode.insertBefore(n, el); else if (where === 'afterbegin') el.insertBefore(n, el.firstChild); else if (where === 'beforeend') el.appendChild(n); else if (where === 'afterend') el.parentNode.insertBefore(n, el.nextSibling); }); });
    \\  if (!('insertAdjacentElement' in EP)) def(EP, 'insertAdjacentElement', function (where, n) { where = String(where).toLowerCase(); if (where === 'beforebegin') this.parentNode.insertBefore(n, this); else if (where === 'afterbegin') this.insertBefore(n, this.firstChild); else if (where === 'beforeend') this.appendChild(n); else if (where === 'afterend') this.parentNode.insertBefore(n, this.nextSibling); return n; });
    \\  if (!('insertAdjacentText' in EP)) def(EP, 'insertAdjacentText', function (where, s) { this.insertAdjacentElement(where, document.createTextNode(s)); });
    \\  if (!('inert' in HE)) Object.defineProperty(HE, 'inert', { configurable: true, get: function () { return this.hasAttribute('inert'); }, set: function (v) { if (v) this.setAttribute('inert', ''); else this.removeAttribute('inert'); } });
    \\  if (!('popover' in HE)) { Object.defineProperty(HE, 'popover', { configurable: true, get: function () { return this.getAttribute('popover'); }, set: function (v) { this.setAttribute('popover', v); } }); var popState = function (el, open) { if (!el.hasAttribute('popover')) throw new DOMException('Not a popover', 'NotSupportedError'); if (el.__popoverOpen() === open) return; var ev = new Event('beforetoggle', { cancelable: open }); ev.oldState = open ? 'closed' : 'open'; ev.newState = open ? 'open' : 'closed'; if (!el.dispatchEvent(ev) && open) return; el.__popoverOpen(open); var t = new Event('toggle'); t.oldState = ev.oldState; t.newState = ev.newState; setTimeout(function () { el.dispatchEvent(t); }, 0); }; def(HE, 'showPopover', function () { popState(this, true); }); def(HE, 'hidePopover', function () { popState(this, false); }); def(HE, 'togglePopover', function (force) { var open = typeof force === 'boolean' ? force : (force && typeof force === 'object' && 'force' in force ? !!force.force : !this.__popoverOpen()); popState(this, open); return this.__popoverOpen(); }); }
    \\  // details (HTML §4.11.1): `open` reflects the attribute (dialog's too);
    \\  // a change by it or by a click on the first summary fires `toggle` as a
    \\  // task, and opening one of a `name` group closes the rest. On any other
    \\  // element `open` is an ordinary property.
    \\  var fireToggle = function (el, open) { setTimeout(function () { var e = new Event('toggle'); e.oldState = open ? 'closed' : 'open'; e.newState = open ? 'open' : 'closed'; el.dispatchEvent(e); }, 0); };
    \\  var detailsChanged = function (el, open) { var nm = el.getAttribute('name'); if (open && nm) { var root = el.getRootNode(), all = root.querySelectorAll ? root.querySelectorAll('details[open]') : []; for (var i = 0; i < all.length; i++) if (all[i] !== el && all[i].getAttribute('name') === nm) { all[i].removeAttribute('open'); fireToggle(all[i], false); } } fireToggle(el, open); };
    \\  if (!('open' in HE)) Object.defineProperty(HE, 'open', { configurable: true, get: function () { var t = this.tagName; return t === 'DETAILS' || t === 'DIALOG' ? this.hasAttribute('open') : undefined; }, set: function (v) { var t = this.tagName; if (t !== 'DETAILS' && t !== 'DIALOG') { Object.defineProperty(this, 'open', { value: v, writable: true, configurable: true, enumerable: true }); return; } v = !!v; if (v === this.hasAttribute('open')) return; if (v) this.setAttribute('open', ''); else this.removeAttribute('open'); if (t === 'DETAILS') detailsChanged(this, v); } });
    \\  if (typeof document !== 'undefined' && document.addEventListener) document.addEventListener('click', function (e) { var s = e.target && e.target.closest ? e.target.closest('summary') : null, d = s && s.parentElement; if (!d || d.tagName !== 'DETAILS') return; var c = d.firstElementChild; while (c && c.tagName !== 'SUMMARY') c = c.nextElementSibling; if (c !== s) return; queueMicrotask(function () { if (!e.defaultPrevented) d.open = !d.open; }); }, true);
    \\  if (miss('reportError')) def(g, 'reportError', function (e) { console.error(String(e)); });
    \\  if (miss('queueMicrotask')) def(g, 'queueMicrotask', function (f) { Promise.resolve().then(f); });
    \\  if (miss('SharedArrayBuffer')) def(g, 'SharedArrayBuffer', ArrayBuffer);
    \\  // structuredClone (HTML §2.7.3 StructuredSerialize, within one realm):
    \\  // primitives and BigInt, Boolean/Number/String objects, Date, RegExp,
    \\  // ArrayBuffer and its views, Map, Set, Error, Blob and File, arrays and
    \\  // plain objects (own enumerable string keys), cycles and shared
    \\  // references kept; a function, a symbol, a node or another platform
    \\  // object is a DataCloneError. (It had been JSON's round trip.)
    \\  (function () {
    \\    var tag = function (v) { return Object.prototype.toString.call(v).slice(8, -1); };
    \\    var fail = function (what) { throw new DOMException(what + ' could not be cloned.', 'DataCloneError'); };
    \\    var clone = function (v, memo) {
    \\      if (v === null || (typeof v !== 'object' && typeof v !== 'function')) { if (typeof v === 'symbol') fail(String(v)); return v; }
    \\      if (typeof v === 'function') fail('function ' + (v.name || ''));
    \\      if (memo.has(v)) return memo.get(v);
    \\      var out, t = tag(v), i;
    \\      if (g.Node && v instanceof g.Node) fail('A node');
    \\      switch (t) {
    \\        case 'Boolean': case 'Number': case 'String': case 'BigInt': out = Object(v.valueOf()); memo.set(v, out); return out;
    \\        case 'Date': out = new Date(v.getTime()); memo.set(v, out); return out;
    \\        case 'RegExp': out = new RegExp(v.source, v.flags); memo.set(v, out); return out;
    \\        case 'ArrayBuffer': out = v.slice(0); memo.set(v, out); return out;
    \\        case 'DataView': out = new DataView(clone(v.buffer, memo), v.byteOffset, v.byteLength); memo.set(v, out); return out;
    \\        case 'Map': out = new Map(); memo.set(v, out); v.forEach(function (val, k) { out.set(clone(k, memo), clone(val, memo)); }); return out;
    \\        case 'Set': out = new Set(); memo.set(v, out); v.forEach(function (k) { out.add(clone(k, memo)); }); return out;
    \\        case 'Error': { var C = { EvalError: EvalError, RangeError: RangeError, ReferenceError: ReferenceError, SyntaxError: SyntaxError, TypeError: TypeError, URIError: URIError }[v.name] || Error; out = new C(v.message); memo.set(v, out); if ('cause' in v) out.cause = clone(v.cause, memo); if (typeof v.stack === 'string') Object.defineProperty(out, 'stack', { value: v.stack, writable: true, configurable: true }); return out; }
    \\        case 'Promise': case 'WeakMap': case 'WeakSet': case 'WeakRef': fail(t);
    \\      }
    \\      if (ArrayBuffer.isView(v)) { out = new v.constructor(clone(v.buffer, memo), v.byteOffset, v.length); memo.set(v, out); return out; }
    \\      if (g.File && v instanceof g.File) { out = new g.File([v._p], v.name, { type: v.type, lastModified: v.lastModified }); memo.set(v, out); return out; }
    \\      if (g.Blob && v instanceof g.Blob) { out = new g.Blob([v._p], { type: v.type }); memo.set(v, out); return out; }
    \\      if (Array.isArray(v)) { out = new Array(v.length); memo.set(v, out); for (i in v) if (Object.prototype.hasOwnProperty.call(v, i)) out[i] = clone(v[i], memo); return out; }
    \\      if (t !== 'Object' && t !== 'Arguments') fail(t);
    \\      out = {}; memo.set(v, out);
    \\      var ks = Object.keys(v); for (i = 0; i < ks.length; i++) out[ks[i]] = clone(v[ks[i]], memo);
    \\      return out;
    \\    };
    \\    def(g, 'structuredClone', function structuredClone(v) { if (!arguments.length) throw new TypeError("Failed to execute 'structuredClone' on 'Window': 1 argument required, but only 0 present."); return (v === null || typeof v !== 'object') && typeof v !== 'function' && typeof v !== 'symbol' ? v : clone(v, new Map()); });
    \\  })();
    \\  // Event interfaces a bundle constructs or tests with instanceof: each
    \\  // an Event of its type with its init dictionary's members.
    \\  var evIface = function (name, Base, fields) {
    \\    if (!miss(name)) return;
    \\    var C = function (type, init) { if (!(this instanceof C)) throw new TypeError("Failed to construct '" + name + "': Please use the 'new' operator"); if (!arguments.length) throw new TypeError("Failed to construct '" + name + "': 1 argument required, but only 0 present."); init = init || {}; var e = new Base(type, init); Object.setPrototypeOf(e, C.prototype); for (var k in fields) Object.defineProperty(e, k, { value: init[k] === undefined ? fields[k] : init[k], enumerable: true, configurable: true }); return e; };
    \\    C.prototype = Object.create(Base.prototype, { constructor: { value: C, writable: true, configurable: true } });
    \\    Object.defineProperty(C.prototype, Symbol.toStringTag, { value: name, configurable: true });
    \\    def(g, name, C);
    \\  };
    \\  evIface('ErrorEvent', Event, { message: '', filename: '', lineno: 0, colno: 0, error: undefined });
    \\  evIface('PromiseRejectionEvent', Event, { promise: undefined, reason: undefined });
    \\  evIface('PointerEvent', MouseEvent, { pointerId: 0, width: 1, height: 1, pressure: 0, tangentialPressure: 0, tiltX: 0, tiltY: 0, twist: 0, pointerType: '', isPrimary: false });
    \\  evIface('PageTransitionEvent', Event, { persisted: false });
    \\  evIface('HashChangeEvent', Event, { oldURL: '', newURL: '' });
    \\  evIface('PopStateEvent', Event, { state: null });
    \\  evIface('ProgressEvent', Event, { lengthComputable: false, loaded: 0, total: 0 });
    \\  evIface('StorageEvent', Event, { key: null, oldValue: null, newValue: null, url: '', storageArea: null });
    \\  evIface('TouchEvent', UIEvent, { touches: [], targetTouches: [], changedTouches: [], altKey: false, metaKey: false, ctrlKey: false, shiftKey: false });
    \\  evIface('SubmitEvent', Event, { submitter: null });
    \\  evIface('AnimationEvent', Event, { animationName: '', elapsedTime: 0, pseudoElement: '' });
    \\  evIface('TransitionEvent', Event, { propertyName: '', elapsedTime: 0, pseudoElement: '' });
    \\  evIface('WheelEvent', MouseEvent, { deltaX: 0, deltaY: 0, deltaZ: 0, deltaMode: 0 });
    \\  evIface('DragEvent', MouseEvent, { dataTransfer: null });
    \\  evIface('CloseEvent', Event, { wasClean: false, code: 0, reason: '' });
    \\  // MediaError (HTML §4.8.11.1): a site's video bundle reads its codes
    \\  // at load ("MediaError is not defined" stopped the bundle, 2026-12-18).
    \\  if (miss('MediaError')) { var MErr = function MediaError() { throw new TypeError('Illegal constructor'); }; ['MEDIA_ERR_ABORTED', 'MEDIA_ERR_NETWORK', 'MEDIA_ERR_DECODE', 'MEDIA_ERR_SRC_NOT_SUPPORTED'].forEach(function (k, i) { Object.defineProperty(MErr, k, { value: i + 1, enumerable: true }); Object.defineProperty(MErr.prototype, k, { value: i + 1, enumerable: true }); }); def(g, 'MediaError', MErr); }
    \\  if (miss('TimeRanges')) { var TR = function TimeRanges() { throw new TypeError('Illegal constructor'); }; def(g, 'TimeRanges', TR); }
    \\  // HTMLMediaElement's members (HTML §4.8.11) for an engine that plays
    \\  // no media: `canPlayType` says '' (cannot) for every type, `play()`
    \\  // rejects with NotSupportedError, the element stays paused with no
    \\  // data (readyState 0), and the attributes reflect. A site's video
    \\  // player called canPlayType and pause and stopped at "is not a
    \\  // function" (2026-12-18).
    \\  // HTMLImageElement's `decode()` (HTML §4.8.4.3): resolved once the
    \\  // host has the picture (`naturalWidth` above 0, or its `load`),
    \\  // rejected with EncodingError when it fails (`error`) or has no
    \\  // `src`. The host decodes what is near its document's view.
    \\  if (g.HTMLImageElement && !('decode' in HTMLImageElement.prototype)) def(HTMLImageElement.prototype, 'decode', function decode() { var img = this; return new Promise(function (res, rej) { var bad = function () { rej(new DOMException('The source image cannot be decoded.', 'EncodingError')); }; if (!img.getAttribute('src')) return bad(); if (img.naturalWidth > 0) return res(); var on = function (e) { img.removeEventListener('load', on); img.removeEventListener('error', on); if (e.type === 'load') res(); else bad(); }; img.addEventListener('load', on); img.addEventListener('error', on); }); });
    \\  if (g.HTMLMediaElement && !('canPlayType' in HTMLMediaElement.prototype)) (function (M) {
    \\    var st = new WeakMap(), S = function (el) { var s = st.get(el); if (!s) { s = { paused: true, time: 0, volume: 1, muted: null, rate: 1 }; st.set(el, s); } return s; };
    \\    var none = { length: 0, start: function () { throw new DOMException('The index is not in the allowed range.', 'IndexSizeError'); }, end: function () { throw new DOMException('The index is not in the allowed range.', 'IndexSizeError'); } };
    \\    [['NETWORK_EMPTY', 0], ['NETWORK_IDLE', 1], ['NETWORK_LOADING', 2], ['NETWORK_NO_SOURCE', 3], ['HAVE_NOTHING', 0], ['HAVE_METADATA', 1], ['HAVE_CURRENT_DATA', 2], ['HAVE_FUTURE_DATA', 3], ['HAVE_ENOUGH_DATA', 4]].forEach(function (c) { Object.defineProperty(M, c[0], { value: c[1], enumerable: true }); Object.defineProperty(M.prototype, c[0], { value: c[1], enumerable: true }); });
    \\    var P = M.prototype, acc = function (k, get, set) { Object.defineProperty(P, k, { configurable: true, enumerable: true, get: get, set: set }); };
    \\    def(P, 'canPlayType', function canPlayType() { return ''; });
    \\    def(P, 'play', function play() { return Promise.reject(new DOMException('The element has no supported sources.', 'NotSupportedError')); });
    \\    def(P, 'pause', function pause() { var s = S(this); if (!s.paused) { s.paused = true; this.dispatchEvent(new Event('pause')); } });
    \\    def(P, 'load', function load() { S(this).time = 0; });
    \\    def(P, 'fastSeek', function fastSeek(t) { S(this).time = +t || 0; });
    \\    def(P, 'addTextTrack', function addTextTrack(kind, label, lang) { return { kind: kind, label: label || '', language: lang || '', mode: 'hidden', cues: [], addCue: function () {}, removeCue: function () {} }; });
    \\    def(P, 'setSinkId', function setSinkId() { return Promise.resolve(); });
    \\    acc('paused', function () { return S(this).paused; });
    \\    acc('ended', function () { return false; });
    \\    acc('seeking', function () { return false; });
    \\    acc('readyState', function () { return 0; });
    \\    acc('networkState', function () { return this.hasAttribute('src') || this.querySelector('source') ? 3 : 0; });
    \\    acc('error', function () { return null; });
    \\    acc('duration', function () { return NaN; });
    \\    acc('currentTime', function () { return S(this).time; }, function (v) { S(this).time = +v || 0; });
    \\    acc('volume', function () { return S(this).volume; }, function (v) { v = +v; if (!(v >= 0 && v <= 1)) throw new DOMException('The volume provided is outside the range [0, 1].', 'IndexSizeError'); S(this).volume = v; });
    \\    acc('muted', function () { var s = S(this); return s.muted === null ? this.hasAttribute('muted') : s.muted; }, function (v) { S(this).muted = !!v; });
    \\    acc('playbackRate', function () { return S(this).rate; }, function (v) { S(this).rate = +v; });
    \\    acc('defaultPlaybackRate', function () { return 1; }, function () {});
    \\    acc('buffered', function () { return none; }); acc('played', function () { return none; }); acc('seekable', function () { return none; });
    \\    acc('currentSrc', function () { return this.src || ''; });
    \\    acc('textTracks', function () { return []; });
    \\    acc('srcObject', function () { return S(this).obj || null; }, function (v) { S(this).obj = v; });
    \\    ['src', 'preload', 'crossOrigin'].forEach(function (k) { if (k in P) return; var a = k === 'crossOrigin' ? 'crossorigin' : k; acc(k, function () { var v = this.getAttribute(a); return k === 'src' && v ? new URL(v, document.baseURI).href : (v === null ? (k === 'crossOrigin' ? null : '') : v); }, function (v) { if (v === null) this.removeAttribute(a); else this.setAttribute(a, v); }); });
    \\    ['autoplay', 'loop', 'controls', 'defaultMuted', 'playsInline'].forEach(function (k) { var a = k === 'defaultMuted' ? 'muted' : k.toLowerCase(); acc(k, function () { return this.hasAttribute(a); }, function (v) { if (v) this.setAttribute(a, ''); else this.removeAttribute(a); }); });
    \\    if (g.HTMLVideoElement) { var V = HTMLVideoElement.prototype; ['videoWidth', 'videoHeight'].forEach(function (k) { Object.defineProperty(V, k, { configurable: true, enumerable: true, get: function () { return 0; } }); }); Object.defineProperty(V, 'poster', { configurable: true, enumerable: true, get: function () { var v = this.getAttribute('poster'); return v ? new URL(v, document.baseURI).href : ''; }, set: function (v) { this.setAttribute('poster', v); } }); def(V, 'getVideoPlaybackQuality', function () { return { droppedVideoFrames: 0, totalVideoFrames: 0, creationTime: performance.now() }; }); def(V, 'requestVideoFrameCallback', function () { return 0; }); def(V, 'cancelVideoFrameCallback', function () {}); }
    \\  })(HTMLMediaElement);
    \\  // FileReader (File API §6) over the prelude's text Blobs: each read
    \\  // settles as a task (`loadstart`, `progress`, `load`, `loadend`).
    \\  if (miss('FileReader')) {
    \\    var FR = function FileReader() { var t = new EventTarget(); Object.setPrototypeOf(t, FR.prototype); t.readyState = 0; t.result = null; t.error = null; t.onload = t.onloadend = t.onloadstart = t.onprogress = t.onerror = t.onabort = null; return t; };
    \\    FR.prototype = Object.create(EventTarget.prototype, { constructor: { value: FR, writable: true, configurable: true } });
    \\    FR.EMPTY = FR.prototype.EMPTY = 0; FR.LOADING = FR.prototype.LOADING = 1; FR.DONE = FR.prototype.DONE = 2;
    \\    var frFire = function (r, type) { var ev = new g.ProgressEvent(type); var h = r['on' + type]; if (typeof h === 'function') h.call(r, ev); r.dispatchEvent(ev); };
    \\    var frRead = function (how) { return function (blob) { if (!(blob instanceof g.Blob)) throw new TypeError("Failed to execute 'read' on 'FileReader': parameter 1 is not of type 'Blob'."); if (this.readyState === 1) throw new DOMException('The object is already busy reading Blobs.', 'InvalidStateError'); var r = this; r.readyState = 1; r.result = null; __postTask(function () { frFire(r, 'loadstart'); var text = blob._p; if (how === 'text') r.result = text; else if (how === 'buffer') r.result = new TextEncoder().encode(text).buffer; else if (how === 'binary') r.result = __bin(new TextEncoder().encode(text)); else r.result = 'data:' + (blob.type || 'application/octet-stream') + ';base64,' + btoa(__bin(new TextEncoder().encode(text))); r.readyState = 2; frFire(r, 'progress'); frFire(r, 'load'); frFire(r, 'loadend'); }); }; };
    \\    var __bin = function (u) { var s = ''; for (var i = 0; i < u.length; i += 4096) s += String.fromCharCode.apply(null, u.subarray(i, i + 4096)); return s; };
    \\    def(FR.prototype, 'readAsText', frRead('text'));
    \\    def(FR.prototype, 'readAsArrayBuffer', frRead('buffer'));
    \\    def(FR.prototype, 'readAsBinaryString', frRead('binary'));
    \\    def(FR.prototype, 'readAsDataURL', frRead('url'));
    \\    def(FR.prototype, 'abort', function abort() { this.readyState = 2; this.result = null; });
    \\    def(g, 'FileReader', FR);
    \\  }
    \\  // Interfaces whose one object the window already has: named, so that
    \\  // `location instanceof Location` holds and a bundle's check finds them.
    \\  [['Location', 'location'], ['History', 'history'], ['Navigator', 'navigator'], ['Screen', 'screen'], ['Performance', 'performance'], ['Crypto', 'crypto'], ['VisualViewport', 'visualViewport'], ['CustomElementRegistry', 'customElements']].forEach(function (p) {
    \\    if (!miss(p[0]) || !g[p[1]] || typeof g[p[1]] !== 'object') return;
    \\    var C = function () { throw new TypeError('Illegal constructor'); };
    \\    Object.defineProperty(C, 'name', { value: p[0] });
    \\    var proto = Object.getPrototypeOf(g[p[1]]);
    \\    if (proto === Object.prototype) { proto = Object.create(Object.prototype); Object.setPrototypeOf(g[p[1]], proto); }
    \\    def(proto, 'constructor', C); Object.defineProperty(proto, Symbol.toStringTag, { value: p[0], configurable: true });
    \\    C.prototype = proto;
    \\    def(g, p[0], C);
    \\  });
    \\  // User timing (User Timing 3): marks and measures as entries, read by
    \\  // `getEntries*` and delivered to PerformanceObservers of their type.
    \\  (function (perf) {
    \\    if (!perf || perf.__timing) return;
    \\    def(perf, '__timing', true);
    \\    var entries = [], observers = [];
    \\    var PE = function PerformanceEntry() { throw new TypeError('Illegal constructor'); };
    \\    def(PE.prototype, 'toJSON', function () { return { name: this.name, entryType: this.entryType, startTime: this.startTime, duration: this.duration, detail: this.detail }; });
    \\    var mk = function (C, name, type, start, dur, detail) { var e = Object.create(C.prototype); e.name = name; e.entryType = type; e.startTime = start; e.duration = dur; e.detail = detail === undefined ? null : detail; return e; };
    \\    var PM = function PerformanceMark(name, o) { o = o || {}; return mk(PM, String(name), 'mark', o.startTime === undefined ? perf.now() : +o.startTime, 0, o.detail); };
    \\    PM.prototype = Object.create(PE.prototype, { constructor: { value: PM, writable: true, configurable: true } });
    \\    var PMe = function PerformanceMeasure() { throw new TypeError('Illegal constructor'); };
    \\    PMe.prototype = Object.create(PE.prototype, { constructor: { value: PMe, writable: true, configurable: true } });
    \\    var notify = function (e) { observers.forEach(function (ob) { if (ob._types.indexOf(e.entryType) >= 0) { ob._q.push(e); if (!ob._sched) { ob._sched = true; __postTask(function () { ob._sched = false; var q = ob._q; ob._q = []; if (q.length) ob._cb(list(q), ob); }); } } }); };
    \\    var list = function (q) { return { getEntries: function () { return q.slice(); }, getEntriesByType: function (t) { return q.filter(function (e) { return e.entryType === t; }); }, getEntriesByName: function (n, t) { return q.filter(function (e) { return e.name === n && (!t || e.entryType === t); }); } }; };
    \\    var at = function (v) { if (v === undefined) return undefined; if (typeof v === 'number') return v; for (var i = entries.length - 1; i >= 0; i--) if (entries[i].entryType === 'mark' && entries[i].name === v) return entries[i].startTime; if (v in perf.timing) return 0; throw new DOMException("The mark '" + v + "' does not exist.", 'SyntaxError'); };
    \\    def(perf, 'mark', function mark(name, o) { var e = new PM(name, o); entries.push(e); notify(e); return e; });
    \\    def(perf, 'measure', function measure(name, a, b) { var start, end, detail; if (a && typeof a === 'object') { start = at(a.start); end = a.end !== undefined ? at(a.end) : a.duration !== undefined ? start + a.duration : undefined; detail = a.detail; } else { start = at(a); end = at(b); } if (start === undefined) start = 0; if (end === undefined) end = perf.now(); var e = mk(PMe, String(name), 'measure', start, end - start, detail); entries.push(e); notify(e); return e; });
    \\    def(perf, 'getEntries', function getEntries() { return entries.slice(); });
    \\    def(perf, 'getEntriesByType', function getEntriesByType(t) { return entries.filter(function (e) { return e.entryType === t; }); });
    \\    def(perf, 'getEntriesByName', function getEntriesByName(n, t) { return entries.filter(function (e) { return e.name === n && (!t || e.entryType === t); }); });
    \\    def(perf, 'clearMarks', function clearMarks(n) { entries = entries.filter(function (e) { return e.entryType !== 'mark' || (n !== undefined && e.name !== n); }); });
    \\    def(perf, 'clearMeasures', function clearMeasures(n) { entries = entries.filter(function (e) { return e.entryType !== 'measure' || (n !== undefined && e.name !== n); }); });
    \\    var PO = function PerformanceObserver(cb) { if (typeof cb !== 'function') throw new TypeError("Failed to construct 'PerformanceObserver': The callback provided as parameter 1 is not a function."); this._cb = cb; this._types = []; this._q = []; this._sched = false; };
    \\    def(PO.prototype, 'observe', function observe(o) { o = o || {}; var ts = o.entryTypes ? o.entryTypes.slice() : o.type ? [o.type] : []; var self = this; ts.forEach(function (t) { if (self._types.indexOf(t) < 0) self._types.push(t); }); if (observers.indexOf(this) < 0) observers.push(this); if (o.buffered) entries.forEach(function (e) { if (self._types.indexOf(e.entryType) >= 0) notify(e); }); });
    \\    def(PO.prototype, 'disconnect', function disconnect() { var i = observers.indexOf(this); if (i >= 0) observers.splice(i, 1); this._q = []; });
    \\    def(PO.prototype, 'takeRecords', function takeRecords() { var q = this._q; this._q = []; return q; });
    \\    PO.supportedEntryTypes = Object.freeze(['mark', 'measure']);
    \\    def(g, 'PerformanceObserver', PO); def(g, 'PerformanceEntry', PE); def(g, 'PerformanceMark', PM); def(g, 'PerformanceMeasure', PMe);
    \\  })(g.performance);
    \\  // crypto.subtle.digest (WebCrypto §14.3.5) is std's SHA family; the
    \\  // rest of SubtleCrypto (keys, signing, ciphers) is not built and says
    \\  // so by rejecting with NotSupportedError.
    \\  if (g.crypto && g.crypto.subtle && !g.crypto.subtle.__real) {
    \\    var sub = {}, nope = function (k) { return function () { return Promise.reject(new DOMException('SubtleCrypto.' + k + ' is not supported in this browser', 'NotSupportedError')); }; };
    \\    ['encrypt', 'decrypt', 'sign', 'verify', 'generateKey', 'deriveKey', 'deriveBits', 'importKey', 'exportKey', 'wrapKey', 'unwrapKey'].forEach(function (k) { def(sub, k, nope(k)); });
    \\    def(sub, 'digest', function digest(alg, data) { try { var name = String(typeof alg === 'object' && alg ? alg.name : alg).toUpperCase(); var u = data instanceof ArrayBuffer ? new Uint8Array(data) : ArrayBuffer.isView(data) ? new Uint8Array(data.buffer, data.byteOffset, data.byteLength) : null; if (!u) throw new TypeError("Failed to execute 'digest' on 'SubtleCrypto': parameter 2 is not of type 'BufferSource'."); return Promise.resolve(__u8(__digest(name, u)).buffer); } catch (e) { return Promise.reject(e); } });
    \\    def(sub, '__real', true);
    \\    def(g.crypto, 'subtle', sub);
    \\  }
    \\  // matchMedia (CSSOM View §4.2): the query against the viewport now,
    \\  // read when asked (`__mediaMatches`, the style engine's own media
    \\  // queries); a listener hears nothing yet (the viewport rarely changes).
    \\  if (typeof __mediaMatches === 'function') {
    \\    var MQL = function MediaQueryList() { throw new TypeError('Illegal constructor'); };
    \\    MQL.prototype = Object.create(EventTarget.prototype, { constructor: { value: MQL, writable: true, configurable: true } });
    \\    Object.defineProperty(MQL.prototype, 'matches', { configurable: true, enumerable: true, get: function () { return __mediaMatches(this.media); } });
    \\    def(MQL.prototype, 'addListener', function addListener(f) { this.addEventListener('change', f); });
    \\    def(MQL.prototype, 'removeListener', function removeListener(f) { this.removeEventListener('change', f); });
    \\    def(g, 'MediaQueryList', MQL);
    \\    def(g, 'matchMedia', function matchMedia(q) { if (!arguments.length) throw new TypeError("Failed to execute 'matchMedia' on 'Window': 1 argument required, but only 0 present."); var m = new EventTarget(); Object.setPrototypeOf(m, MQL.prototype); Object.defineProperty(m, 'media', { value: String(q), enumerable: true }); m.onchange = null; return m; });
    \\  }
    \\})();
;

test "the prelude is one balanced script" {
    var depth: i32 = 0;
    for (source) |c| {
        if (c == '{') depth += 1;
        if (c == '}') depth -= 1;
    }
    try std.testing.expectEqual(@as(i32, 0), depth);
}
