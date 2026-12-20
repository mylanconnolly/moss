// bench/js/page/comments-mem.js: a big comment thread built the way
// web-component sites build one — ~40,000 nodes in all, light DOM and
// shadow trees. A small Lit-shaped framework (written here: tagged
// templates cached by their strings, a <template> cloned per instance
// and walked with a TreeWalker for its markers, child, attribute and
// event parts, a reactive element whose update is an async function
// awaiting the last one) renders three custom elements per comment —
// the comment, its time and its vote box, each with a shadow root —
// with per-element state, listeners, an IntersectionObserver and a
// ResizeObserver watching every comment, a MutationObserver on the
// thread, a store of per-comment state, and the scans sites run over the
// whole document (`querySelectorAll('[data-track]')`, `closest`). The
// thread arrives as server HTML in parts ("load more comments"), and a
// few comments are collapsed and voted on by click. After each part the
// runner says the heaps (`mem+:` lines: the level grows by design); with
// JSBENCH_CENSUS=1 it prints the census at the end, and cells per node.
// The board's cell heap filled on such a page, 40,000 nodes and 47 MB of
// live cells (2026-12-19). Runner: page.
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;
var PARTS = typeof FEED_ROUNDS === 'number' ? FEED_ROUNDS : 8; // JSBENCH_ROUNDS
var PER_PART = typeof COMMENTS_PER_PART === 'number' ? COMMENTS_PER_PART : 60;

