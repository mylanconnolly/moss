// bench/js/try-catch.js: try blocks on the normal path, a thrown Error
// caught a call away, and finally. Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function risky(i) {
  if (i % 100 === 0) throw new Error('bad ' + i);
  return i & 3;
}
function work(n) {
  let total = 0;
  let caught = 0;
  for (let i = 0; i < n; i++) {
    try {
      total += risky(i);
    } catch (e) {
      caught++;
    } finally {
      total++;
    }
  }
  return total + caught * 1000;
}

work(1000);
const t0 = now();
const r = work(1500000);
const ms = now() - t0;
if (r !== 1500000 + 1500000 / 4 * 6 + 15000 * 1000) throw new Error('try-catch: wrong result ' + r);
log('bench: script try-catch ' + ms.toFixed(1) + ' ms');
