//! The web engine's libraries: pure, freestanding-safe, host-tested
//! against the public conformance corpora under tools/testdata/web/ —
//! the arc's rule that compliance is a number the tests print. `url` is
//! the WHATWG URL Standard's parser and serializer; `encoding` decodes
//! the byte streams the web sends (labels, BOMs, `<meta charset>`) to
//! the UTF-8 the language guarantees; `tokenizer` and `html` are the HTML
//! parser into `dom`; `selectors` matches CSS selectors against it; `text`
//! is the readable text of a page; `css`, `color` and `media` are CSS
//! syntax, colours and media queries, and `style` is the cascade that
//! turns them into every element's computed values (`sheetcache` keeps a
//! document's sheets parsed once across its relayouts); `layout` places
//! boxes and lines from those, and `paint` draws them into the toolkit's
//! canvas, and `scroll` moves a painted viewport, painting only what
//! came into view and what does not move with the page, skipping the
//! boxes `cull` finds wholly outside what it paints, and `damage` finds
//! where two layouts of one document differ, so a restyle or an animation
//! frame paints only that, and `invalidate` says which elements a change
//! can restyle and whether it can move a box; `fonts` sets the text in
//! real faces with fallback;
//! `https_first` decides which `http://` navigations a browser tries
//! over https first; `keys` makes a key event word a `KeyboardEvent`'s
//! key, code and modifiers; `eventloop` is the page domain's turn: input
//! between every two tasks, rendering at a frame rate, then tasks;
//! `netqueue` is the page host's order and bounds for the requests its
//! pages start without waiting; `sitestore` is a site's `localStorage`
//! (its table and its log file) and `cookies` the cookie jar, both the
//! page host's, never a page's.
pub const url = @import("web/url.zig");
pub const encoding = @import("web/encoding.zig");
pub const dom = @import("web/dom.zig");
pub const tokenizer = @import("web/tokenizer.zig");
pub const html = @import("web/html.zig");
pub const selectors = @import("web/selectors.zig");
pub const text = @import("web/text.zig");
pub const css = @import("web/css.zig");
pub const color = @import("web/color.zig");
pub const media = @import("web/media.zig");
pub const style = @import("web/style.zig");
pub const sheetcache = @import("web/sheetcache.zig");
pub const layout = @import("web/layout.zig");
pub const paint = @import("web/paint.zig");
pub const filter = @import("web/filter.zig");
pub const scroll = @import("web/scroll.zig");
pub const cull = @import("web/cull.zig");
pub const sorted = @import("web/sorted.zig");
pub const damage = @import("web/damage.zig");
pub const fonts = @import("web/fonts.zig");
pub const families = @import("web/families.zig");
pub const store = @import("web/store.zig");
pub const script = @import("web/script.zig");
pub const observers = @import("web/observers.zig");
pub const picstore = @import("web/picstore.zig");
pub const budget = @import("web/budget.zig");
pub const boxes = @import("web/boxes.zig");
pub const agent = @import("web/agent.zig");
pub const animate = @import("web/animate.zig");
pub const https_first = @import("web/https_first.zig");
pub const keys = @import("web/keys.zig");
pub const invalidate = @import("web/invalidate.zig");
pub const eventloop = @import("web/eventloop.zig");
pub const netqueue = @import("web/netqueue.zig");
pub const sitestore = @import("web/sitestore.zig");
pub const cookies = @import("web/cookies.zig");
pub const framing = @import("web/framing.zig");
pub const frameview = @import("web/frameview.zig");

test {
    _ = url;
    _ = eventloop;
    _ = netqueue;
    _ = sitestore;
    _ = cookies;
    _ = framing;
    _ = frameview;
    _ = keys;
    _ = invalidate;
    _ = sorted;
    _ = encoding;
    _ = dom;
    _ = tokenizer;
    _ = html;
    _ = selectors;
    _ = text;
    _ = css;
    _ = color;
    _ = media;
    _ = style;
    _ = sheetcache;
    _ = script;
    _ = observers;
    _ = @import("web/memory_test.zig");
    _ = picstore;
    _ = boxes;
    _ = agent;
    _ = layout;
    _ = store;
    _ = paint;
    _ = filter;
    _ = scroll;
    _ = cull;
    _ = damage;
    _ = animate;
    _ = fonts;
    _ = families;
    _ = https_first;
}
