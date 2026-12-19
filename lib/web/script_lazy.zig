//! The platform's larger JavaScript-written APIs, installed on first
//! touch rather than by every page's prelude. Each source is a script
//! whose completion value is `function (g) { ... }`: called with the
//! global, it defines its interfaces there and returns what the rest of
//! the platform needs from it. The prelude puts a getter on the global
//! (and stand-ins on the prototypes) for each name a chunk defines; the
//! first read runs the chunk through `__lazy(i)` and every later read is
//! a plain property. A page that never names a stream or an attribute
//! node pays nothing for them (the prelude is paid by every page).
const std = @import("std");

pub const Chunk = enum(u8) { streams = 0, attrs = 1, intl = 2 };

pub fn source(c: Chunk) []const u8 {
    return switch (c) {
        .streams => comptime minified(@import("script_streams.zig").source),
        .attrs => comptime minified(attrs_source),
        .intl => comptime minified(intl_source),
    };
}

/// A JavaScript source as the page image carries it: its comment lines
/// and indentation dropped at compile time (they are a sixth of the
/// text, and every byte of the image is a byte of each page's budget).
/// Only whole lines that start with `//` go, so a `//` inside a string
/// or a regular expression is never touched; the sources keep no
/// multi-line template literals, whose indentation would be content.
pub fn minified(comptime src: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(50_000_000);
        var out: [src.len]u8 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, src, '\n');
        while (it.next()) |line| {
            const t = std.mem.trimStart(u8, line, " ");
            if (t.len == 0 or std.mem.startsWith(u8, t, "//")) continue;
            @memcpy(out[n..][0..t.len], t);
            n += t.len;
            out[n] = '\n';
            n += 1;
        }
        const final: [n]u8 = out[0..n].*;
        return &final;
    }
}

test "a minified source drops comment lines and indentation, nothing else" {
    try std.testing.expectEqualStrings("var a = '// kept';\nf(1); // trailing kept\n", comptime minified("  // gone\n    var a = '// kept';\n\n  f(1); // trailing kept\n"));
}

