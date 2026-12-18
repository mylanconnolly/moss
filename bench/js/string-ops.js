// bench/js/string-ops.js: split, join, replace (string and pattern),
// slice, toLowerCase, trim and startsWith over short texts.
// Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function work(n) {
  const text = 'Alpha beta, Gamma delta; epsilon zeta. Eta theta iota kappa lambda mu';
  let total = 0;
  for (let k = 0; k < n; k++) {
    const words = text.split(' ');
    total += words.length;
    const joined = words.join('-');
    total += joined.length;
    total += joined.replace('-', '+').length + joined.replace(/a/g, 'A').length;
    total += text.slice(6, 10).toLowerCase().length + ('  ' + words[k % words.length] + ' ').trim().length;
    if (text.startsWith('Alpha')) total++;
  }
  return total;
}

work(100);
const t0 = now();
const r = work(12000);
const ms = now() - t0;
if (r !== 2746000) throw new Error('string-ops: wrong result ' + r);
log('bench: script string-ops ' + ms.toFixed(1) + ' ms');
