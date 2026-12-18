// bench/js/array-hof.js: map, filter, reduce, forEach, some, find and
// indexOf with arrow callbacks. Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function work(n) {
  const base = [];
  for (let i = 0; i < 1000; i++) base.push(i);
  let sum = 0;
  for (let k = 0; k < n; k++) {
    const doubled = base.map((x) => x * 2);
    const even = doubled.filter((x) => (x & 3) === 0);
    sum += even.reduce((acc, x) => acc + x, 0);
    base.forEach((x) => { if (x === 999) sum++; });
    if (base.some((x) => x > 998)) sum++;
    sum += base.find((x) => x === 500) + base.indexOf(700);
  }
  return sum;
}

work(10);
const t0 = now();
const r = work(500);
const ms = now() - t0;
if (r !== 500 * (499000 + 2 + 1200)) throw new Error('array-hof: wrong result ' + r);
log('bench: script array-hof ' + ms.toFixed(1) + ' ms');