/// Attribute nodes (DOM §4.9.2 NamedNodeMap, §4.9.2 Attr): the element
/// keeps its attributes as records, not nodes, so an `Attr` is an object
/// naming its element and qualified name, made once per pair (a map per
/// element) so that `getAttributeNode(n) === getAttributeNode(n)`. An
/// attribute removed from its element leaves the node detached with the
/// last value it had; one a script created (`createAttribute`) holds its
/// own value until `setAttributeNode` binds it. `element.attributes` is a
/// live `NamedNodeMap`: a Proxy over an object of that prototype whose
/// indexed and named properties read the element as it is now (WebIDL
/// §3.9 legacy platform objects: indices enumerable, names not, names
/// shadowed by the prototype's members). `__attrs(el)` is the native
/// that lists an element's attributes.
pub const attrs_source =
    \\(function (g) {
    \\  var def = function (o, k, v) { Object.defineProperty(o, k, { value: v, writable: true, configurable: true, enumerable: false }); };
    \\  var NSS = { xlink: 'http://www.w3.org/1999/xlink', xml: 'http://www.w3.org/XML/1998/namespace', xmlns: 'http://www.w3.org/2000/xmlns/' };
    \\  var domErr = function (name, msg) { return new DOMException(msg, name); };
    \\  // An element's attributes now: { html, list: [{ q, l, p, n, v }] }.
    \\  var read = function (el) {
    \\    var a = __attrs(el), out = [];
    \\    for (var i = 1; i < a.length; i += 5) out.push({ q: a[i], l: a[i + 1], p: a[i + 2], n: a[i + 3], v: a[i + 4] });
    \\    return { html: a[0], list: out };
    \\  };
    \\  var find = function (el, q) { var r = read(el); for (var i = 0; i < r.list.length; i++) if (r.list[i].q === q) return r.list[i]; return null; };
    \\  // Attr's state: el (the element it is bound to, or null), q (the
    \\  // qualified name), l, p, n, v (its value while detached or as last read).
    \\  var st = new WeakMap(), nodes = new WeakMap();
    \\  var Attr = function Attr() { throw new TypeError('Illegal constructor'); };
    \\  Attr.prototype = Object.create(Node.prototype, { constructor: { value: Attr, writable: true, configurable: true } });
    \\  Object.setPrototypeOf(Attr, Node);
    \\  var make = function (s) { var a = Object.create(Attr.prototype); st.set(a, s); return a; };
    \\  var S = function (a) { var s = st.get(a); if (!s) throw new TypeError('Illegal invocation'); live(s); return s; };
    \\  // A bound node whose attribute is gone is detached, keeping its last value.
    \\  var live = function (s) { if (!s.el) return; var r = find(s.el, s.q); if (r) s.v = r.v; else s.el = null; };
    \\  var nodeFor = function (el, r) {
    \\    var m = nodes.get(el); if (!m) { m = new Map(); nodes.set(el, m); }
    \\    var a = m.get(r.q); if (a) { var s = st.get(a); if (s.el === el) { s.v = r.v; return a; } }
    \\    a = make({ el: el, q: r.q, l: r.l, p: r.p, n: r.n, v: r.v }); m.set(r.q, a); return a;
    \\  };
    \\  var getter = function (k, f, set) { Object.defineProperty(Attr.prototype, k, { configurable: true, enumerable: true, get: f, set: set }); };
    \\  var setValue = function (v) { var s = S(this); v = String(v); if (s.el) { if (s.n === null) s.el.setAttribute(s.q, v); else s.el.setAttributeNS(s.n, s.q, v); } s.v = v; };
    \\  getter('name', function () { return S(this).q; });
    \\  getter('localName', function () { return S(this).l; });
    \\  getter('prefix', function () { return S(this).p; });
    \\  getter('namespaceURI', function () { return S(this).n; });
    \\  getter('value', function () { return S(this).v; }, setValue);
    \\  getter('ownerElement', function () { return S(this).el; });
    \\  getter('specified', function () { S(this); return true; });
    \\  // The Node members an attribute answers itself (it has no tree).
    \\  getter('nodeType', function () { S(this); return 2; });
    \\  getter('nodeName', function () { return S(this).q; });
    \\  getter('nodeValue', function () { return S(this).v; }, setValue);
    \\  getter('textContent', function () { return S(this).v; }, setValue);
    \\  ['parentNode', 'parentElement', 'firstChild', 'lastChild', 'previousSibling', 'nextSibling'].forEach(function (k) { getter(k, function () { S(this); return null; }); });
    \\  getter('childNodes', function () { S(this); return []; });
    \\  getter('ownerDocument', function () { var s = S(this); return s.el ? s.el.ownerDocument : (s.doc || document); });
    \\  getter('isConnected', function () { S(this); return false; });
    \\  getter('baseURI', function () { var s = S(this); return (s.el ? s.el.ownerDocument : document).baseURI; });
    \\  def(Attr.prototype, 'hasChildNodes', function hasChildNodes() { S(this); return false; });
    \\  def(Attr.prototype, 'getRootNode', function getRootNode() { S(this); return this; });
    \\  def(Attr.prototype, 'isSameNode', function isSameNode(o) { return this === o; });
    \\  def(Attr.prototype, 'isEqualNode', function isEqualNode(o) { var s = S(this); if (!o || !st.get(o)) return false; var t = S(o); return s.l === t.l && s.n === t.n && s.v === t.v; });
    \\  def(Attr.prototype, 'contains', function contains(o) { return this === o; });
    \\  def(Attr.prototype, 'cloneNode', function cloneNode() { var s = S(this); return make({ el: null, q: s.q, l: s.l, p: s.p, n: s.n, v: s.v, doc: s.el ? s.el.ownerDocument : s.doc }); });
    \\  def(Attr.prototype, 'normalize', function normalize() {});
    \\  ['appendChild', 'insertBefore', 'replaceChild', 'removeChild'].forEach(function (k) { def(Attr.prototype, k, function () { throw domErr('HierarchyRequestError', k + ': an attribute has no children'); }); });
    \\  Object.defineProperty(Attr.prototype, Symbol.toStringTag, { value: 'Attr', configurable: true });
    \\  // Element's attribute-node methods (DOM §4.9).
    \\  var E = Element.prototype;
    \\  var byNs = function (el, ns, local) { ns = ns === undefined || ns === null || ns === '' ? null : String(ns); local = String(local); var l = read(el).list; for (var i = 0; i < l.length; i++) if (l[i].n === ns && l[i].l === local) return l[i]; return null; };
    \\  var lower = function (el, name) { name = String(name); return read(el).html ? name.toLowerCase() : name; };
    \\  def(E, 'getAttributeNode', function getAttributeNode(name) { var r = find(this, lower(this, name)); return r ? nodeFor(this, r) : null; });
    \\  def(E, 'getAttributeNodeNS', function getAttributeNodeNS(ns, local) { var r = byNs(this, ns, local); return r ? nodeFor(this, r) : null; });
    \\  var bind = function (el, attr) {
    \\    var s = st.get(attr); if (!s) throw new TypeError("Failed to execute 'setAttributeNode' on 'Element': parameter 1 is not of type 'Attr'.");
    \\    live(s);
    \\    if (s.el && s.el !== el) throw domErr('InUseAttributeError', 'The attribute is in use by another element.');
    \\    var old = byNs(el, s.n, s.l);
    \\    if (old && old.q === s.q && s.el === el) return attr;
    \\    var oldNode = old ? nodeFor(el, old) : null;
    \\    if (oldNode) { var os = st.get(oldNode); os.v = old.v; os.el = null; }
    \\    if (s.n === null) el.setAttribute(s.q, s.v); else el.setAttributeNS(s.n, s.q, s.v);
    \\    s.el = el;
    \\    var m = nodes.get(el); if (!m) { m = new Map(); nodes.set(el, m); } m.set(s.q, attr);
    \\    return oldNode;
    \\  };
    \\  def(E, 'setAttributeNode', function setAttributeNode(attr) { return bind(this, attr); });
    \\  def(E, 'setAttributeNodeNS', function setAttributeNodeNS(attr) { return bind(this, attr); });
    \\  def(E, 'removeAttributeNode', function removeAttributeNode(attr) {
    \\    var s = st.get(attr); if (!s) throw new TypeError("Failed to execute 'removeAttributeNode' on 'Element': parameter 1 is not of type 'Attr'.");
    \\    live(s);
    \\    if (s.el !== this) throw domErr('NotFoundError', 'The attribute is not an attribute of this element.');
    \\    if (s.n === null) this.removeAttribute(s.q); else this.removeAttributeNS(s.n, s.l);
    \\    s.el = null;
    \\    return attr;
    \\  });
    \\  var D = Document.prototype;
    \\  // DOM's valid attribute local name (whatwg/dom#1079): no white space, NUL, `/`, `=` or `>`.
    \\  var nameOk = /^[^\t\n\f\r \/=>\0]+$/;
    \\  def(D, 'createAttribute', function createAttribute(name) {
    \\    name = String(name);
    \\    if (!nameOk.test(name)) throw domErr('InvalidCharacterError', "Failed to execute 'createAttribute' on 'Document': The localName provided ('" + name + "') contains an invalid character.");
    \\    if (this.contentType === undefined || this.contentType === 'text/html') name = name.toLowerCase();
    \\    return make({ el: null, q: name, l: name, p: null, n: null, v: '', doc: this });
    \\  });
    \\  def(D, 'createAttributeNS', function createAttributeNS(ns, qname) {
    \\    qname = String(qname); ns = ns === undefined || ns === null || ns === '' ? null : String(ns);
    \\    if (!nameOk.test(qname)) throw domErr('InvalidCharacterError', 'not a valid name');
    \\    var i = qname.indexOf(':'), p = i < 0 ? null : qname.slice(0, i), l = i < 0 ? qname : qname.slice(i + 1);
    \\    if (i >= 0 && (l.indexOf(':') >= 0 || !l || !p)) throw domErr('InvalidCharacterError', 'not a valid qualified name');
    \\    if (p !== null && ns === null) throw domErr('NamespaceError', 'a prefix needs a namespace');
    \\    if (p === 'xml' && ns !== NSS.xml) throw domErr('NamespaceError', 'the xml prefix is for the XML namespace');
    \\    if ((p === 'xmlns' || qname === 'xmlns') !== (ns === NSS.xmlns)) throw domErr('NamespaceError', 'xmlns is for the XMLNS namespace');
    \\    return make({ el: null, q: qname, l: l, p: p, n: ns, v: '', doc: this });
    \\  });
    \\  // NamedNodeMap (DOM §4.9.1).
    \\  var NNM = function NamedNodeMap() { throw new TypeError('Illegal constructor'); };
    \\  var owner = new WeakMap(), maps = new WeakMap();
    \\  var O = function (m) { var el = owner.get(m); if (!el) throw new TypeError('Illegal invocation'); return el; };
    \\  var P = NNM.prototype;
    \\  Object.defineProperty(P, 'length', { configurable: true, enumerable: true, get: function () { return read(O(this)).list.length; } });
    \\  def(P, 'item', function item(i) { var el = O(this); var l = read(el).list; i = i >>> 0; return i < l.length ? nodeFor(el, l[i]) : null; });
    \\  def(P, 'getNamedItem', function getNamedItem(q) { var el = O(this); return el.getAttributeNode(q); });
    \\  def(P, 'getNamedItemNS', function getNamedItemNS(ns, l) { var el = O(this); return el.getAttributeNodeNS(ns, l); });
    \\  def(P, 'setNamedItem', function setNamedItem(a) { return bind(O(this), a); });
    \\  def(P, 'setNamedItemNS', function setNamedItemNS(a) { return bind(O(this), a); });
    \\  def(P, 'removeNamedItem', function removeNamedItem(q) { var el = O(this); var a = el.getAttributeNode(q); if (!a) throw domErr('NotFoundError', "Failed to execute 'removeNamedItem' on 'NamedNodeMap': No item with name '" + q + "' was found."); return el.removeAttributeNode(a); });
    \\  def(P, 'removeNamedItemNS', function removeNamedItemNS(ns, l) { var el = O(this); var a = el.getAttributeNodeNS(ns, l); if (!a) throw domErr('NotFoundError', 'No item with that name was found.'); return el.removeAttributeNode(a); });
    \\  P[Symbol.iterator] = Array.prototype.values;
    \\  Object.defineProperty(P, Symbol.toStringTag, { value: 'NamedNodeMap', configurable: true });
    \\  var isIndex = function (k) { return typeof k === 'string' && /^(0|[1-9][0-9]*)$/.test(k) && +k < 4294967295; };
    \\  // The supported property names: each qualified name once, in order;
    \\  // on an HTML element in an HTML document only the all-lowercase ones.
    \\  var names = function (el) { var r = read(el), seen = [], out = []; r.list.forEach(function (x) { if (seen.indexOf(x.q) >= 0) return; seen.push(x.q); if (r.html && /[A-Z]/.test(x.q)) return; out.push(x.q); }); return out; };
    \\  var named = function (t, k) { return typeof k === 'string' && !isIndex(k) && !(k in t); };
    \\  var traps = {
    \\    get: function (t, k, r) { var el = owner.get(t); if (isIndex(k)) { var l = read(el).list; return +k < l.length ? nodeFor(el, l[+k]) : undefined; } if (named(t, k)) { var a = el.getAttributeNode(k); if (a && names(el).indexOf(k) >= 0) return a; } return Reflect.get(t, k, r); },
    \\    has: function (t, k) { var el = owner.get(t); if (isIndex(k)) return +k < read(el).list.length; if (named(t, k) && names(el).indexOf(k) >= 0) return true; return Reflect.has(t, k); },
    \\    ownKeys: function (t) { var el = owner.get(t), n = read(el).list.length, ks = []; for (var i = 0; i < n; i++) ks.push(String(i)); names(el).forEach(function (q) { if (!(q in t)) ks.push(q); }); return ks.concat(Reflect.ownKeys(t)); },
    \\    getOwnPropertyDescriptor: function (t, k) { var el = owner.get(t); if (isIndex(k)) { var l = read(el).list; return +k < l.length ? { value: nodeFor(el, l[+k]), writable: false, enumerable: true, configurable: true } : undefined; } if (named(t, k) && names(el).indexOf(k) >= 0) return { value: el.getAttributeNode(k), writable: false, enumerable: false, configurable: true }; return Reflect.getOwnPropertyDescriptor(t, k); },
    \\    set: function (t, k, v, r) { if (isIndex(k)) return false; return Reflect.set(t, k, v, r); },
    \\    defineProperty: function (t, k, d) { if (isIndex(k)) return false; var el = owner.get(t); if (named(t, k) && names(el).indexOf(k) >= 0) return false; return Reflect.defineProperty(t, k, d); },
    \\    deleteProperty: function (t, k) { var el = owner.get(t); if (isIndex(k)) return +k >= read(el).list.length; if (named(t, k) && names(el).indexOf(k) >= 0) return false; return Reflect.deleteProperty(t, k); }
    \\  };
    \\  Object.defineProperty(E, 'attributes', { configurable: true, enumerable: true, get: function () {
    \\    if (!(this instanceof Element)) throw new TypeError('Illegal invocation');
    \\    var m = maps.get(this); if (m) return m;
    \\    var t = Object.create(P);
    \\    m = new Proxy(t, traps); owner.set(m, this); owner.set(t, this); maps.set(this, m);
    \\    return m;
    \\  } });
    \\  def(g, 'Attr', Attr);
    \\  def(g, 'NamedNodeMap', NNM);
    \\  return {};
    \\})
