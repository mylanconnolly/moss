// bench/js/string-build.js: building strings by `+=`, templates and
// numbers turned into text, then reading them back (length, charCodeAt,
// indexOf). Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function work(n) {
  let total = 0;
  for (let k = 0; k < n; k++) {
    let s = '';
    for (let i = 0; i < 200; i++) s += `<li class="item-${i}">` + i + '</li>';
    total += s.length + s.charCodeAt(100) + s.indexOf('item-150');
    let t = '';
    for (let i = 0; i < 100; i++) t = t + String(i * 3) + ',';
    total += t.length;
  }
  return total;
}

work(10);
const t0 = now();
const r = work(1000);
const ms = now() - t0;
if (r !== 10143000) throw new Error('string-build: wrong result ' + r);
log('bench: script string-build ' + ms.toFixed(1) + ' ms');