// ---------------------------------------------------------------- lit
var marker = 'lit$' + String(Math.random()).slice(9) + '$';
var markerMatch = '?' + marker;
var nodeMarker = '<' + markerMatch + '>';
var templateCache = new WeakMap();
function html(strings) {
  var values = Array.prototype.slice.call(arguments, 1);
  return { _$litType$: 1, strings: strings, values: values };
}
var noChange = {};
function Template(strings) {
  var s = '';
  var attrNames = [];
  for (var i = 0; i < strings.length - 1; i++) {
    var str = strings[i];
    var m = /([.@?]?[a-zA-Z-]+)=$/.exec(str);
    if (m) {
      // `name=${v}` becomes `name$lit$="marker"`; the bindings, in
      // order, say which name each was.
      attrNames.push(m[1]);
      s += str.slice(0, str.length - m[1].length - 1) + m[1].toLowerCase() + '$lit$="' + marker + '"';
    } else {
      s += str + nodeMarker;
      attrNames.push(null);
    }
  }
  s += strings[strings.length - 1];
  var el = document.createElement('template');
  el.innerHTML = s;
  this.el = el;
  this.parts = [];
  var walker = document.createTreeWalker(el.content, 129);
  var node, nodeIndex = 0, attrIndex = 0;
  while ((node = walker.nextNode()) !== null) {
    if (node.nodeType === 1) {
      if (node.hasAttributes()) {
        var names = node.getAttributeNames();
        for (var k = 0; k < names.length; k++) {
          var n = names[k];
          if (n.slice(-5) === '$lit$') {
            var real = attrNames[attrIndex++];
            node.removeAttribute(n);
            var type = real[0] === '@' ? 5 : real[0] === '.' ? 3 : real[0] === '?' ? 4 : 1;
            this.parts.push({ type: type, index: nodeIndex, name: type === 1 ? real : real.slice(1), strings: ['', ''] });
          }
        }
      }
    } else if (node.nodeType === 8 && node.data === markerMatch) {
      attrIndex++;
      this.parts.push({ type: 2, index: nodeIndex });
    }
    nodeIndex++;
  }
}
function getTemplate(result) {
  var t = templateCache.get(result.strings);
  if (t === undefined) templateCache.set(result.strings, t = new Template(result.strings));
  return t;
}
function TemplateInstance(template, parent) {
  this._$template = template;
  this._$parts = [];
  this._$parent = parent;
}
TemplateInstance.prototype._clone = function (options) {
  var parts = this._$template.parts;
  var fragment = document.importNode(this._$template.el.content, true);
  var walker = document.createTreeWalker(fragment, 129);
  walker.currentNode = fragment;
  var node = walker.nextNode();
  var nodeIndex = 0, partIndex = 0;
  var tp = parts[0];
  while (tp !== undefined) {
    if (nodeIndex === tp.index) {
      var part;
      if (tp.type === 2) part = new ChildPart(node, node.nextSibling, this, options);
      else if (tp.type === 5) part = new EventPart(node, tp.name, tp.strings, this, options);
      else if (tp.type === 3) part = new PropertyPart(node, tp.name, tp.strings, this, options);
      else if (tp.type === 4) part = new BooleanAttributePart(node, tp.name, tp.strings, this, options);
      else part = new AttributePart(node, tp.name, tp.strings, this, options);
      this._$parts.push(part);
      tp = parts[++partIndex];
    }
    if (tp !== undefined && nodeIndex !== tp.index) {
      node = walker.nextNode();
      nodeIndex++;
    }
  }
  walker.currentNode = document;
  return fragment;
};
TemplateInstance.prototype._update = function (values) {
  for (var i = 0; i < this._$parts.length; i++) this._$parts[i]._$setValue(values[i]);
};
function ChildPart(start, end, parent, options) {
  this.type = 2;
  this._$committedValue = undefined;
  this._$startNode = start;
  this._$endNode = end;
  this._$parent = parent;
  this.options = options;
  this.__isConnected = true;
}
ChildPart.prototype._$setValue = function (value) {
  if (value !== null && typeof value === 'object' && value._$litType$ !== undefined) {
    var template = getTemplate(value);
    if (this._$committedValue && this._$committedValue._$template === template) {
      this._$committedValue._update(value.values);
    } else {
      var instance = new TemplateInstance(template, this);
      var fragment = instance._clone(this.options);
      instance._update(value.values);
      this._clear();
      this._$startNode.parentNode.insertBefore(fragment, this._$endNode);
      this._$committedValue = instance;
    }
  } else if (Array.isArray(value)) {
    if (!Array.isArray(this._$committedValue)) {
      this._clear();
      this._$committedValue = [];
    }
    var parts = this._$committedValue;
    for (var i = 0; i < value.length; i++) {
      if (i === parts.length) {
        var s = document.createComment('');
        var e = document.createComment('');
        this._$startNode.parentNode.insertBefore(s, this._$endNode);
        this._$startNode.parentNode.insertBefore(e, this._$endNode);
        parts.push(new ChildPart(s, e, this, this.options));
      }
      parts[i]._$setValue(value[i]);
    }
  } else if (value !== this._$committedValue) {
    var next = this._$startNode.nextSibling;
    if (next !== this._$endNode && next && next.nodeType === 3 && next.nextSibling === this._$endNode) {
      next.data = String(value);
    } else {
      this._clear();
      this._$startNode.parentNode.insertBefore(document.createTextNode(value == null ? '' : String(value)), this._$endNode);
    }
    this._$committedValue = value;
  }
};
ChildPart.prototype._clear = function () {
  var n = this._$startNode.nextSibling;
  while (n && n !== this._$endNode) {
    var x = n.nextSibling;
    n.remove();
    n = x;
  }
};
function AttributePart(element, name, strings, parent, options) {
  this.type = 1;
  this.element = element;
  this.name = name;
  this.strings = strings;
  this._$parent = parent;
  this.options = options;
  this._$committedValue = undefined;
}
AttributePart.prototype._$setValue = function (value) {
  if (value === this._$committedValue) return;
  this._$committedValue = value;
  if (value == null) this.element.removeAttribute(this.name);
  else this.element.setAttribute(this.name, String(value));
};
function PropertyPart(element, name, strings, parent, options) { AttributePart.call(this, element, name, strings, parent, options); this.type = 3; }
PropertyPart.prototype = Object.create(AttributePart.prototype);
PropertyPart.prototype._$setValue = function (value) {
  if (value === this._$committedValue) return;
  this._$committedValue = value;
  this.element[this.name] = value;
};
function BooleanAttributePart(element, name, strings, parent, options) { AttributePart.call(this, element, name, strings, parent, options); this.type = 4; }
BooleanAttributePart.prototype = Object.create(AttributePart.prototype);
BooleanAttributePart.prototype._$setValue = function (value) {
  if (value === this._$committedValue) return;
  this._$committedValue = value;
  this.element.toggleAttribute(this.name, !!value);
};
function EventPart(element, name, strings, parent, options) { AttributePart.call(this, element, name, strings, parent, options); this.type = 5; }
EventPart.prototype = Object.create(AttributePart.prototype);
EventPart.prototype._$setValue = function (listener) {
  if (listener === this._$committedValue) return;
  if (this._$committedValue) this.element.removeEventListener(this.name, this);
  if (listener) this.element.addEventListener(this.name, this);
  this._$committedValue = listener;
};
EventPart.prototype.handleEvent = function (event) {
  this._$committedValue.call(this.options.host || this.element, event);
};
function render(value, container, options) {
  var part = container._$litPart$;
  if (part === undefined) {
    var start = container.insertBefore(document.createComment(''), null);
    container._$litPart$ = part = new ChildPart(start, null, undefined, options || {});
  }
  part._$setValue(value);
  return part;
}

