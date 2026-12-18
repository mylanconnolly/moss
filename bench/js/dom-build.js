// bench/js/dom-build.js: create 10,000 elements with attributes, classes
// and text, append them under a list, then remove them. Runner: page.
var now = typeof performance !== 'undefined' ? function () { return performance.now(); } : function () { return Date.now(); };
var log = typeof console !== 'undefined' ? function (s) { console.log(s); } : print;

function work(n) {
  const root = document.createElement('ul');
  document.body.appendChild(root);
  let total = 0;
  for (let i = 0; i < n; i++) {
    const li = document.createElement('li');
    li.setAttribute('data-id', String(i));
    li.className = 'item';
    li.classList.add(i & 1 ? 'odd' : 'even');
    li.id = 'item' + i;
    const span = document.createElement('span');
    span.textContent = 'Item ' + i;
    li.appendChild(span);
    root.appendChild(li);
    total += li.getAttribute('data-id').length;
  }
  total += root.childNodes.length;
  root.remove();
  return total;
}

work(500);
const t0 = now();
const r = work(10000);
const ms = now() - t0;
if (r !== 38890 + 10000) throw new Error('dom-build: wrong result ' + r);
log('bench: script dom-build ' + ms.toFixed(1) + ' ms');
