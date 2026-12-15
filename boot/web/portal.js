// The portal fixture's button, as Wikipedia's portal does it: a class
// on the body, added and taken away on each click, and the state kept
// in localStorage (the portal also stamps its session's expiry there
// on every load).
(function () {
  try { localStorage.setItem('portal_test_group_expires', String(Date.now() + 900000)); } catch (e) {}
  var b = document.getElementById('langs');
  // The portal's script changes classes at load and reads a size after
  // (a layout the read forces, before the page's first).
  document.body.className += ' jsl10n-visible ';
  var tall = b.offsetHeight;
  function toggle() {
    if (/ open /.test(document.body.className)) {
      document.body.className = document.body.className.replace(' open ', '');
    } else {
      document.body.className += ' open ';
    }
    var open = / open /.test(document.body.className);
    try { localStorage.setItem('lang-list-active', String(open)); } catch (e) {}
    b.setAttribute('aria-expanded', open);
    console.log('portal: body class "' + document.body.className + '"');
  }
  b.addEventListener('click', function () { toggle(); });
  console.log('portal: ready (button ' + tall + ' px tall)');
})();
