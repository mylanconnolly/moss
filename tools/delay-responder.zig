//! The drills' slow web server: a host helper QEMU spawns per connection
//! (a slirp `guestfwd ... -cmd`, as `dot-responder`), its stdin the
//! guest's bytes and its stdout the answer. Every resource under `/d/`
//! is answered 200 ms late; the pages that use them are not. Because
//! QEMU spawns one of these per connection, N requests side by side are
//! N servers side by side: a page that fetches N resources in parallel
//! loads in about 200 ms and one that fetches them one after another in
//! N × 200 — which is what the `webpage` drill measures (DESIGN.md
//! "Requests that do not block the page").
//!
//! - `/loader.html`: a site's loader in small: a script inserts ten
//!   bundles (`/d/b<i>.js`), each of which makes three fetches
//!   (`/d/x<i>-<k>.json`); when all thirty are in, the title says how
//!   long it took, by the page's own clock.
//! - `/pics.html`: eight pictures (`/d/p<i>.gif`), two scripts and a sheet,
//!   every one of them late.
//! - `/d/b<i>.js`, `/d/x<i>-<k>.json`, `/d/p<i>.gif`, `/d/s<i>.js`,
//!   `/d/c.css`: their content, 200 ms late.
//!
//! One request a connection (`Connection: close`): the next comes on a
//! connection, and a process, of its own.

const std = @import("std");
const Io = std.Io;

const delay_ms = 200;

/// A 1×1 GIF.
const gif = "GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff!\xf9\x04\x01\x00\x00\x00\x00,\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02D\x01\x00;";

const loader_html =
    \\<!DOCTYPE html><html><head><title>moss fixture: loader</title></head><body><p id="out">loading</p>
    \\<script>
    \\  var t0 = Date.now(), want = 30, got = 0, ran = 0;
    \\  window.gotOne = function () { got += 1; if (got === want) { document.title = 'moss fixture: loader done in ' + (Date.now() - t0) + ' ms, ' + ran + ' bundles'; document.getElementById('out').textContent = 'done'; } };
    \\  window.bundleRan = function (i) { ran += 1; };
    \\  for (var i = 0; i < 10; i++) { var s = document.createElement('script'); s.src = '/d/b' + i + '.js'; document.head.appendChild(s); }
    \\</script></body></html>
;

const pics_html =
    \\<!DOCTYPE html><html><head><title>moss fixture: pictures, late</title><link rel="stylesheet" href="/d/c.css">
    \\<script src="/d/s0.js"></script><script src="/d/s1.js" defer></script></head><body>
    \\<p>Eight pictures, each 200 ms late.</p>
    \\<img src="/d/p0.gif" width="40" height="40"><img src="/d/p1.gif" width="40" height="40"><img src="/d/p2.gif" width="40" height="40"><img src="/d/p3.gif" width="40" height="40">
    \\<img src="/d/p4.gif" width="40" height="40"><img src="/d/p5.gif" width="40" height="40"><img src="/d/p6.gif" width="40" height="40"><img src="/d/p7.gif" width="40" height="40">
    \\</body></html>
;

/// A page kept busy — a timer task again and again, each 10 ms, and the
/// drill's pointer moving over it all the while — that loads a large
/// inserted script and reads a large answer as a stream. Bodies must
/// flow while the page is busy (DESIGN.md "Bodies at the wire's speed",
/// 2026-12-20): the title says when each was in, by the page's clock.
const busy_html =
    \\<!DOCTYPE html><html><head><title>moss fixture: busy</title></head><body><p id="out">busy</p><p>A page that is never idle.</p>
    \\<script>
    \\  var t0 = Date.now(), sMs = -1, fMs = -1, fBytes = 0, turns = 0;
    \\  function done() { if (sMs >= 0 && fMs >= 0) document.title = 'moss fixture: busy done: script ' + sMs + ' ms, feed ' + fMs + ' ms, ' + fBytes + ' bytes, ' + turns + ' turns'; }
    \\  var s = document.createElement('script'); s.src = '/big/s.js?kb=900';
    \\  s.onload = function () { sMs = Date.now() - t0; done(); };
    \\  s.onerror = function () { document.title = 'moss fixture: busy failed: the script'; };
    \\  document.head.appendChild(s);
    \\  fetch('/big/feed?kb=600').then(function (r) {
    \\    var rd = r.body.getReader();
    \\    function next() { return rd.read().then(function (x) { if (x.done) { fMs = Date.now() - t0; done(); return; } fBytes += x.value.length; return next(); }); }
    \\    return next();
    \\  });
    \\  function tick() { turns++; var e = Date.now() + 10; while (Date.now() < e) {} document.getElementById('out').textContent = 'turn ' + turns; setTimeout(tick, 0); }
    \\  setTimeout(tick, 0);
    \\</script></body></html>