// A reactive element: properties as accessors on the prototype, an
// update an async function awaiting the one before.
class ReactiveElement extends HTMLElement {
  static createProperties() {
    var props = this.properties || {};
    var self = this;
    Object.keys(props).forEach(function (name) {
      var key = '__' + name;
      Object.defineProperty(self.prototype, name, {
        get: function () { return this[key]; },
        set: function (v) {
          var old = this[key];
          this[key] = v;
          this.requestUpdate(name, old);
        },
        configurable: true,
        enumerable: true,
      });
    });
  }
  static get observedAttributes() {
    return Object.keys(this.properties || {}).map(function (n) { return n.toLowerCase(); });
  }
  constructor() {
    super();
    this.__instanceProperties = new Map();
    this.isUpdatePending = false;
    this.hasUpdated = false;
    this._$changedProperties = new Map();
    this.__reflectingProperties = undefined;
    this.__controllers = undefined;
    var self = this;
    this.__updatePromise = new Promise(function (res) { self.enableUpdating = res; });
    this.requestUpdate();
  }
  addController(c) {
    (this.__controllers || (this.__controllers = new Set())).add(c);
    if (this.renderRoot !== undefined && this.isConnected && c.hostConnected) c.hostConnected();
  }
  attributeChangedCallback(name, old, value) {
    var props = this.constructor.properties || {};
    for (var p in props) if (p.toLowerCase() === name) {
      this[p] = props[p] === Number ? Number(value) : value;
    }
  }
  connectedCallback() {
    if (this.renderRoot === undefined) this.renderRoot = this.attachShadow({ mode: 'open' });
    this.enableUpdating(true);
    if (this.__controllers) this.__controllers.forEach(function (c) { if (c.hostConnected) c.hostConnected(); });
  }
  disconnectedCallback() {
    if (this.__controllers) this.__controllers.forEach(function (c) { if (c.hostDisconnected) c.hostDisconnected(); });
  }
  requestUpdate(name, oldValue) {
    if (name !== undefined) this._$changedProperties.set(name, oldValue);
    if (!this.isUpdatePending) this.__updatePromise = this.__enqueueUpdate();
  }
  async __enqueueUpdate() {
    this.isUpdatePending = true;
    try {
      await this.__updatePromise;
    } catch (e) {
      Promise.reject(e);
    }
    var result = this.scheduleUpdate();
    if (result != null) await result;
    return !this.isUpdatePending;
  }
  scheduleUpdate() { return this.performUpdate(); }
  performUpdate() {
    var changed = this._$changedProperties;
    this.update(changed);
    this.isUpdatePending = false;
    this._$changedProperties = new Map();
    if (!this.hasUpdated) {
      this.hasUpdated = true;
      this.firstUpdated(changed);
    }
    this.updated(changed);
  }
  get updateComplete() { return this.__updatePromise; }
  update(changed) {
    var v = this.render();
    this.__childPart = render(v, this.renderRoot, { host: this, renderBefore: null });
  }
  firstUpdated() {}
  updated() {}
}

// ----------------------------------------------------------- the site
var store = new Map();          // per-comment state, by id
var seen = new Set();           // ids an analytics tracker saw
var events = [];                // what the tracker queued to send
var tracker = new IntersectionObserver(function (entries) {
  entries.forEach(function (e) { if (e.isIntersecting) seen.add(e.target.getAttribute('thingid')); });
}, { threshold: [0, 0.5, 1] });
var sizer = new ResizeObserver(function (entries) {
  entries.forEach(function (e) { var st = store.get(e.target.getAttribute('thingid')); if (st) st.height = e.contentRect.height; });
});
var mutations = 0;

