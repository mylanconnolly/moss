// bench/js/object-spread.js: object literals, spread into a new object
// (a reducer's state update), Object.assign and Object.keys.
// Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function work(n) {
  let state = { count: 0, items: 0, filter: 'all', editing: null, user: 'x', open: false };
  let total = 0;
  for (let i = 0; i < n; i++) {
    state = { ...state, count: state.count + 1 };
    const view = Object.assign({}, state, { open: (i & 1) === 0 });
    const point = { x: i, y: i + 1, label: 'p' };
    total += Object.keys(view).length + point.y - point.x;
  }
  return total + state.count;
}

work(1000);
const t0 = now();
const r = work(60000);
const ms = now() - t0;
if (r !== 60000 * 7 + 60000) throw new Error('object-spread: wrong result ' + r);
log('bench: script object-spread ' + ms.toFixed(1) + ' ms');
