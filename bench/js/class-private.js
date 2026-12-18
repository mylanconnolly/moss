// bench/js/class-private.js: classes with private fields and methods,
// getters, a subclass and `super` calls. Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

class Counter {
  #n = 0;
  #step;
  constructor(step) { this.#step = step; }
  #bump() { this.#n += this.#step; }
  tick() { this.#bump(); return this.#n; }
  get value() { return this.#n; }
}
class Twice extends Counter {
  constructor() { super(2); }
  tick() { super.tick(); return super.tick(); }
}
function work(n) {
  let total = 0;
  for (let i = 0; i < n; i++) {
    const c = i % 64 === 0 ? new Twice() : null;
    if (c) total += c.tick();
  }
  const t = new Twice();
  const one = new Counter(1);
  for (let i = 0; i < n; i++) total += (t.tick() & 7) + one.tick() - one.value;
  return total;
}

work(1000);
const t0 = now();
const r = work(300000);
const ms = now() - t0;
if (r !== 18752 + 300000 * 2 / 4 * 0 + expected()) throw new Error('class-private: wrong result ' + r);
function expected() { let s = 0; for (let i = 1; i <= 300000; i++) s += (i * 4) & 7; return s; }
log('bench: script class-private ' + ms.toFixed(1) + ' ms');
