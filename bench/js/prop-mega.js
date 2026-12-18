// bench/js/prop-mega.js: property reads at a site that sees thirty-two
// shapes (objects with different leading fields), as a framework's
// generic helpers do. Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function make(i) {
  var o = {};
  o['k' + (i % 32)] = i;
  o.id = i;
  o.value = 1;
  return o;
}
function read(o) { return o.id + o.value; }
function work(n) {
  var objs = [];
  for (var i = 0; i < 64; i++) objs.push(make(i));
  var sum = 0;
  for (var k = 0; k < n; k++) {
    for (var j = 0; j < objs.length; j++) sum += read(objs[j]);
  }
  return sum;
}

work(100);
var t0 = now();
var r = work(40000);
var ms = now() - t0;
if (r !== 40000 * (2016 + 64)) throw new Error('prop-mega: wrong result ' + r);
log('bench: script prop-mega ' + ms.toFixed(1) + ' ms');
