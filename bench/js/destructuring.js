// bench/js/destructuring.js: object and array patterns in parameters
// and declarations, with defaults and rest. Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function area({ w, h = 2 }) { return w * h; }
function head([first, second, ...rest]) { return first + second + rest.length; }
function work(n) {
  let total = 0;
  const pair = [3, 4, 5, 6];
  for (let i = 0; i < n; i++) {
    const { a, b: { c }, d = 1 } = { a: i & 15, b: { c: 2 } };
    const [x, , y] = pair;
    total += a + c + d + x + y + area({ w: 3 }) + head(pair);
    [total] = [total];
  }
  return total;
}

work(1000);
const t0 = now();
const r = work(200000);
const ms = now() - t0;
if (r !== 200000 * (3 + 3 + 5 + 6 + 9) + 200000 / 16 * 120) throw new Error('destructuring: wrong result ' + r);
log('bench: script destructuring ' + ms.toFixed(1) + ' ms');
