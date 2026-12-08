// The documentation site's one script (tools/docsite.zig writes it out
// as site.js): the light/dark switch, search over an index made at
// build time (search.json), and colour for msh examples. A page reads
// the same with scripts off: the system's colours, no search box that
// works, code in one colour.
(function () {
  "use strict";
  var root = document.documentElement;
  var base = root.dataset.base || "";

  // ------------------------------------------------------------ theme
  // "auto" follows the system; a choice is kept in this browser.
  var order = ["auto", "light", "dark"];
  function stored() {
    try { return localStorage.getItem("moss-theme") || "auto"; } catch (e) { return "auto"; }
  }
  function apply(choice) {
    if (choice === "auto") root.removeAttribute("data-theme");
    else root.setAttribute("data-theme", choice);
  }
  var button = document.getElementById("theme");
  if (button) {
    var show = function (choice) { button.textContent = "Theme: " + choice; };
    show(stored());
    button.addEventListener("click", function () {
      var next = order[(order.indexOf(stored()) + 1) % order.length];
      try { localStorage.setItem("moss-theme", next); } catch (e) { /* a private window: this page only */ }
      apply(next);
      show(next);
      // A drawn diagram keeps the colours it was drawn in.
      if (document.querySelector("pre.mermaid")) location.reload();
    });
  }

  // ----------------------------------------------------------- search
  var input = document.getElementById("search");
  var panel = document.getElementById("results");
  var index = null, loading = false, chosen = -1, shown = [];

  function load() {
    if (index || loading) return;
    loading = true;
    fetch(base + "search.json").then(function (r) { return r.json(); }).then(function (rows) {
      index = rows.map(function (r) {
        return { url: r.u, title: r.t, heading: r.h, text: r.x, lt: r.t.toLowerCase(), lh: r.h.toLowerCase(), lx: r.x.toLowerCase() };
      });
      run();
    }).catch(function () { loading = false; });
  }

  function score(e, words) {
    var total = 0;
    for (var i = 0; i < words.length; i++) {
      var w = words[i], s = 0;
      if (e.lt === w) s += 60;
      else if (e.lt.indexOf(w) === 0) s += 20;
      else if (e.lt.indexOf(w) >= 0) s += 8;
      if (e.lh === w) s += 30;
      else if (e.lh.indexOf(w) >= 0) s += 12;
      var at = e.lx.indexOf(w), n = 0;
      while (at >= 0 && n < 5) { n++; at = e.lx.indexOf(w, at + w.length); }
      s += n;
      if (s === 0) return 0; // every word must be somewhere
      total += s;
    }
    // A page's opening section stands for the page.
    if (e.heading === e.title) total += 4;
    return total;
  }

  function snippet(e, words) {
    var at = -1;
    for (var i = 0; i < words.length && at < 0; i++) at = e.lx.indexOf(words[i]);
    if (at < 0) at = 0;
    var from = Math.max(0, at - 50), to = Math.min(e.text.length, at + 110);
    return (from > 0 ? "… " : "") + e.text.slice(from, to).trim() + (to < e.text.length ? " …" : "");
  }

  function run() {
    var q = input.value.trim().toLowerCase();
    panel.textContent = "";
    shown = [];
    chosen = -1;
    if (!q) { panel.hidden = true; return; }
    // The list beside the page scrolls, and would cut the answers off:
    // they hang from the box, over the page.
    var box = input.getBoundingClientRect();
    panel.style.left = box.left + "px";
    panel.style.top = (box.bottom + 5) + "px";
    panel.hidden = false;
    if (!index) { panel.textContent = "Loading the index…"; return; }
    var words = q.split(/\s+/);
    var hits = [];
    for (var i = 0; i < index.length; i++) {
      var s = score(index[i], words);
      if (s > 0) hits.push({ e: index[i], s: s });
    }
    hits.sort(function (a, b) { return b.s - a.s; });
    hits = hits.slice(0, 12);
    if (hits.length === 0) { panel.textContent = "Nothing found."; return; }
    hits.forEach(function (h) {
      var a = document.createElement("a");
      a.href = base + h.e.url;
      var t = document.createElement("strong");
      t.textContent = h.e.heading === h.e.title ? h.e.title : h.e.title + " › " + h.e.heading;
      var x = document.createElement("span");
      x.textContent = snippet(h.e, words);
      a.appendChild(t);
      a.appendChild(x);
      panel.appendChild(a);
      shown.push(a);
    });
    choose(0);
  }

  function choose(i) {
    if (shown.length === 0) return;
    if (chosen >= 0) shown[chosen].classList.remove("chosen");
    chosen = (i + shown.length) % shown.length;
    shown[chosen].classList.add("chosen");
    shown[chosen].scrollIntoView({ block: "nearest" });
  }

  if (input && panel) {
    input.addEventListener("focus", load);
    input.addEventListener("input", function () { load(); run(); });
    input.addEventListener("keydown", function (ev) {
      if (ev.key === "ArrowDown") { choose(chosen + 1); ev.preventDefault(); }
      else if (ev.key === "ArrowUp") { choose(chosen - 1); ev.preventDefault(); }
      else if (ev.key === "Enter" && chosen >= 0) { location.href = shown[chosen].href; }
      else if (ev.key === "Escape") { input.value = ""; run(); input.blur(); }
    });
    document.addEventListener("keydown", function (ev) {
      if (ev.key !== "/" || ev.ctrlKey || ev.metaKey || ev.altKey) return;
      var el = document.activeElement;
      if (el && (el.tagName === "INPUT" || el.tagName === "TEXTAREA")) return;
      input.focus();
      input.select();
      ev.preventDefault();
    });
    document.addEventListener("click", function (ev) {
      if (!panel.contains(ev.target) && ev.target !== input) panel.hidden = true;
    });
    // A search can be linked to: page.html?q=words.
    var asked = new URLSearchParams(location.search).get("q");
    if (asked) { input.value = asked; load(); run(); }
  }

  // -------------------------------------------------------------- msh
  // Colour for msh examples. This follows the language's own lexer in
  // spirit, not in law: it is here to make a line easier to read, and
  // it decides nothing.
  var keywords = { let: 1, def: 1, "if": 1, "else": 1, "for": 1, "in": 1, "while": 1, match: 1, "try": 1, fn: 1, use: 1, not: 1, and: 1, or: 1, shape: 1, ok: 1, err: 1, "bit-and": 1, "bit-or": 1, "bit-xor": 1, "bit-not": 1, "shift-left": 1, "shift-right": 1 };
  var consts = { "true": 1, "false": 1, "null": 1, nothing: 1 };
  var ops = { "==": 1, "!=": 1, "<": 1, "<=": 1, ">": 1, ">=": 1, "+": 1, "-": 1, "*": 1, "/": 1, "%": 1, "=": 1, "=>": 1, "->": 1 };
  var names_next = { let: 1, def: 1, "for": 1 };
  var number = /^-?(0[xX][0-9a-fA-F]+|[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?([kKmMgG][bB]|[bB])?)$/;
  var variable = /^\$[A-Za-z0-9_]+(-[A-Za-z0-9][A-Za-z0-9_]*)*(\.[A-Za-z0-9_-]+)*/;
  var word = /^[^\s()\[\]{}|;"$,]+/;

  function span(parent, cls, text) {
    if (!cls) { parent.appendChild(document.createTextNode(text)); return; }
    var s = document.createElement("span");
    s.className = "t-" + cls;
    s.textContent = text;
    parent.appendChild(s);
  }

  function string(parent, text) {
    // text includes both quotes; `${...}` and escapes stand out in it.
    var s = document.createElement("span");
    s.className = "t-str";
    var i = 0, from = 0;
    function flush(to) { if (to > from) s.appendChild(document.createTextNode(text.slice(from, to))); }
    while (i < text.length) {
      if (text[i] === "\\" && i + 1 < text.length) {
        flush(i); span(s, "esc", text.slice(i, i + 2)); i += 2; from = i;
      } else if (text[i] === "$" && text[i + 1] === "{") {
        var end = text.indexOf("}", i);
        if (end < 0) break;
        flush(i); span(s, "var", text.slice(i, end + 1)); i = end + 1; from = i;
      } else i++;
    }
    flush(text.length);
    parent.appendChild(s);
  }

  function line(parent, text) {
    var i = 0, cmd = true, name = false;
    while (i < text.length) {
      var c = text[i], rest = text.slice(i), m;
      if (c === " " || c === "\t") { span(parent, "", c); i++; continue; }
      if (c === "#" && (i === 0 || /\s/.test(text[i - 1]))) { span(parent, "com", rest); return; }
      if (c === '"') {
        var j = i + 1;
        while (j < text.length && text[j] !== '"') j += text[j] === "\\" ? 2 : 1;
        string(parent, text.slice(i, Math.min(j + 1, text.length)));
        i = Math.min(j + 1, text.length); cmd = false; continue;
      }
      if ((m = variable.exec(rest))) { span(parent, "var", m[0]); i += m[0].length; cmd = false; continue; }
      if ("|;(){}[],".indexOf(c) >= 0) {
        span(parent, "pun", c); i++;
        cmd = c === "|" || c === ";" || c === "(" || c === "{";
        continue;
      }
      if ((m = word.exec(rest))) {
        var w = m[0], q = "";
        if (w.length > 1 && w[w.length - 1] === "?") { q = "?"; w = w.slice(0, -1); }
        var cls = "";
        if (name) { cls = "name"; name = false; cmd = false; }
        else if (ops[w]) { cls = "op"; cmd = w === "=>"; }
        else if (w.length > 1 && w[w.length - 1] === ":") { cls = "key"; cmd = false; }
        else if (number.test(w)) { cls = "num"; cmd = false; }
        else if (consts[w]) { cls = "num"; cmd = false; }
        else if (keywords[w]) { cls = "kw"; name = !!names_next[w]; cmd = false; }
        else if (cmd) { cls = "cmd"; cmd = false; }
        else if (w[0] === "-" && w.length > 1) cls = "flag";
        span(parent, cls, w);
        if (q) span(parent, "op", q);
        i += m[0].length;
        continue;
      }
      span(parent, "", c); i++;
    }
  }

  function highlight(code) {
    var lines = code.textContent.replace(/\n$/, "").split("\n");
    var transcript = lines.some(function (l) { return l.indexOf("> ") === 0; });
    code.textContent = "";
    lines.forEach(function (l, n) {
      if (n > 0) code.appendChild(document.createTextNode("\n"));
      if (!transcript) { line(code, l); return; }
      if (l.indexOf("> ") === 0) { span(code, "prompt", "> "); line(code, l.slice(2)); }
      else span(code, l.indexOf("error:") === 0 || l.indexOf("err ") === 0 ? "bad" : "out", l);
    });
    code.appendChild(document.createTextNode("\n"));
  }

  var blocks = document.querySelectorAll("code.language-msh");
  for (var b = 0; b < blocks.length; b++) highlight(blocks[b]);
})();
