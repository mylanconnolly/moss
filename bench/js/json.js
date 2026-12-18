// bench/js/json.js: JSON.stringify and JSON.parse round trips of a
// feed-shaped document (objects, arrays, strings, numbers, booleans).
// Runner: script (no DOM).
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function doc() {
  const posts = [];
  for (let i = 0; i < 100; i++) {
    posts.push({ id: 'post_' + i, title: 'A title for post number ' + i, score: i * 37 % 1000, ratio: i / 7,
      nsfw: (i & 7) === 0, tags: ['news', 'pics', 'tag' + (i % 5)], author: { name: 'user' + i, karma: i * 11 } });
  }
  return { kind: 'Listing', after: 't3_abc', posts };
}
function work(n) {
  const d = doc();
  let total = 0;
  for (let k = 0; k < n; k++) {
    const text = JSON.stringify(d);
    const back = JSON.parse(text);
    total += text.length + back.posts.length + back.posts[k % 100].score;
  }
  return total;
}

work(5);
const t0 = now();
const r = work(300);
const ms = now() - t0;
if (r !== 300 * (JSON.stringify(doc()).length + 100) + scores()) throw new Error('json: wrong result ' + r);
function scores() { let s = 0; for (let k = 0; k < 300; k++) s += (k % 100) * 37 % 1000; return s; }
log('bench: script json ' + ms.toFixed(1) + ' ms');
