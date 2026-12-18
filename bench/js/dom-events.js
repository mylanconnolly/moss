// bench/js/dom-events.js: events dispatched at the bottom of a tree 32
// deep, with capture and bubble listeners on the way and delegation at
// the top (reading target, currentTarget and composedPath). Runner: page.
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function setup() {
  const top = document.createElement('div');
  document.body.appendChild(top);
  let cur = top;
  const counts = { capture: 0, bubble: 0, delegated: 0 };
  for (let i = 0; i < 32; i++) {
    const d = document.createElement('div');
    d.className = 'level' + i;
    if (i % 4 === 0) {
      d.addEventListener('click', function () { counts.capture++; }, true);
      d.addEventListener('click', function (e) { if (e.currentTarget === this) counts.bubble++; });
    }
    cur.appendChild(d);
    cur = d;
  }
  top.addEventListener('click', function (e) { if (e.target.className === 'level31') counts.delegated += e.composedPath().length > 32 ? 1 : 0; });
  return { leaf: cur, counts };
}
function work(t, n) {
  for (let i = 0; i < n; i++) t.leaf.dispatchEvent(new MouseEvent('click', { bubbles: true }));
  t.leaf.dispatchEvent(new Event('custom', { bubbles: true }));
  return t.counts.capture + t.counts.bubble + t.counts.delegated;
}

const t = setup();
work(t, 100);
const before = t.counts.capture + t.counts.bubble + t.counts.delegated;
const t0 = now();
const r = work(t, 4000) - before;
const ms = now() - t0;
if (r !== 4000 * 17) throw new Error('dom-events: wrong result ' + r);
log('bench: script dom-events ' + ms.toFixed(1) + ' ms');
