// bench/js/closures.js: closures made in a loop and called, each over
// a captured counter and an argument. Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function counter(start) {
  var c = start;
  return function (d) { c += d; return c; };
}
function work(n) {
  var sum = 0;
  for (var i = 0; i < n; i++) {
    var f = counter(i);
    f(1);
    sum += f(2) - i;
  }
  var adders = [];
  for (var j = 0; j < 100; j++) adders.push((function (k) { return function (x) { return x + k; }; })(j));
  for (var m = 0; m < n; m++) sum += adders[m % 100](1) & 1;
  return sum;
}

work(1000);
var t0 = now();
var r = work(300000);
var ms = now() - t0;
if (r !== 300000 * 3 + 150000) throw new Error('closures: wrong result ' + r);
log('bench: script closures ' + ms.toFixed(1) + ' ms');
