// bench/js/method-calls.js: method calls through a prototype chain two
// deep, with `this` and arguments. Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function Base(v) { this.v = v; }
Base.prototype.get = function () { return this.v; };
Base.prototype.add = function (a, b) { return this.v + a + b; };
function Derived(v) { Base.call(this, v); this.w = 1; }
Derived.prototype = Object.create(Base.prototype);
Derived.prototype.constructor = Derived;
Derived.prototype.twice = function () { return this.get() * 2; };

function work(n) {
  var d = new Derived(3);
  var sum = 0;
  for (var i = 0; i < n; i++) sum += d.twice() + d.add(i & 7, 1) - d.get();
  return sum;
}

work(1000);
var t0 = now();
var r = work(1000000);
var ms = now() - t0;
if (r !== 1000000 * 7 + 1000000 / 8 * 28) throw new Error('method-calls: wrong result ' + r);
log('bench: script method-calls ' + ms.toFixed(1) + ' ms');
