// The fixture app: a list the page's script grows, a button that adds to
// it, and a link whose click is taken over by script.
var count = 0;
function addItem(text) {
  var li = document.createElement('li');
  li.textContent = text;
  li.className = 'item';
  document.getElementById('list').appendChild(li);
  count += 1;
  document.getElementById('count').textContent = String(count);
  return li;
}
addItem('first').classList.add('done');
addItem('second');
document.getElementById('add').addEventListener('click', function () {
  addItem('added ' + (count + 1));
});
document.getElementById('home').addEventListener('click', function (e) {
  e.preventDefault();
  document.getElementById('title').setAttribute('data-clicked', 'home');
});
window.addEventListener('load', function () {
  document.body.setAttribute('data-loaded', document.readyState);
});
// What comes after load: a timer, a frame, an interval that stops itself.
setTimeout(function () { addItem('after 30 ms'); }, 30);
requestAnimationFrame(function (t) { document.body.setAttribute('data-frame', t >= 0 ? 'yes' : 'no'); });
// The CSSOM and geometry: a style set from script, a box measured.
document.getElementById('title').style.color = 'rgb(200, 0, 0)';
var box = document.getElementById('list').getBoundingClientRect();
document.body.setAttribute('data-box', box.width > 0 && box.height > 0 ? 'yes' : 'no');
document.body.setAttribute('data-display', getComputedStyle(document.getElementById('noscript') || document.body).display);
// The network from a page: same-origin fetch and XHR through the broker.
fetch('/about.html').then(function (r) { return r.text(); }).then(function (t) {
  document.body.setAttribute('data-fetch', t.indexOf('About the fixtures') >= 0 ? 'ok' : 'bad');
});
// Another origin (the TLS fixture, a different port): allowed where the
// answer says so, refused where it does not.
// One after another: the drill's TLS fixture and the system's sockets
// take a few connections at a time (side by side they ran out:
// `no_space`).
var cross = 'https://www.moss.test:8443/';
var mark = function (k, v) { document.body.setAttribute(k, v); };
var step = function (p, ok, bad) { return p.then(ok, bad).catch(function () {}); };
// A timer pending until the last answer is in: a headless render settles
// while a page has timers, not while it has requests.
var waiting = setInterval(function () {}, 50);
step(fetch(cross + 'cors.json').then(function (r) { return r.json(); }), function (j) { mark('data-cors-ok', j.cors); })
  .then(function () { return step(fetch(cross + 'about.html'), function () {}, function () { mark('data-cors', 'refused'); }); })
  // What a cross-origin answer lets a script read of its headers (the
  // host decides: the safelisted and the exposed); a request with a
  // header that is not safelisted goes after a preflight the server
  // allows, and is refused where the server answers no preflight; a
  // no-cors request goes and comes back opaque.
  .then(function () { return step(fetch(cross + 'cors.json'), function (r) { mark('data-exposed', r.headers.has('x-moss-exposed') + '/' + r.headers.has('x-moss-hidden') + '/' + r.headers.get('content-type')); }); })
  .then(function () { return step(fetch(cross + 'cors.json', { headers: { 'X-Moss': '1' } }).then(function (r) { return r.json(); }), function (j) { mark('data-preflight', j.cors); }, function (e) { mark('data-preflight', 'refused: ' + e.message); }); })
  .then(function () { return step(fetch(cross + 'about.html', { headers: { 'X-Moss': '1' } }), function () { mark('data-preflight-no', 'allowed'); }, function () { mark('data-preflight-no', 'refused'); }); })
  .then(function () { return step(fetch(cross + 'about.html', { method: 'POST', body: 'k=v', mode: 'no-cors' }), function (r) { mark('data-nocors', r.type + '/' + r.status); }, function (e) { mark('data-nocors', 'rejected: ' + e.message); }); })
  .then(function () { clearInterval(waiting); });
// Storage: the host keeps localStorage per origin across the pages it
// serves; sessionStorage is this document's.
var visits = Number(localStorage.getItem('visits') || '0') + 1;
localStorage.setItem('visits', String(visits));
sessionStorage.setItem('here', 'yes');
document.body.setAttribute('data-visits', String(visits) + '/' + localStorage.length + '/' + sessionStorage.getItem('here'));
var xhr = new XMLHttpRequest();
xhr.onload = function () { document.body.setAttribute('data-xhr', String(xhr.status)); };
xhr.open('GET', '/missing.html');
xhr.send();
// History and forms from script: an entry pushed and popped, a submit
// the script keeps for itself.
var pops = [];
window.addEventListener('popstate', function (e) {
  pops.push((e.state && e.state.n) + ':' + location.pathname);
  console.log('app: popstate ' + (e.state && e.state.n) + ' ' + location.pathname + location.search);
});
history.pushState({ n: 1 }, '', '/app.html?step=1');
document.body.setAttribute('data-pushed', location.search);
history.back();
document.body.setAttribute('data-popped', pops.join(',') + ':' + location.pathname);
var form = document.getElementById('form');
form.addEventListener('submit', function (e) { e.preventDefault(); document.body.setAttribute('data-submit', form.elements[0].value + '/' + form.method); });
form.requestSubmit();
// Keys and sheets.
document.addEventListener('keydown', function (e) { document.body.setAttribute('data-key', e.key + '/' + e.code); });
document.body.setAttribute('data-sheets', document.styleSheets.length + ':' + document.styleSheets[0].cssRules[1].selectorText);
var ticks = 0;
var iv = setInterval(function () {
  ticks += 1;
  document.body.setAttribute('data-ticks', String(ticks));
  if (ticks === 2) clearInterval(iv);
}, 10);
