// bench/js/regexp.js: test, exec with groups, a global match and a
// replace with a function, over URL- and markup-shaped text.
// Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function work(n) {
  const url = /^(https?):\/\/([^/:]+)(?::(\d+))?(\/[^?#]*)?(\?[^#]*)?(#.*)?$/;
  const word = /\b[a-z]{4,}\b/g;
  const text = 'the lazy dog sleeps while the quick brown fox jumps over fences and hedges';
  let total = 0;
  for (let k = 0; k < n; k++) {
    const m = url.exec('https://www.example.com:8080/path/to/page' + (k & 7) + '?q=1&r=2#frag');
    total += m[2].length + m[4].length + Number(m[3]);
    if (/^\s*$/.test('   ')) total++;
    total += (text.match(word) || []).length;
    total += text.replace(/[aeiou]/g, (c) => c.toUpperCase()).length;
  }
  return total;
}

work(50);
const t0 = now();
const r = work(6000);
const ms = now() - t0;
if (r !== 6000 * (15 + 13 + 8080 + 1 + 10 + 74)) throw new Error('regexp: wrong result ' + r);
log('bench: script regexp ' + ms.toFixed(1) + ' ms');
