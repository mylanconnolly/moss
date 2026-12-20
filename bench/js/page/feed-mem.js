// bench/js/page/feed-mem.js: an infinite feed loading its next part, 20
// times: a 700 KB HTML reply (the runner's `/feed?...`, delivered in
// network-sized chunks as the page domain's host does) read the three
// ways sites read one — `await r.text()`; a reader loop with a streaming
// TextDecoder and `s += chunk`; `for await` over the body collecting
// Uint8Arrays, then `new Blob(chunks).text()` — and each parsed and put
// in (`template.innerHTML`, `DOMParser`, `setHTMLUnsafe`), the oldest
// part taken out as a virtualised feed does. A memory case: after each
// round the runner says the heaps (`mem:` lines: live cells, the largest
// free run, the bookkeeping heap's top), and the level after the last
// round must be the level after the second (the board ran its 48 MB cell
// heap out reading one such reply, 2026-12-19). Runner: page.
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;
var rounds = typeof FEED_ROUNDS === 'number' ? FEED_ROUNDS : 20;
var feed = document.createElement('main');
document.body.appendChild(feed);
var kept = [];
var wrappers = [];

function insert(html, how) {
  if (typeof FEED_HOW === 'number') how = FEED_HOW;
  var part;
  if (how === 0) {
    var t = document.createElement('template');
    t.innerHTML = html;
    part = document.createElement('section');
    part.appendChild(t.content);
  } else if (how === 1) {
    var d = new DOMParser().parseFromString(html, 'text/html');
    part = document.createElement('section');
    part.append.apply(part, Array.prototype.slice.call(d.body.childNodes));
  } else {
    part = document.createElement('section');
    part.setHTMLUnsafe(html);
  }
  feed.appendChild(part);
  kept.push(part);
  // A feed touches what it shows: a wrapper for every post.
  wrappers = Array.prototype.slice.call(part.querySelectorAll('article'));
  // Virtualised: two parts kept.
  while (kept.length > 2) kept.shift().remove();
  return wrappers.length;
}

async function readText(url) {
  var r = await fetch(url);
  return await r.text();
}

async function readStream(url) {
  var r = await fetch(url, { headers: { Accept: 'text/vnd.x.partial+html' } });
  var rd = r.body.getReader();
  var dec = new TextDecoder();
  var s = '';
  for (;;) {
    var step = await rd.read();
    if (step.done) break;
    s += dec.decode(step.value, { stream: true });
  }
  s += dec.decode();
  return s;
}

async function readBlob(url) {
  var r = await fetch(url);
  var chunks = [];
  for await (var c of r.body) chunks.push(c);
  return await new Blob(chunks).text();
}

async function main() {
  var t0 = now(), posts = 0, chars = 0;
  for (var i = 0; i < rounds; i++) {
    var a = await readText('/feed?page=' + i + '&way=text');
    var b = await readStream('/feed?page=' + i + '&way=stream');
    var c = await readBlob('/feed?page=' + i + '&way=blob');
    if (a !== b || b !== c) throw new Error('feed-mem: the three reads differ in round ' + i + ': ' + a.length + ' ' + b.length + ' ' + c.length + ' ' + dd(a, b) + ' / ' + dd(b, c));
    chars += a.length;
    posts += insert(a, i % 3) + insert(b, (i + 1) % 3) + insert(c, (i + 2) % 3);
    log('mem: round ' + (i + 1));
  }
  var ms = now() - t0;
  if (posts !== rounds * 3 * __feedPosts || chars !== rounds * __feedChars) throw new Error('feed-mem: wrong result ' + posts + ' posts, ' + chars + ' chars');
  log('bench: script feed-mem ' + ms.toFixed(1) + ' ms');
}
main().catch(function (e) { console.error('feed-mem: ' + (e && e.stack || e)); });
function dd(x, y) { for (var q = 0; q < x.length; q++) if (x.charCodeAt(q) !== y.charCodeAt(q)) return q + ':' + JSON.stringify(x.slice(q - 5, q + 20)) + ' vs ' + JSON.stringify(y.slice(q - 5, q + 20)); return -1; }
