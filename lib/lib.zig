//! moss static libraries — the locked code-sharing model: pure,
//! freestanding-safe, host-testable Zig modules, compiled into whatever
//! needs them. No dynamic loader exists or ever will; where key custody
//! matters, a capability service holds the secret instead.

pub const editor = @import("editor.zig");
pub const syntax = @import("syntax.zig");
pub const diag = @import("diag.zig");
/// Completion for msh (`complete.For(mshl)` is its analysis).
pub const complete = @import("complete.zig");
/// The msh lint (`lint.For(mshl)` is its analysis).
pub const lint = @import("lint.zig");
pub const edid = @import("edid.zig");
pub const hvs = @import("hvs.zig");
pub const ui = @import("ui.zig");
pub const brotli = @import("brotli.zig");
pub const dns = @import("dns.zig");
pub const fabcert = @import("fabcert.zig");
/// The Unicode Bidirectional Algorithm (UAX #9): levels, visual runs,
/// caret and selection maps for right-to-left text.
pub const bidi = @import("bidi.zig");
pub const grapheme = @import("grapheme.zig");
pub const font = @import("font.zig");
pub const script = @import("script.zig");
/// Text shaping: OpenType layout and the script shapers.
pub const shape = @import("shape.zig");
/// The run-based entry point every text path draws through: text cut
/// into runs of one script and face, each run to glyphs. One glyph a
/// code point today; `bidi` and `shape` go in behind it.
pub const textrun = @import("textrun.zig");
pub const http = @import("http.zig");
pub const json = @import("json.zig");
pub const locale = @import("locale.zig");
pub const markdown = @import("markdown.zig");
pub const lz4 = @import("lz4.zig");
pub const mshl = @import("mshl.zig");
pub const pool = @import("pool.zig");
/// The loops `bench` times, shared by moss and the host (`zig build bench-host`).
pub const perfloops = @import("perfloops.zig");
pub const commit = @import("commit.zig");
pub const heapalloc = @import("heapalloc.zig");
pub const bumparena = @import("bumparena.zig");
pub const settings = @import("settings.zig");
pub const sntp = @import("sntp.zig");
pub const calc = @import("calc.zig");
pub const mshexact = @import("mshexact.zig");
pub const tls = @import("tls.zig");
pub const tthint = @import("tthint.zig");
pub const usercred = @import("usercred.zig");
pub const parttable = @import("parttable.zig");
pub const volkey = @import("volkey.zig");
pub const fat = @import("fat.zig");
pub const update = @import("update.zig");
pub const bootflags = @import("bootflags.zig");
pub const updatesig = @import("updatesig.zig");
pub const web = @import("web.zig");
pub const js = @import("js.zig");
pub const image = @import("image.zig");
pub const svg = @import("svg.zig");
pub const woff2 = @import("woff2.zig");
pub const wpa = @import("wpa.zig");
pub const sdio = @import("sdio.zig");
pub const bcm43 = @import("bcm43.zig");
pub const wifista = @import("wifista.zig");
pub const wifinets = @import("wifinets.zig");
pub const usb = @import("usb.zig");
pub const xts = @import("xts.zig");
pub const rnghealth = @import("rnghealth.zig");
pub const logkeep = @import("logkeep.zig");
pub const notice = @import("notice.zig");
pub const noticeview = @import("noticeview.zig");
pub const noticetime = @import("noticetime.zig");
pub const hub = @import("hub.zig");
/// A browser download's pure parts (text parts, names, sentences).
pub const download = @import("download.zig");
/// Lists of known-bad sites: formats, compiled files, the lookup.
pub const sitelist = @import("sitelist.zig");
/// The browser's address bar, its pure parts (a URL shown, typing read
/// as an address or a search, search engines, the history).
pub const urlbar = @import("urlbar.zig");

test {
    _ = perfloops;
    _ = sitelist;
    _ = script;
    _ = shape;
    _ = download;
    _ = urlbar;
    _ = rnghealth;
    _ = logkeep;
    _ = notice;
    _ = noticeview;
    _ = noticetime;
    _ = hub;
    _ = editor;
    _ = syntax;
    _ = diag;
    _ = complete;
    _ = @import("complete_test.zig");
    _ = lint;
    _ = @import("lint_test.zig");
    // The unit file table (shared/units.zig): only the host test module
    // gives lib/ the shared module.
    _ = @import("units_test.zig");
    _ = edid;
    _ = hvs;
    _ = ui;
    _ = brotli;
    _ = dns;
    _ = fabcert;
    _ = bidi;
    _ = font;
    _ = shape;
    _ = http;
    _ = json;
    _ = locale;
    _ = markdown;
    _ = lz4;
    _ = mshl;
    _ = commit;
    _ = heapalloc;
    _ = bumparena;
    _ = pool;
    _ = settings;
    _ = sntp;
    _ = calc;
    _ = mshexact;
    _ = tls;
    _ = tthint;
    _ = usercred;
    _ = wpa;
    _ = sdio;
    _ = bcm43;
    _ = wifista;
    _ = wifinets;
    _ = usb;
    _ = parttable;
    _ = volkey;
    _ = fat;
    _ = update;
    _ = bootflags;
    _ = updatesig;
    _ = web;
    _ = js;
    _ = image;
    _ = svg;
    _ = woff2;
    _ = xts;
}