;

/// A page whose one task runs three seconds while a 3 MB answer comes:
/// the host reads it meanwhile (its bound is 4 MB a page), so the page
/// has it all moments after the task ends.
const spin_html =
    \\<!DOCTYPE html><html><head><title>moss fixture: spin</title></head><body><p>One long task.</p>
    \\<script>
    \\  var t0 = Date.now(), got = 0, spinEnd = -1;
    \\  fetch('/big/feed?kb=3000').then(function (r) {
    \\    var rd = r.body.getReader();
    \\    function next() { return rd.read().then(function (x) {
    \\      if (x.done) { var f = Date.now() - t0; document.title = 'moss fixture: spin done: feed ' + f + ' ms, ' + (f - spinEnd) + ' ms after the task, ' + got + ' bytes'; return; }
    \\      got += x.value.length; return next(); }); }
    \\    return next();
    \\  });
    \\  setTimeout(function () { var e = Date.now() + 3000; while (Date.now() < e) {} spinEnd = Date.now() - t0; }, 100);
    \\</script></body></html>
;

/// A soft navigation's shape (DESIGN.md "A streamed document costs what
/// arrived", 2026-12-20): the page reads `/big/stream` as a stream and
/// inserts each chunk as it completes, through createContextualFragment,
/// before an end marker; each chunk carries a sheet link, a style block,
/// about 600 elements and an inline script that reads the layout at once.
/// The same markup as `tools/testdata/web/perf/stream.html`'s.
const stream_html =
    \\<!DOCTYPE html><html><head><title>moss fixture: stream</title>
    \\<style>
    \\body { margin: 0; font: 14px/1.4 sans-serif; color: #222 }
    \\header { position: sticky; top: 0; height: 48px; background: #f4f4f4; border-bottom: 1px solid #ddd; display: flex; align-items: center; padding: 0 16px }
    \\main { display: grid; grid-template-columns: 1fr 300px; gap: 16px; padding: 16px }
    \\.post { display: flex; gap: 8px; padding: 8px; border: 1px solid #e4e4e4; border-radius: 8px; margin: 0 0 8px }
    \\.vote { width: 40px; text-align: center; color: #888 }
    \\.body { flex: 1; min-width: 0 }
    \\.meta { color: #666; font-size: 12px }
    \\.meta a { color: inherit }
    \\.comment { margin: 4px 0 4px 12px; padding-left: 8px; border-left: 2px solid #eee }
    \\.comment p { margin: 2px 0 }
    \\.actions { display: flex; gap: 12px; font-size: 12px; color: #777 }
    \\.actions span:hover { color: #000 }
    \\aside .card { border: 1px solid #ddd; border-radius: 8px; padding: 8px; margin-bottom: 8px }
    \\</style><link rel="stylesheet" href="/stream-a.css"></head><body>
    \\<header id="hd">moss</header>
    \\<main id="main"><div id="feed"><!-- page start --><!-- page end --></div><aside id="side"><div class="card">The side.</div></aside></main>
    \\<script>
    \\  var t0 = Date.now(), buf = '', got = 0, feed = document.getElementById('feed'), end = feed.lastChild, mark = '<!' + '--/chunk-->', ins = 0;
    \\  fetch('/big/stream?n=50').then(function (r) {
    \\    var rd = r.body.getReader(), dec = new TextDecoder();
    \\    function next() { return rd.read().then(function (x) {
    \\      if (x.done) { document.title = 'moss fixture: stream done: ' + got + ' chunks in ' + (Date.now() - t0) + ' ms, inserting them ' + ins + ' ms, ' + document.getElementsByTagName('*').length + ' elements'; return; }
    \\      buf += dec.decode(x.value, { stream: true });
    \\      var i;
    \\      while ((i = buf.indexOf(mark)) >= 0) {
    \\        var c = buf.slice(0, i); buf = buf.slice(i + mark.length);
    \\        var t1 = Date.now(); feed.insertBefore(document.createRange().createContextualFragment(c), end); got++; ins += Date.now() - t1;
    \\      }
    \\      return next(); }); }
    \\    return next();
    \\  });
    \\</script></body></html>
;

/// A feed of 3,000 items, each watched by an IntersectionObserver and
/// every tenth by a ResizeObserver, while a timer changes one item's
/// colour every 30 ms and adds an item every 300: the drill scrolls it
/// and moves the pointer over it, and the page's line says what the
/// observers' updates cost (DESIGN.md "Observers once a frame",
/// 2026-12-20).
const observe_html =
    \\<!DOCTYPE html><html><head><title>moss fixture: observe</title>
    \\<style>body { margin: 0; font: 14px sans-serif } .item { height: 40px; border-bottom: 1px solid #ddd; padding: 4px 8px } .item:hover { background: #eef } .hot { color: #b00 }</style>
    \\</head><body><div id="feed"></div>
    \\<script>
    \\  var feed = document.getElementById('feed'), seen = 0, sized = 0, n = 0;
    \\  var io = new IntersectionObserver(function (es) { seen += es.length; }, { threshold: [0, 1] });
    \\  var ro = new ResizeObserver(function (es) { sized += es.length; });
    \\  function add() { var d = document.createElement('div'); d.className = 'item'; d.textContent = 'Item ' + n; feed.appendChild(d); io.observe(d); if (n % 10 === 0) ro.observe(d); n++; return d; }
    \\  for (var i = 0; i < 3000; i++) add();
    \\  var k = 0;
    \\  setInterval(function () { var it = feed.children[k % feed.children.length]; it.classList.toggle('hot'); k += 7; document.title = 'moss fixture: observe: ' + n + ' items, ' + seen + ' intersections, ' + sized + ' sizes'; }, 30);
    \\  setInterval(add, 300);
    \\</script></body></html>
;

const stream_css =
    \\.flair { background: #eef; border-radius: 4px; padding: 0 4px }
    \\.post h3 { margin: 4px 0; font-size: 16px }
    \\.post button { border: 0; background: none; color: inherit; padding: 0 }
    \\
;

/// `/big/stream?n=N`: N chunks, 10 ms apart, each ended by a marker.
fn streamChunks(io: Io, out: *Io.Writer, target: []const u8) !void {
    var n: usize = 50;
    if (std.mem.indexOf(u8, target, "n=")) |i| {
        var j = i + 2;
        while (j < target.len and std.ascii.isDigit(target[j])) j += 1;
        n = std.fmt.parseInt(usize, target[i + 2 .. j], 10) catch 50;
    }
    try out.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n");
    for (0..@min(n, 200)) |k| {
        try out.print("<link rel=\"stylesheet\" href=\"/stream-a.css\"><style>.k{d} .meta {{ letter-spacing: 0.01em }}</style><section class=\"k{d}\">", .{ k, k });
        for (0..10) |i| {
            try out.print("<article class=\"post\" id=\"p{d}-{d}\"><div class=\"vote\"><button>\u{25b2}</button><span>{d}</span><button>\u{25bc}</button></div><div class=\"body\">", .{ k, i, k * 10 + i });
            try out.print("<div class=\"meta\"><a href=\"#u{d}\">user {d}</a> \u{b7} <time>{d}h</time> \u{b7} <span class=\"flair\">flair</span></div>", .{ i, i, k });
            try out.print("<h3>Post {d}.{d}: a title long enough to wrap at a narrow width now and then</h3>", .{ k, i });
            for (0..5) |c| {
                try out.print("<div class=\"comment\"><div class=\"meta\"><a href=\"#c\">commenter {d}</a> <span>{d} points</span></div><p>Comment {d} on p{d}-{d}, with <em>some</em> <strong>inline</strong> words and a <a href=\"#l\">link</a>.</p><div class=\"actions\"><span>Reply</span><span>Share</span><span>More</span></div></div>", .{ c, c, c, k, i });
            }
            try out.print("<div class=\"actions\"><span>{d} comments</span><span>Share</span><span>Save</span></div></div></article>", .{i});
        }
        try out.print("</section><script>window.read = (window.read || 0) + document.getElementById(\"p{d}-0\").offsetHeight + document.getElementById(\"hd\").getBoundingClientRect().height;</script><!--/chunk-->", .{k});
        try out.flush();
        try io.sleep(Io.Duration.fromMilliseconds(10), .awake);
    }
}

/// `/big/…?kb=N`: N KB, a script (a comment, then one statement) or text.
fn bigBody(out: *Io.Writer, path: []const u8, target: []const u8) !void {
    var kb: usize = 64;
    if (std.mem.indexOf(u8, target, "kb=")) |i| {
        var j = i + 3;
        while (j < target.len and std.ascii.isDigit(target[j])) j += 1;
        kb = std.fmt.parseInt(usize, target[i + 3 .. j], 10) catch 64;
    }
    kb = @min(kb, 8192);
    const script = std.mem.startsWith(u8, path, "/big/s");
    const tail = "\n*/ window.bigRan = (window.bigRan || 0) + 1;\n";
    const total = kb * 1024;
    try out.print("HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ if (script) "text/javascript" else "text/plain", total });
    var line: [64]u8 = undefined;
    @memset(&line, 'x');
    line[63] = '\n';
    var left = total;
    if (script) {
        try out.writeAll("/*");
        left -= 2 + tail.len;
    }
    while (left > 0) {
        const n = @min(left, line.len);
        try out.writeAll(line[0..n]);
        left -= n;
    }
    if (script) try out.writeAll(tail);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var inbuf: [4096]u8 = undefined;
    var outbuf: [4096]u8 = undefined;
    var in = Io.File.stdin().reader(io, &inbuf);
    var out = Io.File.stdout().writer(io, &outbuf);

    // The request's line and head, up to the blank line.
    var req: [8192]u8 = undefined;
    var n: usize = 0;
    while (std.mem.indexOf(u8, req[0..n], "\r\n\r\n") == null) {
        if (n == req.len) return;
        var bufs = [_][]u8{req[n..]};
        const got = in.interface.readVec(&bufs) catch return;
        n += got;
    }
    const line_end = std.mem.indexOf(u8, req[0..n], "\r\n") orelse return;
    var parts = std.mem.splitScalar(u8, req[0..line_end], ' ');
    _ = parts.next();
    const target = parts.next() orelse return;
    const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];

    var body_buf: [1024]u8 = undefined;
    var ct: []const u8 = "text/plain";
    var body: []const u8 = "no such resource";
    var status: []const u8 = "404 Not Found";
    if (std.mem.eql(u8, path, "/big/stream")) {
        streamChunks(io, &out.interface, target) catch return;
        out.interface.flush() catch return;
        return;
    }
    if (std.mem.startsWith(u8, path, "/big/")) {
        bigBody(&out.interface, path, target) catch return;
        out.interface.flush() catch return;
        return;
    }
    if (std.mem.eql(u8, path, "/busy.html")) {
        status = "200 OK";
        ct = "text/html; charset=utf-8";
        body = busy_html;
    } else if (std.mem.eql(u8, path, "/stream.html")) {
        status = "200 OK";
        ct = "text/html; charset=utf-8";
        body = stream_html;
    } else if (std.mem.eql(u8, path, "/observe.html")) {
        status = "200 OK";
        ct = "text/html; charset=utf-8";
        body = observe_html;
    } else if (std.mem.eql(u8, path, "/stream-a.css")) {
        status = "200 OK";
        ct = "text/css";
        body = stream_css;
    } else if (std.mem.eql(u8, path, "/spin.html")) {
        status = "200 OK";
        ct = "text/html; charset=utf-8";
        body = spin_html;
    } else if (std.mem.eql(u8, path, "/loader.html")) {
        status = "200 OK";
        ct = "text/html; charset=utf-8";
        body = loader_html;
    } else if (std.mem.eql(u8, path, "/pics.html")) {
        status = "200 OK";
        ct = "text/html; charset=utf-8";
        body = pics_html;
    } else if (std.mem.startsWith(u8, path, "/d/")) {
        try io.sleep(Io.Duration.fromMilliseconds(delay_ms), .awake);
        const name = path[3..];
        status = "200 OK";
        if (std.mem.startsWith(u8, name, "b") and std.mem.endsWith(u8, name, ".js")) {
            // A bundle: three fetches, each counted when its body is in.
            const i = name[1 .. name.len - 3];
            ct = "text/javascript";
            body = std.fmt.bufPrint(&body_buf, "bundleRan({s}); for (var k = 0; k < 3; k++) fetch('/d/x{s}-' + k + '.json').then(function (r) {{ return r.json(); }}).then(function (j) {{ if (j.ok) gotOne(); }});\n", .{ i, i }) catch return;
        } else if (std.mem.endsWith(u8, name, ".json")) {
            ct = "application/json";
            body = "{\"ok\": true}";
        } else if (std.mem.endsWith(u8, name, ".gif")) {
            ct = "image/gif";
            body = gif;
        } else if (std.mem.endsWith(u8, name, ".js")) {
            ct = "text/javascript";
            body = "window.lateScripts = (window.lateScripts || 0) + 1;\n";
        } else if (std.mem.endsWith(u8, name, ".css")) {
            ct = "text/css";
            body = "body { margin: 4px }\n";
        } else status = "404 Not Found";
    }
    out.interface.print("HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, ct, body.len }) catch return;
    out.interface.writeAll(body) catch return;
    out.interface.flush() catch return;
}
