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

pub const Chunk = enum(u8) { streams = 0, attrs = 1 };

pub fn source(c: Chunk) []const u8 {
    return switch (c) {
        .streams => @import("script_streams.zig").source,
        .attrs => attrs_source,
    };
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

test {
    _ = @import("script_streams.zig");
}
