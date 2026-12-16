// tools/webref-geom.js: the geometry of every element, evaluated in
// headless Chrome by tools/webref.py; the same JSON shape that
// `WEBSHOT_GEOM` writes from moss's layout (tools/webshot.zig,
// `writeGeom`), with the same paths: a `tag#id` anchors one; otherwise
// the parent's path, `>`, the tag and its index among same-tag
// siblings. Chrome's record also says which CSS features the element
// uses that the comparison can name as a likely cause (`feat`).
(() => {
  const skip = new Set(["head", "script", "style", "link", "meta", "title", "base", "noscript", "template"]);
  const sx = window.scrollX, sy = window.scrollY;
  const out = [];
  const seen = new Map();
  const paths = new Map();
  const cap = 20000;
  const r2 = (v) => Math.round(v * 100) / 100;
  function feats(e, cs) {
    const f = [];
    for (const p of ["::before", "::after"]) {
      const c = getComputedStyle(e, p).content;
      if (c && c !== "none" && c !== "normal") f.push(p);
    }
    if (cs.filter !== "none") f.push("filter");
    if (cs.backdropFilter && cs.backdropFilter !== "none") f.push("backdrop-filter");
    if (cs.columnCount !== "auto" || cs.columnWidth !== "auto") f.push("multicol");
    if (cs.position === "sticky") f.push("sticky");
    if (cs.transform !== "none") f.push("transform");
    if (cs.float !== "none") f.push("float");
    if (cs.clear !== "none") f.push("clear");
    if (cs.writingMode !== "horizontal-tb") f.push("writing-mode");
    if (cs.direction === "rtl") f.push("rtl");
    if (cs.overflowWrap !== "normal" || cs.wordBreak !== "normal") f.push("overflow-wrap");
    if (cs.hyphens === "auto") f.push("hyphens");
    if (cs.textOverflow === "ellipsis") f.push("text-overflow");
    if (cs.aspectRatio && cs.aspectRatio !== "auto") f.push("aspect-ratio");
    if (cs.contain && cs.contain !== "none") f.push("contain");
    if (cs.verticalAlign !== "baseline") f.push("vertical-align:" + cs.verticalAlign);
    if (cs.lineHeight !== "normal") f.push("line-height");
    if (cs.boxSizing === "border-box") f.push("border-box");
    if (cs.display.includes("grid")) f.push("grid");
    if (cs.display.includes("flex")) f.push("flex");
    if (cs.display.includes("table")) f.push("table");
    if (cs.overflowX !== "visible" || cs.overflowY !== "visible") f.push("overflow");
    if (cs.listStyleType !== "none" && cs.display === "list-item") f.push("list-item");
    if (cs.webkitLineClamp && cs.webkitLineClamp !== "none") f.push("line-clamp");
    if (cs.fontFamily) f.push("font:" + cs.fontFamily.split(",")[0].trim().replace(/"/g, ""));
    return f;
  }
  function walk(e, parentPath) {
    const tag = e.localName;
    if (skip.has(tag) && e.namespaceURI === "http://www.w3.org/1999/xhtml") return;
    let p;
    if (e.id) p = tag + "#" + e.id;
    else {
      let k = 1;
      for (let s = e.previousElementSibling; s; s = s.previousElementSibling) if (s.localName === tag) k++;
      p = parentPath ? parentPath + ">" + tag + ":" + k : tag;
    }
    if (seen.has(p)) {
      const n = seen.get(p) + 1;
      seen.set(p, n);
      p = p + "~" + n;
    } else seen.set(p, 1);
    if (out.length < cap) {
      const cs = getComputedStyle(e);
      const rec = { path: p, tag };
      if (e.id) rec.id = e.id;
      const cls = e.getAttribute("class");
      if (cls !== null) rec.cls = cls.slice(0, 120);
      if (parentPath) rec.parent = parentPath;
      if (e.getClientRects().length > 0) {
        const r = e.getBoundingClientRect();
        rec.rect = [r2(r.left + sx), r2(r.top + sy), r2(r.width), r2(r.height)];
      }
      rec.display = cs.display;
      rec.position = cs.position;
      rec.fs = parseFloat(cs.fontSize);
      rec.lh = cs.lineHeight;
      if (cs.transform !== "none") {
        const m = new DOMMatrix(cs.transform);
        rec.tf = [m.a, m.b, m.c, m.d, m.e, m.f].map((v) => Math.round(v * 1e4) / 1e4);
      }
      let text = "";
      const tops = [];
      for (const c of e.childNodes) {
        if (c.nodeType !== 3) continue;
        const t = c.data.replace(/\s+/g, " ");
        if (t.trim() === "") continue;
        text += (text && /^\s/.test(t) ? " " : "") + t.trim();
        const rg = document.createRange();
        rg.selectNodeContents(c);
        for (const rr of rg.getClientRects()) if (rr.width > 0 && tops.length < 200) tops.push(Math.round((rr.top + sy) * 10) / 10);
      }
      if (text) {
        rec.text = Array.from(text).slice(0, 80).join("");
        rec.tops = tops;
      }
      rec.feat = feats(e, cs);
      out.push(rec);
    }
    if (e.namespaceURI === "http://www.w3.org/2000/svg") return;
    for (const c of e.children) walk(c, p);
  }
  walk(document.documentElement, "");
  const de = document.documentElement;
  return JSON.stringify({
    engine: "chrome",
    viewport: [window.innerWidth, window.innerHeight],
    doc: [de.scrollWidth, de.scrollHeight],
    elements: out,
  });
})()
