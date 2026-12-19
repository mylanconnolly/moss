// The account page's script (the page is made by the fixture server,
// with the Cookie header it was sent in #s): what the script may see
// and set of the cookies, what a request of its own carries, and the
// site's storage past one data buffer and at its quota. The title
// says it all, for the browser drill.
var server = document.getElementById('s').textContent;
// Refused by the jar: a script may not set HttpOnly, nor Secure from
// an http page.
document.cookie = 'h=1; HttpOnly';
document.cookie = 'sec=1; Secure';
document.cookie = 'js=set-by-script; Path=/';
// Storage: what a call costs, and a value longer than the page's data
// buffer there and back (the quota's DOMException is the bindings'
// host test: megabyte strings ran the page's cell heap out first).
var t0 = performance.now();
for (var i = 0; i < 200; i++) {
  localStorage.setItem('k' + (i % 10), 'v' + i);
  localStorage.getItem('k' + (i % 10));
}
console.log('account: 400 storage calls in ' + (performance.now() - t0).toFixed(1) + ' ms');
var long = 'x'.repeat(300000) + 'end';
localStorage.setItem('long', long);
var back = localStorage.getItem('long');
localStorage.removeItem('long');
var storage = 'long=' + (back === long);
console.log('account: a value of ' + back.length + ' characters there and back');
var seen = {};
fetch('/remember')
  .then(function () { return fetch('/whoami'); })
  .then(function (r) { return r.text(); })
  .then(function (t) { seen.fetch = t; return fetch('/whoami', { credentials: 'omit' }); })
  .then(function (r) { return r.text(); })
  .then(function (t) {
    document.title = 'moss fixture: account server=[' + server + '] script=[' + document.cookie + '] fetch=[' + seen.fetch + '] omit=[' + t + '] enabled=' + navigator.cookieEnabled + ' ' + storage;
  });
