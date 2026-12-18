// bench/js/map-set.js: Map and Set with string and object keys: set,
// get, has, delete and iteration. Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function work(n) {
  const keys = [];
  const objs = [];
  for (let i = 0; i < 500; i++) {
    keys.push('key' + i);
    objs.push({ i });
  }
  let total = 0;
  for (let k = 0; k < n; k++) {
    const m = new Map();
    const s = new Set();
    for (let i = 0; i < 500; i++) {
      m.set(keys[i], i);
      s.add(objs[i]);
    }
    for (let i = 0; i < 500; i += 2) {
      total += m.get(keys[i]);
      if (s.has(objs[i])) total++;
      m.delete(keys[i + 1]);
    }
    for (const v of m.values()) total += v & 1;
    total += m.size + s.size;
  }
  return total;
}

work(5);
const t0 = now();
const r = work(800);
const ms = now() - t0;
if (r !== 800 * (62250 + 250 + 0 + 750)) throw new Error('map-set: wrong result ' + r);
log('bench: script map-set ' + ms.toFixed(1) + ' ms');
