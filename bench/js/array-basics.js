// bench/js/array-basics.js: push, indexed reads and writes, `length` in
// the loop's test, and pop. Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function work(n) {
  var sum = 0;
  for (var k = 0; k < n; k++) {
    var a = [];
    for (var i = 0; i < 1000; i++) a.push(i);
    for (var j = 0; j < a.length; j++) a[j] = a[j] * 2;
    for (var m = 0; m < a.length; m++) sum += a[m];
    while (a.length > 500) sum -= a.pop();
  }
  return sum;
}

work(10);
var t0 = now();
var r = work(500);
var ms = now() - t0;
if (r !== 500 * 249500) throw new Error('array-basics: wrong result ' + r);
log('bench: script array-basics ' + ms.toFixed(1) + ' ms');
