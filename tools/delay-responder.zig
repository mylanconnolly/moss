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
    if (std.mem.eql(u8, path, "/loader.html")) {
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