function VisibilityController(host) {
  this.host = host;
  host.addController(this);
}
VisibilityController.prototype.hostConnected = function () { tracker.observe(this.host); sizer.observe(this.host); };
VisibilityController.prototype.hostDisconnected = function () { tracker.unobserve(this.host); sizer.unobserve(this.host); };

function TimeController(host) { this.host = host; this.value = ''; host.addController(this); }
TimeController.prototype.hostConnected = function () { this.value = this.host.ts ? relative(this.host.ts) : ''; };
function relative(ts) { var h = Math.floor((1766140000000 - ts) / 3600000); return h < 24 ? h + ' hr. ago' : Math.floor(h / 24) + ' days ago'; }

class XTimeago extends ReactiveElement {
  constructor() { super(); this.__time = new TimeController(this); }
  render() { return html`<time datetime=${this.ts} title=${this.__time.value}>${this.__time.value}</time>`; }
}
XTimeago.properties = { ts: Number };
XTimeago.createProperties();

class XVote extends ReactiveElement {
  constructor() { super(); this.score = 0; this.vote = 0; }
  render() {
    return html`<div class="vote"><button aria-pressed=${this.vote > 0} @click=${this.up}>&#8593;</button><span>${this.score + this.vote}</span><button aria-pressed=${this.vote < 0} @click=${this.down}>&#8595;</button></div>`;
  }
  up() { this.vote = this.vote > 0 ? 0 : 1; this.dispatchEvent(new CustomEvent('vote', { bubbles: true, composed: true, detail: { id: this.getAttribute('thingid'), vote: this.vote } })); }
  down() { this.vote = this.vote < 0 ? 0 : -1; this.dispatchEvent(new CustomEvent('vote', { bubbles: true, composed: true, detail: { id: this.getAttribute('thingid'), vote: this.vote } })); }
}
XVote.properties = { score: Number };
XVote.createProperties();

class XComment extends ReactiveElement {
  constructor() {
    super();
    this.collapsed = false;
    this.__vis = new VisibilityController(this);
    var self = this;
    this.addEventListener('focusin', function () { self.setAttribute('focused', ''); });
    this.addEventListener('focusout', function () { self.removeAttribute('focused'); });
  }
  connectedCallback() {
    super.connectedCallback();
    var id = this.getAttribute('thingid');
    if (!store.has(id)) store.set(id, { id: id, author: this.getAttribute('author'), score: Number(this.getAttribute('score')), height: 0, replies: [], parent: this.parentElement && this.parentElement.closest('x-comment') });
  }
  render() {
    return html`<div class="header"><a class="author" href=${'/user/' + this.author}>${this.author}</a> <x-timeago ts=${this.ts}></x-timeago></div><div class="body" ?hidden=${this.collapsed}><slot name="comment"></slot></div><div class="actions"><x-vote thingid=${this.getAttribute('thingid')} score=${this.score}></x-vote><button @click=${this.toggle}>${this.collapsed ? 'Expand' : 'Collapse'}</button><button @click=${this.reply}>Reply</button><button @click=${this.share}>Share</button></div><div class="replies" ?hidden=${this.collapsed}><slot></slot></div>`;
  }
  toggle() { this.collapsed = !this.collapsed; }
  reply() { events.push({ type: 'reply', id: this.getAttribute('thingid') }); }
  share() { events.push({ type: 'share', id: this.getAttribute('thingid') }); }
}
XComment.properties = { author: String, score: Number, ts: Number, depth: Number };
XComment.createProperties();

customElements.define('x-timeago', XTimeago);
customElements.define('x-vote', XVote);
customElements.define('x-comment', XComment);

var thread = document.createElement('div');
thread.id = 'comment-tree';
document.body.appendChild(thread);
new MutationObserver(function (records) { mutations += records.length; }).observe(thread, { childList: true, subtree: true });
thread.addEventListener('vote', function (e) { events.push({ type: 'vote', id: e.detail.id, vote: e.detail.vote }); });

