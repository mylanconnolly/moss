// bench/js/prop-poly.js: property reads at sites that see four shapes
// (the same fields added in four orders). Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function make(i) {
  switch (i % 4) {
    case 0: return { a: i, b: 1, c: 2 };
    case 1: return { b: 1, a: i, c: 2 };
    case 2: return { c: 2, b: 1, a: i };
    default: return { a: i, c: 2, b: 1 };
  }
}
function work(n) {
  var objs = [];
  for (var i = 0; i < 64; i++) objs.push(make(i));
  var sum = 0;
  for (var k = 0; k < n; k++) {
    for (var j = 0; j < objs.length; j++) {
      var o = objs[j];
      sum += o.a + o.b + o.c;
    }
  }
  return sum;
}

work(200);
var t0 = now();
var r = work(60000);
var ms = now() - t0;
if (r !== 60000 * (2016 + 64 * 3)) throw new Error('prop-poly: wrong result ' + r);
log('bench: script prop-poly ' + ms.toFixed(1) + ' ms');