;

/// Intl (ECMA-402) in English: NumberFormat, PluralRules, DateTimeFormat,
/// Collator, ListFormat and RelativeTimeFormat (Segmenter, DisplayNames
/// and Locale are not built: the page image has no room to spare), and the language's toLocaleString methods through
/// them. Installed on the first read of `Intl` or of a toLocale method.
pub const intl_source =
    \\(function (g) {
    \\  // Intl (ECMA-402) in English, whatever the locale asked for: the forms
    \\  // of CLDR's en and en-US locales (their release in
    \\  // third_party/cldr/README.md). Each constructor validates its options
    \\  // as §11-§17 say for the ones it knows and reports `en` (or `en-US`)
    \\  // in resolvedOptions; a locale argument is read only for its shape.
    \\  var def = function (o, k, v) { Object.defineProperty(o, k, { value: v, writable: true, configurable: true, enumerable: false }); };
    \\  var opt = function (o, k, allowed, dflt) { var v = o[k]; if (v === undefined) return dflt; v = String(v); if (allowed && allowed.indexOf(v) < 0) throw new RangeError('Value ' + v + ' out of range for Intl options property ' + k); return v; };
    \\  var num = function (o, k, lo, hi, dflt) { var v = o[k]; if (v === undefined) return dflt; v = Number(v); if (isNaN(v) || v < lo || v > hi) throw new RangeError(k + ' value is out of range.'); return Math.floor(v); };
    \\  var locale = function (l) { if (Array.isArray(l)) l = l[0]; if (l !== undefined && typeof l !== 'string' && !(l && typeof l === 'object')) throw new TypeError('Incorrect locale information provided'); return /^en(-US)?$/i.test(String(l || 'en-US')) ? 'en-US' : 'en-US'; };
    \\  var mustNew = function (self, C, name) { if (!(self instanceof C)) throw new TypeError("Constructor Intl." + name + " requires 'new'"); };
    \\  var group = function (s) { return s.replace(/\B(?=(\d{3})+(?!\d))/g, ','); };
    \\  // ---- NumberFormat (§16)
    \\  var symbols = { USD: '$', EUR: '€', GBP: '£', JPY: '¥', INR: '₹', CNY: 'CN¥', KRW: '₩', CAD: 'CA$', AUD: 'A$', MXN: 'MX$', BRL: 'R$', HKD: 'HK$', NZD: 'NZ$', ILS: '₪', VND: '₫', TWD: 'NT$', PHP: '₱' };
    \\  var cnames = { USD: 'US dollar', EUR: 'euro', GBP: 'British pound', JPY: 'Japanese yen', INR: 'Indian rupee', CNY: 'Chinese yuan', CAD: 'Canadian dollar', AUD: 'Australian dollar' };
    \\  // CLDR en's sanctioned units: short (one/other), narrow, long (one,
    \\  // other), and the form after a "per" when it is not the short one.
    \\  var UNITS = {};
    \\  ('acre:ac:ac:acre:acres;bit:bit:bit:bit:bits;byte:byte:B:byte:bytes;celsius:°C:°C:degree Celsius:degrees Celsius;centimeter:cm:cm:centimeter:centimeters;' +
    \\   'day:day/days:d:day:days:d;degree:deg:°:degree:degrees;fahrenheit:°F:°:degree Fahrenheit:degrees Fahrenheit;fluid-ounce:fl oz:fl oz:fluid ounce:fluid ounces;' +
    \\   'foot:ft:′:foot:feet;gallon:gal:gal:gallon:gallons;gigabit:Gb:Gb:gigabit:gigabits;gigabyte:GB:GB:gigabyte:gigabytes;gram:g:g:gram:grams;hectare:ha:ha:hectare:hectares;' +
    \\   'hour:hr:h:hour:hours:h;inch:in:″:inch:inches;kilobit:kb:kb:kilobit:kilobits;kilobyte:kB:kB:kilobyte:kilobytes;kilogram:kg:kg:kilogram:kilograms;kilometer:km:km:kilometer:kilometers;' +
    \\   'liter:L:L:liter:liters;megabit:Mb:Mb:megabit:megabits;megabyte:MB:MB:megabyte:megabytes;meter:m:m:meter:meters;microsecond:μs:μs:microsecond:microseconds;mile:mi:mi:mile:miles;' +
    \\   'mile-scandinavian:smi:smi:mile-scandinavian:miles-scandinavian;milliliter:mL:mL:milliliter:milliliters;millimeter:mm:mm:millimeter:millimeters;millisecond:ms:ms:millisecond:milliseconds;' +
    \\   'minute:min:m:minute:minutes:min;month:mth/mths:m:month:months:m;nanosecond:ns:ns:nanosecond:nanoseconds;ounce:oz:oz:ounce:ounces;percent:%:%:percent:percent;petabyte:PB:PB:petabyte:petabytes;' +
    \\   'pound:lb:#:pound:pounds;second:sec:s:second:seconds:s;stone:st:st:stone:stones;terabit:Tb:Tb:terabit:terabits;terabyte:TB:TB:terabyte:terabytes;week:wk/wks:w:week:weeks:w;yard:yd:yd:yard:yards;year:yr/yrs:y:year:years:y').split(';').forEach(function (e) {
    \\    var f = e.split(':'), s = f[1].split('/'); UNITS[f[0]] = { s1: s[0], sn: s[1] || s[0], n: f[2], l1: f[3], ln: f[4], per: f[5] || s[0] };
    \\  });
    \\  var unitOk = function (u) { var p = u.split('-per-'); return p.length === 1 ? UNITS.hasOwnProperty(u) : p.length === 2 && UNITS.hasOwnProperty(p[0]) && UNITS.hasOwnProperty(p[1]); };
    \\  // A unit's words after a formatted number (`one`: CLDR en's plural
    \\  // "one"): [the space before, the words].
    \\  var unitWords = function (r, one) {
    \\    var p = r.unit.split('-per-'), u = UNITS[p[0]], d = r.unitDisplay;
    \\    if (r.unit === 'kilometer-per-hour') return d === 'long' ? [' ', one ? 'kilometer per hour' : 'kilometers per hour'] : [d === 'narrow' ? '' : ' ', 'km/h'];
    \\    if (r.unit === 'mile-per-hour') return d === 'long' ? [' ', one ? 'mile per hour' : 'miles per hour'] : [d === 'narrow' ? '' : ' ', 'mph'];
    \\    if (p.length === 2) return d === 'long' ? [' ', (one ? u.l1 : u.ln) + ' per ' + UNITS[p[1]].l1] : [d === 'narrow' ? '' : ' ', (d === 'narrow' ? u.n : one ? u.s1 : u.sn) + '/' + UNITS[p[1]].per];
    \\    if (d === 'long') return [' ', one ? u.l1 : u.ln];
    \\    if (d === 'narrow') return [u.n === 'fl oz' || u.n === 'bit' ? ' ' : '', u.n];
    \\    return [u.s1 === '%' || u.s1 === '°C' || u.s1 === '°F' ? '' : ' ', one ? u.s1 : u.sn];
    \\  };
    \\  var NF = function NumberFormat(locales, options) {
    \\    if (!(this instanceof NF)) return new NF(locales, options);
    \\    var o = options === undefined ? {} : Object(options);
    \\    var r = { locale: locale(locales), numberingSystem: 'latn' };
    \\    r.style = opt(o, 'style', ['decimal', 'percent', 'currency', 'unit'], 'decimal');
    \\    r.currency = o.currency === undefined ? undefined : String(o.currency).toUpperCase();
    \\    if (r.currency !== undefined && !/^[A-Z]{3}$/.test(r.currency)) throw new RangeError('Invalid currency code : ' + o.currency);
    \\    if (r.style === 'currency' && !r.currency) throw new TypeError('Currency code is required with currency style.');
    \\    r.currencyDisplay = opt(o, 'currencyDisplay', ['symbol', 'narrowSymbol', 'code', 'name'], 'symbol');
    \\    r.currencySign = opt(o, 'currencySign', ['standard', 'accounting'], 'standard');
    \\    r.unit = o.unit === undefined ? undefined : String(o.unit);
    \\    if (r.unit !== undefined && !unitOk(r.unit)) throw new RangeError('Invalid unit argument for Intl.NumberFormat() \'' + r.unit + '\'');
    \\    if (r.style === 'unit' && !r.unit) throw new TypeError('Unit is required with unit style.');
    \\    r.unitDisplay = opt(o, 'unitDisplay', ['short', 'narrow', 'long'], 'short');
    \\    if (r.style !== 'currency') { delete r.currency; delete r.currencyDisplay; delete r.currencySign; }
    \\    if (r.style !== 'unit') { delete r.unit; delete r.unitDisplay; }
    \\    r.notation = opt(o, 'notation', ['standard', 'scientific', 'engineering', 'compact'], 'standard');
    \\    if (r.notation === 'compact') r.compactDisplay = opt(o, 'compactDisplay', ['short', 'long'], 'short');
    \\    r.signDisplay = opt(o, 'signDisplay', ['auto', 'never', 'always', 'exceptZero', 'negative'], 'auto');
    \\    var ug = o.useGrouping; r.useGrouping = ug === undefined ? (r.notation === 'compact' ? 'min2' : 'auto') : ug === false || ug === 'false' ? false : ug === true || ug === 'true' ? 'always' : String(ug);
    \\    if (r.useGrouping !== false && ['always', 'auto', 'min2'].indexOf(r.useGrouping) < 0) throw new RangeError('Value ' + r.useGrouping + ' out of range for Intl.NumberFormat options property useGrouping');
    \\    r.minimumIntegerDigits = num(o, 'minimumIntegerDigits', 1, 21, 1);
    \\    var cd = r.style === 'currency' ? (r.currency === 'JPY' || r.currency === 'KRW' || r.currency === 'VND' ? 0 : 2) : 0;
    \\    var mnfdDefault = r.notation === 'compact' ? 0 : cd, mxfdDefault = r.notation === 'compact' ? 0 : r.style === 'currency' ? cd : r.style === 'percent' ? 0 : 3;
    \\    var hasSd = o.minimumSignificantDigits !== undefined || o.maximumSignificantDigits !== undefined;
    \\    var hasFd = o.minimumFractionDigits !== undefined || o.maximumFractionDigits !== undefined;
    \\    r.roundingPriority = opt(o, 'roundingPriority', ['auto', 'morePrecision', 'lessPrecision'], 'auto');
    \\    if (hasSd) {
    \\      r.minimumSignificantDigits = num(o, 'minimumSignificantDigits', 1, 21, 1);
    \\      r.maximumSignificantDigits = num(o, 'maximumSignificantDigits', r.minimumSignificantDigits, 21, 21);
    \\    }
    \\    if (!hasSd || r.roundingPriority !== 'auto') {
    \\      r.minimumFractionDigits = num(o, 'minimumFractionDigits', 0, 100, undefined);
    \\      r.maximumFractionDigits = num(o, 'maximumFractionDigits', 0, 100, undefined);
    \\      if (r.minimumFractionDigits === undefined) r.minimumFractionDigits = Math.min(mnfdDefault, r.maximumFractionDigits === undefined ? mnfdDefault : r.maximumFractionDigits);
    \\      if (r.maximumFractionDigits === undefined) r.maximumFractionDigits = Math.max(mxfdDefault, r.minimumFractionDigits);
    \\      if (r.minimumFractionDigits > r.maximumFractionDigits) throw new RangeError('maximumFractionDigits value is out of range.');
    \\    }
    \\    // Compact notation with no digit options rounds to the more precise of
    \\    // a whole number and two significant digits (§16.1.1 SetNumberFormatDigitOptions).
    \\    if (r.notation === 'compact' && !hasSd && !hasFd && r.roundingPriority === 'auto') { r.minimumSignificantDigits = 1; r.maximumSignificantDigits = 2; r.roundingPriority = 'morePrecision'; }
    \\    def(this, '__r', r);
    \\  };
    \\  // Rounding works on decimal digits, never on a scaled double: |x| as
    \\  // its shortest digits `ds` with the first at place `e` (x = d.ddd × 10^e).
    \\  var dec = function (x) { if (x === 0) return { ds: '0', e: 0 }; var s = x.toExponential(), i = s.indexOf('e'); return { ds: s.slice(0, i).replace('.', ''), e: Number(s.slice(i + 1)) }; };
    \\  // Keep the places from v.e down to m, rounding half away from zero.
    \\  var roundAt = function (v, m) {
    \\    var n = v.e - m + 1;
    \\    if (v.ds === '0') return { ds: '0', e: m > 0 ? m : 0, z: true };
    \\    if (n >= v.ds.length) return v;
    \\    if (n < 0) return { ds: '0', e: m, z: true };
    \\    var keep = v.ds.slice(0, n), up = v.ds.charCodeAt(n) >= 53;
    \\    if (n === 0) return up ? { ds: '1', e: m } : { ds: '0', e: m, z: true };
    \\    if (up) {
    \\      var a = keep.split(''), i = a.length - 1;
    \\      while (i >= 0 && a[i] === '9') { a[i] = '0'; i--; }
    \\      if (i < 0) return { ds: '1' + a.join(''), e: v.e + 1 };
    \\      a[i] = String.fromCharCode(a[i].charCodeAt(0) + 1); keep = a.join('');
    \\    }
    \\    return { ds: keep, e: v.e };
    \\  };
    \\  // A rounded decimal as [integer, fraction?], at least `minFrac`
    \\  // fraction digits and no trailing zeros past them.
    \\  var toParts = function (v, minFrac) {
    \\    var ip, fp;
    \\    if (v.z || v.ds === '0') { ip = '0'; fp = ''; }
    \\    else if (v.e >= 0) { var ds = v.ds; while (ds.length < v.e + 1) ds += '0'; ip = ds.slice(0, v.e + 1); fp = ds.slice(v.e + 1); }
    \\    else { ip = '0'; fp = '0'.repeat(-v.e - 1) + v.ds; }
    \\    while (fp.length > minFrac && fp[fp.length - 1] === '0') fp = fp.slice(0, -1);
    \\    while (fp.length < minFrac) fp += '0';
    \\    return fp.length ? [ip, fp] : [ip];
    \\  };
    \\  // The digits of a decimal under the rounding options (§16.5.3).
    \\  var digits = function (r, v) {
    \\    var sd = r.maximumSignificantDigits !== undefined, fd = r.maximumFractionDigits !== undefined, out;
    \\    var sig = function () { var w = roundAt(v, v.e - r.maximumSignificantDigits + 1); return toParts(w, Math.max(0, r.minimumSignificantDigits - 1 - (w.z ? 0 : w.e))); };
    \\    var frac = function () { return toParts(roundAt(v, -r.maximumFractionDigits), r.minimumFractionDigits); };
    \\    if (sd && fd && r.roundingPriority !== 'auto') {
    \\      var ms = v.e - r.maximumSignificantDigits + 1, mf = -r.maximumFractionDigits;
    \\      out = (r.roundingPriority === 'morePrecision' ? ms <= mf : ms >= mf) ? sig() : frac();
    \\    } else out = sd ? sig() : frac();
    \\    while (out[0].length < r.minimumIntegerDigits) out[0] = '0' + out[0];
    \\    return out;
    \\  };
    \\  var shift = function (v, k) { return { ds: v.ds, e: v.ds === '0' ? 0 : v.e + k }; };
    \\  var compact = [[1e12, 'T', ' trillion'], [1e9, 'B', ' billion'], [1e6, 'M', ' million'], [1e3, 'K', ' thousand']];
    \\  var nfParts = function (r, v) {
    \\    var out = [], x = typeof v === 'bigint' ? Number(v) : Number(v);
    \\    var neg = x < 0 || Object.is(x, -0);
    \\    x = Math.abs(x);
    \\    var suffix = null, exp = null, d = null, v10 = isFinite(x) ? dec(x) : null;
    \\    if (r.style === 'percent' && v10) v10 = shift(v10, 2);
    \\    if (isNaN(x)) neg = false;
    \\    else if (r.notation === 'compact' && isFinite(x)) {
    \\      // The magnitude is chosen after rounding: 999,950 is "1M".
    \\      var k = compact.length, mag = function (k) { return k === compact.length ? 0 : 3 * (compact.length - k); };
    \\      while (k > 0 && v10.ds !== '0' && v10.e >= mag(k - 1)) k--;
    \\      d = digits(r, shift(v10, -mag(k)));
    \\      if (k > 0 && d[0].length > 3) { k--; d = digits(r, shift(v10, -mag(k))); }
    \\      if (k < compact.length) suffix = r.compactDisplay === 'long' ? compact[k][2] : compact[k][1];
    \\    } else if ((r.notation === 'scientific' || r.notation === 'engineering') && isFinite(x)) {
    \\      var eng = r.notation === 'engineering', e = v10.ds === '0' ? 0 : v10.e;
    \\      if (eng) e = Math.floor(e / 3) * 3;
    \\      d = digits(r, shift(v10, -e));
    \\      // Rounding may carry the mantissa to the next power.
    \\      if (d[0].length > (eng ? 3 : 1)) { e += eng ? 3 : 1; d = digits(r, shift(v10, -e)); }
    \\      exp = e;
    \\    } else if (isFinite(x)) d = digits(r, v10);
    \\    var zero = d !== null && /^0*$/.test(d.join(''));
    \\    var sd = r.signDisplay, sign = '';
    \\    if (isNaN(x)) sign = sd === 'always' ? '+' : '';
    \\    else {
    \\      if (sd === 'always') sign = neg ? '-' : '+';
    \\      else if (sd === 'exceptZero') sign = zero ? '' : neg ? '-' : '+';
    \\      else if (sd === 'negative') sign = neg && !zero ? '-' : '';
    \\      else if (sd === 'auto') sign = neg ? '-' : '';
    \\    }
    \\    var acct = r.style === 'currency' && r.currencySign === 'accounting' && sign === '-';
    \\    if (acct) out.push({ type: 'literal', value: '(' });
    \\    else if (sign) out.push({ type: sign === '-' ? 'minusSign' : 'plusSign', value: sign });
    \\    if (r.style === 'currency' && r.currencyDisplay !== 'name') {
    \\      var sym = r.currencyDisplay === 'code' ? r.currency : r.currencyDisplay === 'narrowSymbol' ? (symbols[r.currency] || r.currency).replace(/^[A-Z]+(?=\W)/, '') : symbols[r.currency] || r.currency;
    \\      out.push({ type: 'currency', value: sym });
    \\      if (/[A-Za-z]$/.test(sym) && isFinite(x)) out.push({ type: 'literal', value: ' ' });
    \\    }
    \\    if (isNaN(x)) out.push({ type: 'nan', value: 'NaN' });
    \\    else if (!isFinite(x)) out.push({ type: 'infinity', value: '∞' });
    \\    else {
    \\      var ip = d[0];
    \\      var grouped = r.useGrouping === false ? ip : r.useGrouping === 'min2' && ip.length < 5 ? ip : group(ip);
    \\      grouped.split(',').forEach(function (part, i) { if (i) out.push({ type: 'group', value: ',' }); out.push({ type: 'integer', value: part }); });
    \\      if (d.length > 1) { out.push({ type: 'decimal', value: '.' }); out.push({ type: 'fraction', value: d[1] }); }
    \\      if (exp !== null) { out.push({ type: 'exponentSeparator', value: 'E' }); if (exp < 0) out.push({ type: 'exponentMinusSign', value: '-' }); out.push({ type: 'exponentInteger', value: String(Math.abs(exp)) }); }
    \\    }
    \\    if (suffix) { if (suffix.charAt(0) === ' ') out.push({ type: 'literal', value: ' ' }); out.push({ type: 'compact', value: suffix.trim() }); }
    \\    if (r.style === 'percent') out.push({ type: 'percentSign', value: '%' });
    \\    // CLDR en's plural "one": the number shown is exactly 1.
    \\    var one = d !== null && (exp === null || exp === 0) && !suffix && d.length === 1 && Number(d[0]) === 1;
    \\    if (r.style === 'currency' && r.currencyDisplay === 'name') { var cn = cnames[r.currency]; out.push({ type: 'literal', value: ' ' }, { type: 'currency', value: cn ? (one ? cn : cn === 'Japanese yen' ? cn : cn + 's') : r.currency }); }
    \\    if (r.style === 'unit') { var w = unitWords(r, one); if (w[0]) out.push({ type: 'literal', value: w[0] }); out.push({ type: 'unit', value: w[1] }); }
    \\    if (acct) out.push({ type: 'literal', value: ')' });
    \\    return out;
    \\  };
    \\  def(NF.prototype, 'formatToParts', function formatToParts(v) { return nfParts(this.__r, v); });
    \\  Object.defineProperty(NF.prototype, 'format', { configurable: true, get: function () { var self = this; return function (v) { return nfParts(self.__r, v).map(function (p) { return p.value; }).join(''); }; } });
    \\  def(NF.prototype, 'formatRange', function formatRange(a, b) { return this.format(a) + '–' + this.format(b); });
    \\  def(NF.prototype, 'resolvedOptions', function resolvedOptions() { var r = Object.assign({}, this.__r); Object.keys(r).forEach(function (k) { if (r[k] === undefined) delete r[k]; }); return r; });
    \\  def(NF, 'supportedLocalesOf', function () { return ['en-US']; });
    \\  // ---- PluralRules (§17): CLDR en's cardinal and ordinal rules.
    \\  var PR = function PluralRules(locales, options) {
    \\    mustNew(this, PR, 'PluralRules');
    \\    var o = options === undefined ? {} : Object(options);
    \\    def(this, '__r', { locale: locale(locales), type: opt(o, 'type', ['cardinal', 'ordinal'], 'cardinal'), nf: new NF('en', Object.assign({}, o, { useGrouping: false })) });
    \\  };
    \\  def(PR.prototype, 'select', function select(n) {
    \\    n = Number(n); var r = this.__r;
    \\    if (!isFinite(n)) return 'other';
    \\    var s = r.nf.format(Math.abs(n)), i = s.split('.')[0], v = s.indexOf('.') < 0 ? 0 : s.split('.')[1].length;
    \\    if (r.type === 'ordinal') { var n10 = +i % 10, n100 = +i % 100; return n10 === 1 && n100 !== 11 ? 'one' : n10 === 2 && n100 !== 12 ? 'two' : n10 === 3 && n100 !== 13 ? 'few' : 'other'; }
    \\    return i === '1' && v === 0 ? 'one' : 'other';
    \\  });
    \\  def(PR.prototype, 'resolvedOptions', function resolvedOptions() { return { locale: this.__r.locale, type: this.__r.type, minimumIntegerDigits: 1, minimumFractionDigits: 0, maximumFractionDigits: 3, pluralCategories: this.__r.type === 'ordinal' ? ['few', 'one', 'two', 'other'] : ['one', 'other'] }; });
    \\  def(PR, 'supportedLocalesOf', function () { return ['en-US']; });
    \\  // ---- DateTimeFormat (§11): en-US's patterns, in UTC (the engine's
    \\  // local time is UTC; another timeZone is accepted and read as UTC).
    \\  var MON = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
    \\  var DAY = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
    \\  var DTF = function DateTimeFormat(locales, options) {
    \\    if (!(this instanceof DTF)) return new DTF(locales, options);
    \\    var o = options === undefined ? {} : Object(options), r = { locale: locale(locales), calendar: 'gregory', numberingSystem: 'latn', timeZone: o.timeZone === undefined ? 'UTC' : String(o.timeZone) };
    \\    var five = ['narrow', 'short', 'long'], nd = ['numeric', '2-digit'];
    \\    r.weekday = opt(o, 'weekday', five); r.era = opt(o, 'era', five); r.year = opt(o, 'year', nd); r.month = opt(o, 'month', nd.concat(five)); r.day = opt(o, 'day', nd);
    \\    r.hour = opt(o, 'hour', nd); r.minute = opt(o, 'minute', nd); r.second = opt(o, 'second', nd); r.fractionalSecondDigits = o.fractionalSecondDigits === undefined ? undefined : num(o, 'fractionalSecondDigits', 1, 3);
    \\    r.timeZoneName = opt(o, 'timeZoneName', ['short', 'long', 'shortOffset', 'longOffset', 'shortGeneric', 'longGeneric']);
    \\    r.hour12 = o.hour12 === undefined ? (o.hourCycle === 'h23' || o.hourCycle === 'h24' ? false : true) : !!o.hour12;
    \\    r.dateStyle = opt(o, 'dateStyle', ['full', 'long', 'medium', 'short']); r.timeStyle = opt(o, 'timeStyle', ['full', 'long', 'medium', 'short']);
    \\    if ((r.dateStyle || r.timeStyle) && (r.weekday || r.year || r.month || r.day || r.hour || r.minute || r.second)) throw new TypeError("Can't set option " + (r.year ? 'year' : 'month') + ' when dateStyle is used');
    \\    if (r.dateStyle === 'full') { r.weekday = 'long'; r.month = 'long'; r.day = r.year = 'numeric'; } else if (r.dateStyle === 'long') { r.month = 'long'; r.day = r.year = 'numeric'; } else if (r.dateStyle === 'medium') { r.month = 'short'; r.day = r.year = 'numeric'; } else if (r.dateStyle === 'short') { r.month = r.day = 'numeric'; r.year = '2-digit'; }
    \\    if (r.timeStyle) { r.hour = 'numeric'; r.minute = '2-digit'; if (r.timeStyle !== 'short') r.second = '2-digit'; if (r.timeStyle === 'full' || r.timeStyle === 'long') r.timeZoneName = 'short'; }
    \\    if (!r.dateStyle && !r.timeStyle && !r.weekday && !r.year && !r.month && !r.day && !r.hour && !r.minute && !r.second && r.fractionalSecondDigits === undefined && o.__time !== true) { if (o.__date !== false) { r.year = r.month = r.day = 'numeric'; } if (o.__time === 'also' || o.__date === false) { r.hour = 'numeric'; r.minute = r.second = '2-digit'; } }
    \\    def(this, '__r', r);
    \\  };
    \\  var two = function (n) { return (n < 10 ? '0' : '') + n; };
    \\  var dtParts = function (r, date) {
    \\    var t = date === undefined ? Date.now() : +(date instanceof Date ? date.getTime() : date);
    \\    if (!isFinite(t)) throw new RangeError('Invalid time value');
    \\    var d = new Date(t), out = [], lit = function (s) { out.push({ type: 'literal', value: s }); };
    \\    var Y = d.getUTCFullYear(), M = d.getUTCMonth(), D = d.getUTCDate(), W = d.getUTCDay(), h = d.getUTCHours(), m = d.getUTCMinutes(), s = d.getUTCSeconds();
    \\    var hasDate = r.year || r.month || r.day || r.weekday, hasTime = r.hour || r.minute || r.second;
    \\    var textMonth = r.month === 'long' || r.month === 'short' || r.month === 'narrow';
    \\    if (r.weekday) { out.push({ type: 'weekday', value: r.weekday === 'long' ? DAY[W] : r.weekday === 'short' ? DAY[W].slice(0, 3) : DAY[W][0] }); if (r.year || r.month || r.day) lit(', '); }
    \\    var yv = r.year === '2-digit' ? two(Y % 100) : String(Y), mv = textMonth ? (r.month === 'long' ? MON[M] : r.month === 'short' ? MON[M].slice(0, 3) : MON[M][0]) : r.month === '2-digit' ? two(M + 1) : String(M + 1), dv = r.day === '2-digit' ? two(D) : String(D);
    \\    if (textMonth) {
    \\      out.push({ type: 'month', value: mv });
    \\      if (r.day) { lit(' '); out.push({ type: 'day', value: dv }); }
    \\      if (r.year) { lit(r.day ? ', ' : ' '); out.push({ type: 'year', value: yv }); }
    \\    } else {
    \\      var seq = []; if (r.month) seq.push(['month', mv]); if (r.day) seq.push(['day', dv]); if (r.year) seq.push(['year', yv]);
    \\      seq.forEach(function (p, i) { if (i) lit('/'); out.push({ type: p[0], value: p[1] }); });
    \\    }
    \\    if (hasTime) {
    \\      if (hasDate) lit(r.dateStyle === 'full' || r.dateStyle === 'long' ? ' at ' : ', ');
    \\      var hv = r.hour12 ? (h % 12 || 12) : h;
    \\      if (r.hour) out.push({ type: 'hour', value: r.hour === '2-digit' || (!r.hour12 && r.minute) ? two(hv) : String(hv) });
    \\      if (r.minute) { if (r.hour) lit(':'); out.push({ type: 'minute', value: r.hour ? two(m) : (r.minute === '2-digit' ? two(m) : String(m)) }); }
    \\      if (r.second) { if (r.hour || r.minute) lit(':'); out.push({ type: 'second', value: (r.hour || r.minute) ? two(s) : (r.second === '2-digit' ? two(s) : String(s)) }); }
    \\      if (r.fractionalSecondDigits) { lit('.'); out.push({ type: 'fractionalSecond', value: String(1000 + d.getUTCMilliseconds()).slice(1, 1 + r.fractionalSecondDigits) }); }
    \\      if (r.hour && r.hour12) { lit(' '); out.push({ type: 'dayPeriod', value: h < 12 ? 'AM' : 'PM' }); }
    \\      if (r.timeZoneName) { lit(' '); out.push({ type: 'timeZoneName', value: r.timeZoneName.indexOf('long') === 0 ? 'Coordinated Universal Time' : 'UTC' }); }
    \\    }
    \\    return out;
    \\  };
    \\  def(DTF.prototype, 'formatToParts', function formatToParts(d) { return dtParts(this.__r, d); });
    \\  Object.defineProperty(DTF.prototype, 'format', { configurable: true, get: function () { var self = this; return function (d) { return dtParts(self.__r, d).map(function (p) { return p.value; }).join(''); }; } });
    \\  def(DTF.prototype, 'formatRange', function formatRange(a, b) { return this.format(a) + ' – ' + this.format(b); });
    \\  def(DTF.prototype, 'resolvedOptions', function resolvedOptions() { var r = Object.assign({}, this.__r); Object.keys(r).forEach(function (k) { if (r[k] === undefined) delete r[k]; }); if (!r.hour) delete r.hour12; return r; });
    \\  def(DTF, 'supportedLocalesOf', function () { return ['en-US']; });
    \\  // ---- Collator (§10): code point order after the sensitivity's folding;
    \\  // `numeric` compares digit runs as numbers.
    \\  var Coll = function Collator(locales, options) {
    \\    if (!(this instanceof Coll)) return new Coll(locales, options);
    \\    var o = options === undefined ? {} : Object(options);
    \\    def(this, '__r', { locale: locale(locales), usage: opt(o, 'usage', ['sort', 'search'], 'sort'), sensitivity: opt(o, 'sensitivity', ['base', 'accent', 'case', 'variant'], 'variant'), ignorePunctuation: !!o.ignorePunctuation, collation: 'default', numeric: !!o.numeric, caseFirst: opt(o, 'caseFirst', ['upper', 'lower', 'false'], 'false') });
    \\  };
    \\  var fold = function (r, s) { s = String(s); if (r.ignorePunctuation) s = s.replace(/[\s\p{P}]/gu, ''); if (r.sensitivity === 'base' || r.sensitivity === 'accent') s = s.toLowerCase(); if (r.sensitivity === 'base' || r.sensitivity === 'case') s = s.normalize('NFD').replace(/[̀-ͯ]/g, ''); return s; };
    \\  var cmp = function (r, a, b) {
    \\    a = fold(r, a); b = fold(r, b);
    \\    if (r.numeric) { var ra = a.match(/\d+|\D+/g) || [], rb = b.match(/\d+|\D+/g) || []; for (var i = 0; i < Math.min(ra.length, rb.length); i++) { var x = ra[i], y = rb[i]; if (/^\d/.test(x) && /^\d/.test(y)) { if (+x !== +y) return +x < +y ? -1 : 1; } else if (x !== y) { var lx = x.toLowerCase(), ly = y.toLowerCase(); if (lx !== ly) return lx < ly ? -1 : 1; return x < y ? 1 : -1; } } return ra.length === rb.length ? 0 : ra.length < rb.length ? -1 : 1; }
    \\    if (a === b) return 0;
    \\    var la = a.toLowerCase(), lb = b.toLowerCase();
    \\    if (la !== lb) return la < lb ? -1 : 1;
    \\    return a < b ? 1 : -1;
    \\  };
    \\  Object.defineProperty(Coll.prototype, 'compare', { configurable: true, get: function () { var r = this.__r; return function (a, b) { return cmp(r, a, b); }; } });
    \\  def(Coll.prototype, 'resolvedOptions', function resolvedOptions() { return Object.assign({}, this.__r); });
    \\  def(Coll, 'supportedLocalesOf', function () { return ['en-US']; });
    \\  // ---- ListFormat (§13): en's patterns.
    \\  var LF = function ListFormat(locales, options) {
    \\    mustNew(this, LF, 'ListFormat');
    \\    var o = options === undefined ? {} : Object(options);
    \\    def(this, '__r', { locale: locale(locales), type: opt(o, 'type', ['conjunction', 'disjunction', 'unit'], 'conjunction'), style: opt(o, 'style', ['long', 'short', 'narrow'], 'long') });
    \\  };
    \\  var lfParts = function (r, list) {
    \\    var a = []; for (var x of list) { if (typeof x !== 'string') throw new TypeError('Iterable yielded ' + x + ' which is not a string'); a.push(x); }
    \\    var word = r.type === 'disjunction' ? 'or' : r.type === 'unit' ? '' : r.style === 'long' ? 'and' : r.style === 'short' ? '&' : '';
    \\    var out = [];
    \\    a.forEach(function (e, i) {
    \\      if (i) { var last = i === a.length - 1; var sep = r.type === 'unit' ? (r.style === 'narrow' ? ' ' : ', ') : last ? (a.length === 2 ? (word ? ' ' + word + ' ' : ', ') : (word ? ', ' + word + ' ' : ', ')) : ', '; out.push({ type: 'literal', value: sep }); }
    \\      out.push({ type: 'element', value: e });
    \\    });
    \\    return out;
    \\  };
    \\  def(LF.prototype, 'format', function format(l) { return lfParts(this.__r, l).map(function (p) { return p.value; }).join(''); });
    \\  def(LF.prototype, 'formatToParts', function formatToParts(l) { return lfParts(this.__r, l); });
    \\  def(LF.prototype, 'resolvedOptions', function resolvedOptions() { return Object.assign({}, this.__r); });
    \\  def(LF, 'supportedLocalesOf', function () { return ['en-US']; });
    \\  // ---- RelativeTimeFormat (§17 in ECMA-402 2024): CLDR en's forms.
    \\  var long = { second: ['second', 'seconds'], minute: ['minute', 'minutes'], hour: ['hour', 'hours'], day: ['day', 'days'], week: ['week', 'weeks'], month: ['month', 'months'], quarter: ['quarter', 'quarters'], year: ['year', 'years'] };
    \\  var short = { second: ['sec.', 'sec.'], minute: ['min.', 'min.'], hour: ['hr.', 'hr.'], day: ['day', 'days'], week: ['wk.', 'wk.'], month: ['mo.', 'mo.'], quarter: ['qtr.', 'qtrs.'], year: ['yr.', 'yr.'] };
    \\  var narrow = { second: ['s', 's'], minute: ['m', 'm'], hour: ['h', 'h'], day: ['d', 'd'], week: ['w', 'w'], month: ['mo', 'mo'], quarter: ['q', 'q'], year: ['y', 'y'] };
    \\  var autoLong = { second: { 0: 'now' }, minute: { 0: 'this minute' }, hour: { 0: 'this hour' }, day: { '-1': 'yesterday', 0: 'today', 1: 'tomorrow' }, week: { '-1': 'last week', 0: 'this week', 1: 'next week' }, month: { '-1': 'last month', 0: 'this month', 1: 'next month' }, quarter: { '-1': 'last quarter', 0: 'this quarter', 1: 'next quarter' }, year: { '-1': 'last year', 0: 'this year', 1: 'next year' } };
    \\  var autoShort = { second: { 0: 'now' }, minute: { 0: 'this minute' }, hour: { 0: 'this hour' }, day: { '-1': 'yesterday', 0: 'today', 1: 'tomorrow' }, week: { '-1': 'last wk.', 0: 'this wk.', 1: 'next wk.' }, month: { '-1': 'last mo.', 0: 'this mo.', 1: 'next mo.' }, quarter: { '-1': 'last qtr.', 0: 'this qtr.', 1: 'next qtr.' }, year: { '-1': 'last yr.', 0: 'this yr.', 1: 'next yr.' } };
    \\  var unitOf = function (u) { u = String(u); if (u.charAt(u.length - 1) === 's') u = u.slice(0, -1); if (!long[u]) throw new RangeError('Invalid unit argument for format() \'' + u + '\''); return u; };
    \\  var rtParts = function (self, value, unit) {
    \\    var v = Number(value);
    \\    if (!isFinite(v)) throw new RangeError('Invalid value: ' + value);
    \\    var u = unitOf(unit), o = self.__o;
    \\    if (o.numeric === 'auto') { var w = (o.style === 'long' ? autoLong : autoShort)[u][Object.is(v, -0) ? 0 : v]; if (w !== undefined) return [{ type: 'literal', value: w }]; }
    \\    var names = o.style === 'long' ? long : o.style === 'short' ? short : narrow;
    \\    var name = names[u][Math.abs(v) === 1 ? 0 : 1], n = { type: 'integer', value: group(String(Math.abs(v)).split('.')[0]) + (String(Math.abs(v)).indexOf('.') >= 0 ? '.' + String(Math.abs(v)).split('.')[1] : ''), unit: u };
    \\    if (o.style !== 'narrow') name = ' ' + name;
    \\    return v < 0 || Object.is(v, -0) ? [n, { type: 'literal', value: name + ' ago' }] : [{ type: 'literal', value: 'in ' }, n, { type: 'literal', value: name }];
    \\  };
    \\  var RTF = function RelativeTimeFormat(locales, options) {
    \\    mustNew(this, RTF, 'RelativeTimeFormat');
    \\    var o = options || {}, style = o.style === undefined ? 'long' : String(o.style), numeric = o.numeric === undefined ? 'always' : String(o.numeric);
    \\    if (style !== 'long' && style !== 'short' && style !== 'narrow') throw new RangeError('Value ' + style + ' out of range for Intl.RelativeTimeFormat options property style');
    \\    if (numeric !== 'always' && numeric !== 'auto') throw new RangeError('Value ' + numeric + ' out of range for Intl.RelativeTimeFormat options property numeric');
    \\    def(this, '__o', { style: style, numeric: numeric });
    \\  };
    \\  def(RTF.prototype, 'format', function format(value, unit) { return rtParts(this, value, unit).map(function (p) { return p.value; }).join(''); });
    \\  def(RTF.prototype, 'formatToParts', function formatToParts(value, unit) { return rtParts(this, value, unit); });
    \\  def(RTF.prototype, 'resolvedOptions', function resolvedOptions() { return { locale: 'en', style: this.__o.style, numeric: this.__o.numeric, numberingSystem: 'latn' }; });
    \\  def(RTF, 'supportedLocalesOf', function () { return ['en']; });
    \\  var Intl = {};
    \\  [NF, PR, DTF, Coll, LF, RTF].forEach(function (C) { def(Intl, C.name, C); Object.defineProperty(C.prototype, Symbol.toStringTag, { value: 'Intl.' + C.name, configurable: true }); });
    \\  def(Intl, 'getCanonicalLocales', function getCanonicalLocales(l) { return [].concat(l === undefined ? [] : l).map(String); });
    \\  def(Intl, 'supportedValuesOf', function supportedValuesOf(k) { return { calendar: ['gregory'], collation: ['default'], currency: Object.keys(symbols).sort(), numberingSystem: ['latn'], timeZone: ['UTC'], unit: [] }[k] || []; });
    \\  Object.defineProperty(Intl, Symbol.toStringTag, { value: 'Intl', configurable: true });
    \\  def(g, 'Intl', Intl);
    \\  // The locale-sensitive methods of the language's objects (ECMA-402
    \\  // §19, §20) through the constructors above.
    \\  def(Number.prototype, 'toLocaleString', function toLocaleString(l, o) { return new NF(l, o).format(Number.prototype.valueOf.call(this)); });
    \\  def(Date.prototype, 'toLocaleString', function toLocaleString(l, o) { var t = Date.prototype.getTime.call(this); if (isNaN(t)) return 'Invalid Date'; return new DTF(l, Object.assign({ __time: 'also' }, o)).format(t); });
    \\  def(Date.prototype, 'toLocaleDateString', function toLocaleDateString(l, o) { var t = Date.prototype.getTime.call(this); if (isNaN(t)) return 'Invalid Date'; return new DTF(l, o).format(t); });
    \\  def(Date.prototype, 'toLocaleTimeString', function toLocaleTimeString(l, o) { var t = Date.prototype.getTime.call(this); if (isNaN(t)) return 'Invalid Date'; return new DTF(l, Object.assign({ __date: false }, o)).format(t); });
    \\  return {};
    \\})
;

test {
    _ = @import("script_streams.zig");
}