var next = 0;
// A part of the thread as the server sends it: top-level comments, each
// with replies three deep.
function partHtml(n) {
  var s = '';
  function one(depth) {
    var id = 't1_' + (next++).toString(36);
    var c = '<x-comment thingid="' + id + '" author="someone' + (next % 997) + '" score="' + (next * 7 % 300) + '" ts="' + (1766140000000 - next * 61000) + '" depth="' + depth + '" data-track="comment">' +
      '<div slot="comment" id="' + id + '-comment-rtjson-content"><p>Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor ' + next + '.</p><p>Ut enim ad minim veniam, quis nostrud exercitation.</p></div>';
    if (depth < 3 && next % 2 === 0) c += one(depth + 1);
    return c + '</x-comment>';
  }
  for (var i = 0; i < n; i++) s += one(0);
  return s;
}

// What sites run over the whole page after a part arrives: analytics'
// scan for tracked elements, a check of each against its thread.
function scan() {
  var tracked = document.querySelectorAll('[data-track]');
  var deep = 0;
  for (var i = 0; i < tracked.length; i++) {
    var el = tracked[i];
    var up = el.parentElement && el.parentElement.closest('x-comment');
    if (up) deep++;
  }
  return tracked.length + deep;
}

async function settle() {
  // The updates queued by the part's upgrades, to quiet.
  for (var i = 0; i < 4; i++) await new Promise(function (r) { setTimeout(r, 0); });
}

async function main() {
  var t0 = now();
  var scanned = 0;
  for (var p = 0; p < PARTS; p++) {
    var holder = document.createElement('div');
    holder.className = 'more-comments';
    holder.innerHTML = partHtml(PER_PART);
    thread.appendChild(holder);
    await settle();
    scanned += scan();
    // A few comments collapsed and voted on.
    var cs = holder.querySelectorAll('x-comment');
    for (var k = 0; k < cs.length; k += 37) {
      var c = cs[k];
      var buttons = c.shadowRoot.querySelectorAll('.actions > button');
      if (buttons.length) buttons[0].click();
      var v = c.shadowRoot.querySelector('x-vote');
      if (v && v.shadowRoot) {
        var b = v.shadowRoot.querySelector('button');
        if (b) b.click();
      }
    }
    await settle();
    log('mem+: part ' + (p + 1) + ': ' + next + ' comments');
  }
  var ms = now() - t0;
  if (store.size !== next || scanned === 0 || events.length === 0) throw new Error('comments-mem: wrong result ' + store.size + ' ' + next + ' ' + scanned + ' ' + events.length);
  log('comments-mem: ' + next + ' comments, ' + events.length + ' events, ' + mutations + ' mutation records');
  log('bench: script comments-mem ' + ms.toFixed(1) + ' ms');
  finished = true;
}

// FULL_TASKS (JSBENCH_TASKS): then that many timer tasks, each making
// garbage and updating a comment, as a page left running does — once the
// thread is in, or once it has stopped coming in (the heap full: what
// the collector does while tasks fail for memory, as the board's did).
var finished = false;
function startFull() {
  var all = document.querySelectorAll('x-comment');
  var left = FULL_TASKS, t1 = now();
  var step = function () {
    if (--left > 0) setTimeout(step, 0);
    else setTimeout(function () { log('mem+: ' + FULL_TASKS + ' tasks in ' + (now() - t1).toFixed(0) + ' ms'); }, 0);
    var junk = [];
    for (var i = 0; i < 1500; i++) junk.push({ i: i, s: 'x' + i });
    var c = all[left % all.length];
    if (c) c.score = c.score + 1;
  };
  setTimeout(step, 0);
}
if (typeof FULL_TASKS === 'number' && FULL_TASKS > 0) {
  var seenNext = -1, stalls = 0;
  var watch = setInterval(function () {
    if (next !== seenNext) stalls = 0;
    if (finished || (next === seenNext && ++stalls >= 5)) {
      clearInterval(watch);
      if (!finished) log('mem+: the thread stopped at ' + next + ' comments');
      startFull();
    }
    seenNext = next;
  }, 100);
}
main().catch(function (e) { console.error('comments-mem: ' + (e && e.stack || e)); });
