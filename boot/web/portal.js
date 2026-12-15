// The portal fixture's button, as Wikipedia's portal does it: a class
// on the body, added and taken away on each click.
(function () {
  var b = document.getElementById('langs');
  function toggle() {
    if (/ open /.test(document.body.className)) {
      document.body.className = document.body.className.replace(' open ', '');
    } else {
      document.body.className += ' open ';
    }
    b.setAttribute('aria-expanded', / open /.test(document.body.className));
    console.log('portal: body class "' + document.body.className + '"');
  }
  b.addEventListener('click', function () { toggle(); });
  console.log('portal: ready');
})();
