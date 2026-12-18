// bench/js/dom-query.js: querySelectorAll, querySelector, matches and
// closest over a list of 2,000 items, and reading what they find
// (classList, getAttribute, textContent). Runner: page.
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function setup() {
  const root = document.createElement('div');
  root.id = 'app';
  let html = '<ul class="list">';
  for (let i = 0; i < 2000; i++) html += '<li class="item' + (i % 3 === 0 ? ' done' : '') + '" data-n="' + i + '"><a href="#' + i + '">link ' + i + '</a></li>';
  root.innerHTML = html + '</ul>';
  document.body.appendChild(root);
  return root;
}
function work(root, n) {
  let total = 0;
  for (let k = 0; k < n; k++) {
    total += root.querySelectorAll('li.done').length;
    total += document.querySelectorAll('#app .list > li a').length;
    const first = root.querySelector('li[data-n="1500"]');
    total += Number(first.getAttribute('data-n'));
    if (first.matches('.item:not(.done)')) total++;
    const a = first.querySelector('a');
    if (a.closest('ul.list') !== null) total++;
    if (first.classList.contains('done')) total += 1000;
    total += a.textContent.length;
  }
  return total;
}

const root = setup();
work(root, 2);
const t0 = now();
const r = work(root, 600);
const ms = now() - t0;
if (r !== 600 * (667 + 2000 + 1500 + 1 + 1000 + 9)) throw new Error('dom-query: wrong result ' + r);
log('bench: script dom-query ' + ms.toFixed(1) + ' ms');
