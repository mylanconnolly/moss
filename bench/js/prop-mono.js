// bench/js/prop-mono.js: property reads and writes at sites that only
// ever see one shape (a constructor's objects). Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function Point(x, y) { this.x = x; this.y = y; this.z = 0; }
function work(n) {
  var pts = [];
  for (var i = 0; i < 64; i++) pts.push(new Point(i, i * 2));
  var sum = 0;
  for (var k = 0; k < n; k++) {
    for (var j = 0; j < pts.length; j++) {
      var p = pts[j];
      p.z = p.x + p.y;
      sum += p.z - p.x;
    }
  }
  return sum;
}

work(200);
var t0 = now();
var r = work(100000);
var ms = now() - t0;
if (r !== 100000 * 4032) throw new Error('prop-mono: wrong result ' + r);
log('bench: script prop-mono ' + ms.toFixed(1) + ' ms');
