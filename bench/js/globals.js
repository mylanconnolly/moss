// bench/js/globals.js: reads of global functions and variables and of
// the built-in constructors (Math, Object, Array) from a function, as
// a classic script's code does. Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

var scale = 3;
let offset = 1;
function helper(x) { return x * scale + offset; }
function work(n) {
  let total = 0;
  for (let i = 0; i < n; i++) {
    total += helper(i & 15) + Math.max(i & 3, 1);
    if (Array.isArray(total)) total = 0;
    if (Object.prototype === undefined) total = 0;
  }
  return total;
}

work(1000);
const t0 = now();
const r = work(1000000);
const ms = now() - t0;
if (r !== 1000000 / 16 * (3 * 120 + 16) + 1000000 / 4 * 7) throw new Error('globals: wrong result ' + r);
log('bench: script globals ' + ms.toFixed(1) + ' ms');
