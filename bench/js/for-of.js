// bench/js/for-of.js: `for…of` over arrays, a Map's entries with
// destructuring, and a string's characters. Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function work(n) {
  const arr = [];
  for (let i = 0; i < 1000; i++) arr.push(i);
  const m = new Map();
  for (let i = 0; i < 100; i++) m.set('k' + i, i);
  const s = 'the quick brown fox jumps over the lazy dog';
  let sum = 0;
  for (let k = 0; k < n; k++) {
    for (const x of arr) sum += x;
    for (const [key, v] of m) sum += v + key.length;
    for (const ch of s) if (ch === 'o') sum++;
  }
  return sum;
}

work(10);
const t0 = now();
const r = work(1000);
const ms = now() - t0;
if (r !== 1000 * (499500 + 4950 + 290 + 4)) throw new Error('for-of: wrong result ' + r);
log('bench: script for-of ' + ms.toFixed(1) + ' ms');
