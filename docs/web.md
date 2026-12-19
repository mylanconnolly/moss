# The web

## In one breath

A browser is a page's sandbox with a window around it. The engine —
URLs, encodings, HTML, CSS, layout, paint — is a set of pure Zig
libraries under `lib/web/`, host-tested against the public conformance
corpora so that compliance is a number the tests print. Untrusted
content *runs* in exactly one place: a **page domain**, a spawned
`webpage` program whose whole world is one badged channel to the
program that spawned it. That program is its **host and broker**: it
answers the page's requests for its buffers, feeds it the next command,
fetches what the page opens over its own network view and trust roots,
and takes the events the page reports. A page paints into a pixel
buffer its host granted, and the host blits those pixels inside the
page's rectangle and nowhere else, so the address bar above a page is
the window's pixels whatever the page paints.

Three programs are hosts today: the shell's `web-render URL`, which
loads a page headlessly and hands back its document; `webpagecli`, the
drill's native client; and the desktop's **Web** app, an mshl window
whose tabs are page domains.

## How it works

### The libraries

`lib/web.zig` is the module root. `url` is the WHATWG parser and
serializer; `encoding` decodes the byte streams the web sends;
`tokenizer` and `html` are the HTML Standard's parser into `dom`;
`selectors` matches CSS selectors; `text` is the readable text of a
page; `css`, `color` and `media` are CSS syntax, colours and media
queries, `style` the cascade (with a `Loader` for linked sheets and
their imports, a direct parse mode that keeps a sheet at a tenth
of what its parse needs, cascade layers, custom properties and
`var()`, `calc()`, logical properties, masks, HTML's
presentational hints, `::before`/`::after` with `content` — strings,
`attr()`, quotes, `counter(list-item)` — and the page zoom as
`px_scale`, device pixels per CSS pixel); `fonts` sets text in real
faces with fallback across them and synthesized bold; `layout` places
boxes and lines (tables, flexbox, grid and multi-column layout
included — balanced columns, rules, spanners and `break-*` — the
generated boxes, static positions of absolutely positioned boxes,
`width: min-content | max-content | fit-content`, the root's overflow
propagated to the viewport, quirks mode's line heights too)
(CSS 2.1's visual formatting model, with a `Fonts` vtable for text and an
`Images` provider for pictures), and `paint` draws them into the
toolkit's canvas (backgrounds, gradients and rounded corners
included); `lib/image.zig` decodes PNG, GIF and JPEG (baseline
and progressive) into RGBA and `lib/svg.zig` draws SVG at any scale, tested against a corpus `tools/mkimages.sh`
generates with ImageMagick. The corpora under
`tools/testdata/web/` are vendored at pinned commits; every `zig build
test` prints the counts (see [Testing](testing.md)) and asserts a floor,
and the layout engine's reftests — pairs of pages that must paint the
same pixels, Acid1 among them — must all agree.

In the shell (see [Networking](networking.md)), `fetch` is the HTTP
client, and `html-parse`, `html-select`, `html-text`, `html-style` and
`css-parse` are the libraries as commands; they parse in the caller's
process and execute nothing.

### The page domain and its host

`shared/web.zig` is the seam, and the kernel's IPC decided its shape.
A channel has a serving end and a calling end, a call blocks until the
reply, and a page may hold one capability — so the page holds the
calling end and only calls. It asks for a data buffer (URLs, resource
chunks and document dumps pass through it), a viewport-sized pixel
buffer, and a pack of font files; then it asks for the `next` command,
which the host parks until it has one: load a URL, scroll, the pointer,
a key, a dump, a new viewport, stop. To load, the page `open`s the URL
through the host and `read`s it in chunks; the host — the broker — is
the only thing with a network view. With each thing that happens the
page calls back with an event: `title`, `url`, `load` (loading, done,
failed and why), `commit` (it painted), `hover` (the link under the
pointer), `extent` (how tall the document is), `dumped`.

`user/webpage.zig` is the domain: static arenas that are the page's
whole memory budget (a program's memory here is its image's static
size, charged at spawn) — one 40 MB region used from both ends, the
document's, holding the bytes, the tree, its sheets and every later
edit until the next navigation, and the layout's, reset whole on every
relayout; the picture store (6 MB of decoded pixels) and a per-picture
scratch the file bytes and the decoder pass through —
`lib/font` over the packed faces with a bounded glyph cache, the parser,
cascade, layout and painter over the granted pixels, a hit test that
walks the DOM up to a link, hover when the link under the pointer
changes, a click on the element the press landed on navigating,
scrolling as a repaint at the new offset. A page that runs out of arena
logs it and exits; its host hears the death as its badge's
`client_dead`. It holds no filesystem, no network, no font service.

`user/webhost.zig` is the host and broker in one module. `spawn` mints
a badge, spawns the page under it and creates its buffers; `step`
receives one message and does what it can itself (an attach, an open, a
read, parking a `next`) and reports an event or a death to the program;
`send` queues a command and answers a parked page at once; `resize`
gives a page a new viewport (none for a hidden one). The broker is
deliberately plain: one connection per open, redirects followed on the
host's side, `http` and `https` only (TLS verified against the host's
trust roots), no content coding requested, a 24 MB cap, a 10 s stall
limit; for a window that asks, a navigation's `http://` hops are tried
over https first (see "HTTPS first" below). A host that serves pages from one thread while another commands
them (a window) takes the host's lock around its state.

### Scripts

A page's `<script>`s run inside the page domain, on the engine of
`docs/javascript.md`, after the parse and before the first layout —
the external ones fetched through the host's broker, then the inline
ones, in document order — and then `DOMContentLoaded` and `load` fire.
What a script sees is `lib/web/script.zig`: `window` (the global, an
EventTarget), `document`, `location`, `navigator`, `console`, and the
DOM core — Node, Element, HTMLElement, Text, Document, DocumentFragment,
Event and CustomEvent — with `getElementById`, `querySelector(All)`,
`createElement`, `appendChild` and kin, `textContent`, `innerHTML`,
attributes, `classList`, `addEventListener` and `dispatchEvent`,
`setTimeout`/`setInterval`, `requestAnimationFrame`, `queueMicrotask`,
`element.style` (over the `style` attribute, camelCase properties and
`setProperty`/`cssText`), `getComputedStyle` (the page's cascade, as CSS
text; with `'::before'`/`'::after'`, the generated box's), `getBoundingClientRect` and the offset/client sizes (the page's
layout, brought up to date first), `scrollTo` and `scrollIntoView`,
`fetch` and `XMLHttpRequest` (through the page's broker like everything
else it loads, cross-origin when the answer's
`Access-Control-Allow-Origin` allows it; a request blocks the page
until its body is in), `localStorage` (5 MB of keys and values per
origin, kept by the window's broker on the disk; past it `setItem`
throws a `QuotaExceededError` DOMException) and `sessionStorage` (the
tab's, through its navigations, never written), the `storage` event
another tab of the same site causes, `navigator.storage.estimate()`,
cookies (`document.cookie`, and the `Cookie` header on every request
the page makes, below), `<script type="module">` with `import` resolved
against the module's URL, `location.href =` and `location.hash`,
`history.pushState`/`back` with `popstate` (the address bar follows),
forms with the `submit`, `input` and `change` events the page fires as
the user acts.
Every interface comes from one table in that file (name, parent,
methods, attributes, constants), which is where a missing member gets
added. A click on the page dispatches `click` through the tree first;
a listener's `preventDefault` keeps the link unfollowed. A script that
changes the document has the page laid out again. `console.log` lines
and uncaught errors go to the kernel log as `webpage: console: …` and
`webpage: console error: script: uncaught …`; the load line counts the
scripts and their errors and the engine's heap. The page cannot hold a
clock (it holds one capability, its host), so the host keeps it: a
page with a timer pending asks to be woken, and the browser's loop
wakes it on its 40 ms tick — frames run at 25 a second, and no timer
fires finer than the tick. `web-render URL` in the shell returns the
document as the scripts left it, timers included: after `load` it
ticks the page until nothing is pending, for two seconds at most —
`web-render URL { settle: MS }` for more, and `{ select: SELECTOR }`
to get back only the matching elements (a big page's whole tree would
not fit the script's heap).
Scripts are on unless the site's origin is blocked: the Site panel
shows the verdict and a button to block or allow scripts there (the
list is `state/browser/noscript.msh` in the home), and an
administrator's `conf/app/web.msh` rules above it: `{ scripts: "on" |
"off", allow: [origins], deny: [origins] }`, deny first, then allow,
then the user's list, then the default. (The same file's `https:` is
the HTTPS mode, below.) A page told scripts are off
shows its `<noscript>` content and runs nothing. `localStorage`
persists under `state/browser/storage/` in the home, one file per
origin, and the cookies that last past the window in
`state/browser/cookies.dat`; a session cookie goes when the window
closes. The page never holds either: it asks its broker, which answers
for the site of the document it served the page, never one the page
names. A cookie is kept and sent as browsers do (RFC 6265bis: `Domain`,
`Path`, `Secure`, `HttpOnly`, `SameSite`, `Max-Age` and `Expires`, the
`__Secure-` and `__Host-` prefixes); a script never sees an `HttpOnly`
one; `fetch`'s `credentials` and XMLHttpRequest's `withCredentials`
decide whether a request carries them, and a cross-origin answer to a
request with credentials needs `Access-Control-Allow-Credentials:
true` and its own origin named. A cookie set or sent by another site
than the page's (a picture, a script's request, a frame from an
advertiser) is a third-party cookie: blocked unless Settings says
otherwise. The Site panel says how many cookies the site has. Keys reach the script first (`keydown`, `keypress`, `keyup`;
`preventDefault` keeps the page from acting), and
`document.styleSheets` reads a `<style>`'s rules and changes them
with `insertRule`/`deleteRule`. `MutationObserver` reports the tree,
attributes and text changing, delivered as a microtask; `onclick="…"`
attributes and `el.onclick = f` properties run; `document.write` under
a parser-inserted script inserts after it; `localStorage.foo` reads
and writes items. The layout engine is also measured against WPT
reftest subsets (`tools/fetch-wpt.sh`, a curated list per module;
`zig build test` prints `wpt/<module>: N/M agree`): css-transforms
61/64, css-position 8/17, css-overflow 4/8 on 2026-10-07. Acid2 is a
host reftest: `tools/fetch-acid2.sh` fetches
WPT's copy with its pixel-for-pixel CSS reference, and `zig build test`
renders the test scrolled to its anchor beside the reference and asserts
they agree (fixed positioning, viewport-anchored backgrounds, object
fallback, the paint order and the margin arithmetic it checks landed
2026-10-07). The Acid3 score is measured by the `acid3` drill
(`tools/fetch-acid3.sh` first): 99/100 on the host, 99/100 on
the target within its settle, as of 2026-09-28. An iframe's or object's
`contentDocument` is a document of its own (fetched on first touch,
never laid out; its cascade runs on demand with the frame's own
viewport), as are the ones `document.implementation` makes; a frame
inserted by script gets its `load` event, and `document.open()`/
`write()`/`close()` rebuild a frame's document. `Range`,
`NodeIterator` and `TreeWalker` follow the DOM standard, with live
updates under mutation. The table DOM (`rows`, `tBodies`, `insertRow`,
`insertCell`, …) and the form DOM (a control's dirty `value` and
checkedness, radio groups, `select.add`, `click()` activating) are
there; `sheet.cssRules` is live. `web-render URL { eval: SOURCE }`
evaluates a script expression in the settled page and returns its text
as `eval`, which is how the drill prints the harness's failure list.
The platform's smaller APIs come from a prelude in JavaScript
(`lib/web/script_prelude.zig`): `URL`/`URLSearchParams`, `performance`,
base64, text encoding, `Headers`/`Request`/`Response`,
`AbortController`, `Blob`/`File`/`FormData`, `DOMParser`,
`customElements`, the observers, `crypto`, `dataset`, `document.cookie`
(in memory), `DOMMatrix`, `screen`, an `Intl` that formats plainly, and
the element interfaces as aliases; import maps and `import.meta.url`
are native. Real front pages — Wikipedia, Python's docs, MDN,
lobste.rs, Stack Overflow, Reddit, Google, Rust, Hacker News,
DuckDuckGo, the Guardian — run their scripts without an uncaught error
(2026-09-28), with functions compiled on first call and a collector
that runs under natives; GitHub runs to the end with two errors of its
own scripts' making; the BBC and Apple still outgrow the page's 32 MB
script bookkeeping heap. A page domain is 116 MB (24 MB of script
cells, 32 MB of bookkeeping, 40 MB of document and layout); a browser
window keeps two. The document side of the region is a heap that frees
(`lib/heapalloc`), not a bump arena: replaced text, regrown attribute
lists and fetched scripts once compiled go back, and between tasks the
page reclaims detached nodes (`Page.reclaim`, once the heap has grown
past a mark: a mark from the tree and from every node a live
DOM-backed object names, then a sweep whose slots `add` reuses), so a
page that re-renders on a timer holds only what it shows — the BBC's
front page filled a 40 MB arena in ten seconds before (2026-09-28).
Not yet: CORS with credentials or a preflight, iframes laid out, most
of the SVG DOM, modifier keys. A frame's document runs its scripts in a realm
of its own (its `parent` and `top` are the page's windows, its
`frameElement` the frame), an XHTML frame that is not well-formed shows
an error page and runs nothing, and one whose root is not in the XHTML
namespace runs nothing either; Acid3 is 100/100 on the host.

### The window: Web

The desktop's **Web** app (`boot/scripts/browser.msh`, unit
`boot/conf/sessiongui/browser.msh`) is an ordinary mshl GUI: its state
is its tab list, and every event — a button, the tab strip, a page's
title, URL, load state, hover or death — is a coarse record to
`update`. The one new widget is the runtime's `page` leaf:

```
{ kind: "page", id: "t1", url: "https://…", nav: 0, visible: true, h: 560, grow: true }
```

A `page` leaf is a page domain. The runtime spawns one the first time it
sees the id, loads its `url` then and whenever the `nav` nonce changes
— never because `url` alone did: a `url` the page itself reports (a
redirect's final one, a clicked link's, a script's `pushState` or
`history.back()`), taken into the leaf, is where the page already is
(a redirect followed by a link looped between the two pages until
2026-09-24, and a script's pushState then back until 2026-12-14); a
change of `step_nav` steps the page `step` entries through its own
document's history (Back and Forward over a script's entries: a
`popstate`, no load) —
gives it a pixel buffer the size of the leaf's rect while it is visible
and takes it back when it is not (a hidden tab keeps its document and
holds no pixels), blits its pixels inside the rect on every render,
routes the pointer, wheel and keys inside the rect to the page, and
reaps the domain when the leaf is gone from the tree — lifetime is the
tree's, like a scroll slot, so a closed tab is a dead domain and the
window's exit takes every page with it. What the page reports reaches
`update` as `{ id, kind, text, code }` with `kind` one of `title`,
`url`, `load`, `hover`, `crashed`, `unavailable`. The pages are served
on a thread of their own (the GUI loop blocks on the compositor); while
a page is alive the loop ticks every 40 ms to blit fresh commits and
deliver queued events.

A session app that hosts pages needs a `spawner`, the session's
network view, the assets tier (`{ tag: assets, session: true }`: the
trust roots and the fonts the pages rasterize — a session's own view is
its home, never the disk root) and the system store the `webpage` image
is staged from, and a budget for its pages: 76 MB each (16 of them the
script engine's two heaps). `Web` is 168 MB for two.

### Using it

The first tab opens blank ("Type an address and press Enter") with the
keyboard in its address field, as every new tab's does; a home page is
a URL as data in `state/browser/home.msh` in the home. Enter in the
address field goes (until 2026-09-23 only an arrow button beside it
did, and a blank tab said "Loading" — the user waited a minute for a
load that was never asked for; the button went in 2026-12-15, Enter
being what everyone presses). A real site opens over
http or https — the system's trust roots are the drills' test CA followed by
the Mozilla bundle — through the session's network view, which in the
desktop is the cluster stack with its leased NIC as the way out. A
site's linked stylesheets and their imports are fetched through the
broker and join the cascade, and flexbox lays its rows and columns
out, and grid, tables and SVG are built; what a real site still lacks
is in "What is not built".

The window's controls are its title row, beside the close, minimize
and maximize dots, as Settings' and Files' are: Back and Forward
(carets) and Reload (a refresh arrow), the connection's glyph (a
padlock or a warning sign: below; it opens the Site panel),
the address field, which takes what the row has left, then a bookmark,
the bookmarks list, the zoom while it is not 100% (a press puts it
back), a magnifier for Find and a plus for a new tab. The glyphs'
labels are their names for the keyboard and the drills (hover shows
nothing yet). The address field follows the page: a redirect, a link
or a form's result shows there as the page reports it, except while
you are typing in it. With two tabs or more, under the title row are the tabs, each with an X
to close it, and the page starts below them; with one tab there is no
such bar and the page starts under the title row. The
row keeps a stretch beside the address field free to drag the window
by; when it is short (larger text, a narrow window) the bookmark
glyphs and the zoom leave it first, and when even the
rest does not fit the whole row is the strip under the title row, above
the tabs. Everything the row holds is also in the window's menus in the
top bar: File (New Tab, Close Tab, Find… with Cmd F), View (Zoom In,
Zoom Out, Actual Size, Reload, Site Information), History (Back,
Forward) and Bookmarks (Bookmark This Page, Show Bookmarks). Find is a
bar of its own over the page while it is open: its field takes the
keyboard, Enter finds the next match, and Escape or its X closes it.
The line under the page says where a link goes while the pointer is on
it, else whether the connection is secure and the last thing the window
said (a find's count, a bookmark).

**HTTPS first.** As Firefox and Chrome do, the browser tries an
`http://` navigation over https before loading it as it is: an address
typed without a scheme (`example.com/news`), a link, a form's GET, and
every redirect a navigation follows. If the https try fails to connect
(within 3 s), fails TLS (a certificate that does not verify included)
or gets no answer, the http URL is loaded instead — never silently: the
address shows `http://…`, the line under the page says "example.com has
no working HTTPS; loaded without it", and the log says why the try
failed (`webhost: page N: https://… failed (WHY); loading http://…
without HTTPS`). An HTTP status over https (a 404, a 500) is the site's
answer, not a reason to fall back. A host that fell back is remembered
while the window is open, so the next visit goes to http at once;
nothing is written down. Exempt, loaded as they are: IP addresses,
`localhost` and `*.localhost`, names of one label (`intranet`), and any
port written out other than 80. The mode is one value: `upgrade` (the
default) loads an `http://` you type out (or a bookmark of one) as
written — that is the way to ask for http; `strict` tries that one too;
`off` tries nothing. It is a setting (Settings, Privacy and security);
an administrator sets the default with `https: "upgrade" | "strict" |
"off"` in `conf/app/web.msh`, and the user's choice overrides it. Only the top-level document is upgraded: a page's
pictures, scripts, sheets and requests go where they say. The broker
does the trying for the window that asked (its `page` leaf's `https`
and `exact`); `web-render`, `fetch` and every other client of a broker
are never upgraded.

Forms work inside the page: the painter draws text and password
fields, check boxes and radios, buttons, selects and text areas
itself; the page keeps a focused element (Tab and Shift-Tab walk links
and controls, Enter and Space activate, Escape hands focus back to the
window's chrome), typing edits a field, and a submit sends the form's
controls form-urlencoded as a GET query or a POST body through the
broker. Find highlights every match of a word and scrolls to one; a
drag selects text and the window's Copy puts it on the session
clipboard; `+` and `-` zoom the text (seeded from the user's font
scale), and the session's dark or high-contrast appearance reaches the
page's media queries. Back and Forward keep a history per tab (every
URL also goes to `state/browser/history.msh`); Bookmark and the
Bookmarks list keep `state/browser/bookmarks.msh`. A download is a
resource the page will not show. The page can only report it: the
window lists it as an offer under the page (its name and the site it
comes from) with **Save…** and **Dismiss**, in the window's own chrome,
and nothing is fetched until Save… is pressed. Then the Save dialog
asks where — the same picker the editor saves through, so a download
is a grant the user makes — and the window's broker, the one that
fetches for its pages, fetches it beside the window: the row says how
much has come of how much, with **Cancel**, and then "Saved as NAME"
or why not in a sentence, while the tabs, the pages and the window go
on working. Nothing appears under the chosen name until the last byte
is in (the parts go to a staging file beside it, renamed over the name
at the end), so a cancelled or failed download leaves nothing behind.
Three run at once at most; closing a tab leaves its downloads running,
closing the window cancels them. A download is saved as the bytes the
site sent, whatever they are (a picture, an archive, a PDF), and may be
as large as 4 GB, a limit of its own (not a page's 24 MB: nothing holds
a download whole) that stops a body that never ends; a file the site
says is larger is refused before anything is written. The room on the
volume is the real bound: a download that fills it ends "there is no
room left for it where it was being saved" and leaves nothing behind.
The name the dialog suggests comes from the address's last part, its
%-escapes read and made safe (no `/` or `\`, no leading dot, no
control characters, at most 56 bytes, "download" when nothing is
left); the name the user types is the one used. A download that ends
while the window is not in front, or its tab is not the one showing,
is told as a notice from the Web app (the session's notice service
stamps it as the browser's); a press on it brings the window up. The
Site panel shows the origin, the
page domain's memory against its budget, and what it holds.

Pictures and web fonts are the page's own work. The cascade collects a
sheet's `@font-face` rules; on load the page fetches each face through
its broker, inflates WOFF or WOFF2 to SFNT and parses it with
`lib/font`, and text whose family list names the face is set in it
(the page logs `web face in use: NAME` the first time one draws). The
`img`s laid out within a screen of the viewport are fetched and
decoded as the page loads and, afterwards, when its input has been
quiet for a quarter of a second (the host's `idle` command — never
inside a scroll, which only paints) — at most 64 pictures, 6 MB
decoded, 2 MB a file — and painted at their laid-out size; an image
whose decoded size differs from what the page declared relays out.

Every load is timed in the log: the broker's `webhost: page N: URL:
resolve+connect A ms, handshake B ms, head C ms` and `body K KB in D ms`,
the page's `webpage: loaded in T ms: fetch, parse, sheets, fonts,
style+layout, paint, pictures (N nodes; document D KB, layout L KB of
the region)` — a page that dies of its region says the same numbers
and, when the fault is in the layout itself, how far it got — and the
resolver's `netsvc: resolved
NAME`. Under emulation a first page is under a second and a cached host
under half; a page's resources on one host share its kept-alive
connection (`reused connection, head N ms`; a parked connection is
dropped after 8 s, and one the server let go is retried fresh). A
scroll moves the rows it keeps and paints only what they cannot be
right for (`lib/web/scroll.zig`): the band that came in, and where a
`position: fixed` box and a sticky box whose offset changed were and
are — a page with a fixed header or a sticky menu is banded too (a
background attached to the viewport, or a pinned box turned or scaled
by a transform, still paints whole). A pinned box that stays where it
is on the screen keeps its pixels when nothing else paints where it can
be (a stuck side menu over an empty column) or when its own ground is
opaque and nothing is painted above it (a fixed header with a solid
background): its rect is left out of the move and only its edge and
what the move carried out of it are painted. Each rect is painted by a
walk that skips every box whose ink — what it and everything in it can
touch, found once a layout (`lib/web/cull.zig`) — misses the rect, so a
band costs what is in it. A wheel notch is 100 pixels at the user's
scale; notches the page has not taken yet add up in the host's queue
rather than being dropped, and the hit test that finds a scroll
container under the pointer runs only when one that can scroll is
there. In a scroll — from its first step to the `idle` after it — a
pointer move only says where the pointer is: what it is over (the
`:hover` restyle, the link the status line shows) is found once, on the
`idle`, so the app is told nothing while the wheel turns. The frame
reaches the window at once (the page's thread wakes the window's loop,
`GpuReq.wake_reader`, rather than waiting for its 40 ms tick) and is
blitted alone, without the window rendered again. On the idle after a
gesture the page says what it cost in two lines: `webpage: scrolled D
px in N steps at WxH: T us a step (worst W; hit test H, paint P), X px
painted a step in R rects, B boxes entered, K px kept, J painted whole
(by size S)` — S of the J were steps of three quarters of the viewport
or more, notches folded while the page was busy — and `webpage: that
scroll moved M px both ways; its worst step painted P px for Q px
(whole: WHY); commits C us a step (worst W); L relayouts between
steps; E events to the app, H pointer moves held` — the commits are
the calls that hand each frame to the host (they wait while the host
is busy), the relayouts what ran between the steps (a transition's
frames), and the events only what the window hands its app (a commit,
a wake, the extent are the window's own). One step
slower than 40 ms logs `webpage: scroll repaint T ms (pixels in rects,
boxes entered, the step's size, why it was whole; glyphs rasterized,
commit)`; the window's `gui: action ID (page news: script S us, drawn
D us: waited for the pages W, commit C)` says what answering a page's
news cost the app, and of the drawing how long it waited for the pages'
host (its lock) and for the compositor; under
`debug=gfx` the window logs each page frame (`page ID: frame WxH: page T
us, waited W us, blit B us`, and `gui: page frame alone` when no render
came with it). `WEBSHOT_STEPS=N` (with `WEBSHOT_VH`) runs the same
scroll on the host through `zig build webshot`, whole, as round one
banded (no inks, nothing kept) and as now, with the pins and what each
keeps, and checks the last banded frame against a whole paint;
`WEBSHOT_DIFF=PATH` checks every step and writes the first that differs
to `PATH.MODE.ppm` (the banded frame, the whole one, the difference in
red).

What else a page does is timed the same way, one line each, and only
when there is something to say. A script element that took 10 ms or
more: `webpage: script NAME (K KB): fetch F ms, compile C, run R; in it
L forced layouts (T ms), S storage calls (T ms), Q requests (T ms)` —
the layouts its reads of sizes and computed styles forced, the
`localStorage` calls through the host, its own requests. A click that
reached the page's scripts: `webpage: click on <TAG #ID>: press P us,
release R, script S (storage and forced layouts in it), then T us: N
restyles (sheets, styles, layout, paint); an animation began | nothing
animates`. A run of CSS transitions or animations, when the last one
ends: `webpage: animation ran T ms in F frames at WxH: a frame U us
(worst W; styles, layout, paint), X px painted a frame, J whole, K
showed nothing new; R restyles in it`. A frame keeps the cascade's
styles and lays out with the animated values over them, and paints only
where the layout or the painted styles changed (`lib/web/damage.zig`):
a list growing below the viewport paints nothing and commits nothing.
The same comparison paints a `:hover` or `:active` restyle, which
happens at all only when some rule's `:hover` or `:active` compound can
meet an element whose state changed. A layout a script's read forces
is not painted (the task's end paints), and the load reuses it when
nothing changed after it. A page's `localStorage` writes reach the
disk when a page next waits for a command, not inside the call
(`webhost: storage: kept` the first time); and a page's fetch waits on
the network holding only the broker's lock, so the window shows pages
and takes input meanwhile. `WEBSHOT_FRAMES=CLASS` runs a class's
transitions on the host frame by frame, both ways, and checks each
damaged frame against a whole paint.

A page that ends says why where it was: "This page stopped: WHY.
Reload to try again." — its last word (a fault in its engine, out of
memory while doing what), or that the window stopped it after 30 s
on one command without a word to its host, or that it gave none (the
kernel's line in the log says what) — and the log's `page ID: crashed:
WHY`. Reload starts a fresh page domain in its place.

Three host commands serve the app: `save-as NAME DATA` (the Save
dialog; answers with the chosen name), `page-info ID` (a page
domain's memory and whether it is alive) and `log TEXT` (a line to the
log from inside `update`, where `echo` waits for the window to close).

### The address bar, search and Settings

**Who you are talking to.** While you are not typing in it, the
address shows its start: the scheme and the host, never the tail of a
long URL with the host scrolled off (it is cut with "…" at its end
instead). The site's registrable domain (`example.co.uk` of
`www.shop.example.co.uk`) is in the text's colour and the rest of the
address dimmed. A long chain of subdomains gives way to "…" from the
left, never hiding the registrable domain. A user name before the host
(`https://bank.example@evil.example/`) is not shown at all, and the
cue says "User name in address". A host written in punycode is shown in
its own letters only when each of its labels is in one script and that
script is one your language uses (Latin, for now: the browser is not
told the session's locale yet); `аpple` (a Cyrillic а) or a name all
in Cyrillic look-alikes stays `xn--…`. Before the address, a glyph says
what the connection is, never by colour alone: a padlock (secure,
https), a warning sign (http, a user name in the address, a reported
site), a file; the line under the page says it in words ("Not secure:
this page came over plain http, and what you type in it can be read on
the way"). The glyph is the Site panel's button. Click the address (or Tab to it)
and the whole URL is selected, as typed text replaces it. The registrable
domain comes from a short built-in table of the common multi-label
public suffixes (`co.uk`, `com.au`, `github.io`, …): moss does not carry
the full Public Suffix List, and a suffix it does not know counts as
the host's last label.

**Typing an address or a search.** What you type is read by one rule
([`url-typed`](commands/url-typed.md)): a scheme, `localhost`, an IP
address, a dotted name with a real-looking last part
(`example.com/news`), or a name with a path or port (`intranet/wiki`)
is an address; a leading `?` forces a search; anything with a space,
or that looks like no address, is a search. A single word (`moss`) is
both: Enter searches, and the row under it offers the site of that name
on your network, so neither is guessed silently. A list under the
title row shows, as you type, the history's pages and your bookmarks
that match: those whose host starts with what you typed first, then
those where each word you typed starts a word of the address or the
title; bookmarks before history, then the pages you visit most and
most lately. The first may complete what you type inline (the rest of
its host, selected: type on to replace it, Backspace to drop it, Enter
to go). Up and Down (or Tab) pick a row and Enter goes there; a click
on a row goes; Escape, or clicking elsewhere, puts the page's address
back. Nothing you type is sent anywhere until you press Enter: no
search engine is asked for suggestions as you type (that would send it
every letter), and there is no setting to turn that on.

**Search engines.** Kagi, DuckDuckGo, Brave Search, Startpage, Google,
Bing, Ecosia, Qwant and Wikipedia are there to choose in Settings, each
with a keyword: `w moss` asks Wikipedia, `k`, `d`, `b`, `s`, `g`,
`bing`, `e` and `q` the others. DuckDuckGo is the default until you
choose (Settings says so); an administrator's `search: "kagi"` (a
preset's id) in `conf/app/web.msh` is the default instead. You can add
your own engine: a name, an optional keyword, and its query URL with
`%s` where the words go, which must be https and have exactly one
`%s`; adding one makes it the engine, and it can be removed.

**Settings** (File > Settings…) are a pane of the window, in the
page's place, not a web page: Search (the engine, the list, adding and
removing your own); Privacy and security (HTTPS First, HTTPS Only or
Off; whether sites run scripts unless one is blocked, under the
administrator's rules and each site's own; Clear History, which deletes
the pages visited and the suggestions made from them and keeps
bookmarks; Cookies: Block Third-Party (the default: a site a page
loads from elsewhere may not keep or receive cookies), Block All, or
Allow All; the sites that keep something on this machine, each with
its storage and its cookie count, any one of them cleared with Clear
SITE; Clear Site Storage, which deletes what every site kept with
localStorage, and Clear Cookies, every cookie; known-bad sites, not
available yet); and About (the build, and the user agent sites are
told). Each takes effect at once: the next search, the next load. They
are kept in `state/browser/settings.msh` in the home.

**The page's title** is on the line under the page, at its left, beside
what the connection is and where a link goes. The window's own name
stays "Web": a page never names the window the top bar and the dock
show.

**Reported sites.** Before the browser goes to an address you chose,
it asks whether the site is reported as harmful; a reported site is
not loaded, and its place shows "This site is reported as …" with
**Go Back** and **Continue to the site anyway**. The list service that
will answer is not built yet; until then only a built-in test list of
reserved `.test` names (which no real site can have) answers.

**The history** is `state/browser/history.msh`: a line a visit (the
address alone, as before) and a line for a page's title. It is read
once when the window opens, a row a page, at most a thousand, and
written down to those when it has grown to twice as many lines.

### A page on another node

A tab's page can be hosted by another machine on the fabric: in the
Site panel, "Render on" lists this machine and the live peers, and
picking one moves the tab's page there — a fresh page domain on that
node, reloaded, with this window still its broker. The administrator's
policy can make it the default for new tabs (`render: 2` in
`conf/app/web.msh`). What crosses the fabric is what the page protocol
already made explicit: the window's commands and the bytes its broker
fetched go to the page, the page's events and the viewport rows it
repainted come back (LZ4-packed runs of changed rows, in a 32 KB
session buffer the window polls). The page there holds one channel to
the node's `webnode` service and nothing else; `webnode` holds no
network; the fetching, the storage, the clock and the trust roots stay
with the window. A node offers this by running the `webnode` unit
(profile `webnode`; the `webfab` drill is the two-node proof). The
`page` leaf's `node:` is the knob for any mshl GUI.

The other direction works too: "Fetch via" in the same panel sends the
tab's fetches out through a peer's network — its `webexit` unit, which
opens and reads with that node's network view and trust roots and hands
the bytes back; the page itself may live anywhere. The policy's `exit:`
makes it the default. A node offers this by running the `webexit` unit
(profile `webexithost`; the `webexit` drill is the two-node proof: a
name the window cannot reach, fetched through the peer that can). The
`page` leaf's `exit:` is the knob.

### What is not built

Very large pages outgrow the page's 40 MB for a document
and its layout and die (a 1.2 MB Wikipedia article takes 29 MB: the
DOM is ~7 MB and the layout ~17 MB, 1.1 KB a box); scripts run, with
the simple CORS case and no cookies, so a site whose API wants
credentials shows what its markup carried; scroll containers and sticky
boxes work vertically only; transforms sample nearest (a rotation's
edge is stairs) and the hit test ignores them, no merged `border-collapse` borders,
no subgrid or masonry, no `transitionend`/`animationend` events, no WebP,
animated GIF (the first frame shows) or `srcset`; SVG draws its shapes,
paths, strokes, `use`s and user-space clip paths but not gradients
(their mean colour), masks, filters or text; generated content is
`::before`/`::after` only (no `::marker`, `::first-line`,
`::first-letter` or `::selection` styling, no `content: url()`, and
counters other than `list-item` read 0: `counter-reset` and
`counter-increment` are not kept); the
hit test takes the deepest box under the pointer, not the topmost
painted one, and knows `visibility` and overflow clips but not
`pointer-events`; outlines draw solid whatever their style; right-to-left text
(Hebrew, Arabic, Persian, Urdu and the rest) reads in order, joined,
with `dir`, `bdi`, `bdo`, `direction` and `unicode-bidi`, start/end
alignment and logical properties, but the page cannot be scrolled
sideways (overflow past either edge is clipped) and typing those
scripts needs an input method moss does not have yet (paste works);
the scripts with no bundled face (Thaana, Syriac, N'Ko, Tibetan,
Syloti Nagri) and emoji show as boxes; bold is synthesized and there is
no italic; no cache, no cookie jar, and one parked connection per
page rather than a pool (the session's `webfetch` unit of the plan); no content coding in the page;
no stop button; a select cycles its options rather than opening a
list; a download's suggested name is not taken from the site's
`Content-Disposition` (the Save dialog comes before the request), a
download is not resumed, and one leaves through this machine's network
even when its tab fetches through another node's exit. A page on
another node streams a resource one 32 KB chunk per poll and shows no
memory figure in the Site panel; an exit node fetches for its clients
one at a time. Menus
are the generic window menu until client-defined menus exist. The
`page` leaf does not yet follow a window resize with a fresh buffer of
the new size in one step: the leaf's rect changes on the next render
and the page is told, so a maximized window shows the page relaid out
after a tick.

### Looking at a real site

`zig build webshot -- URL OUT.ppm [WIDTH] [HEIGHT] [ZOOM%]` renders a
URL on the host with the page domain's own pipeline and faces, caching
what it fetches under `zig-out/webshot-cache` (delete it to refetch).
`WEBSHOT_DUMP=needle` prints the box subtree of every element whose id
or class holds the needle; `WEBSHOT_FRAG=text` prints the fragments
carrying a string and the lines that reach them; `WEBSHOT_AT=x,y` the
boxes under a point and `WEBSHOT_BOX=n` a box's ancestors;
`WEBSHOT_SUB=box` prints a box's subtree; `WEBSHOT_TABLE=box` a table's
cells' minimum and maximum widths and the columns they make.
`WEBSHOT_SCRIPTS=1` runs the page's scripts first, as the page domain
would (the same engine over the same heap sizes, hooks answered from
webshot's pipeline, timers settled on a fake clock: `WEBSHOT_SETTLE`
ms of page time, 3000 by default), printing every console line and
uncaught error — each with its throw site, `script:line:col` and the
source around it — and a summary (scripts, errors, layouts for script
reads, requests, heap and bookkeeping bytes); `WEBSHOT_VERBOSE=1` adds
a line per compile and the bookkeeping heap's live bytes by size and
by allocating source line; `WEBSHOT_META_MB` and `WEBSHOT_HEAP_MB`
change the two heaps (32 and 16, the page's). This is how a real
site's script failures are found in a second rather than a boot.
`WEBSHOT_PAGE=1` runs the parse, sheets, cascade and layout in the page
domain's memory, decodes each picture in a 6 MB scratch as the page
does (a picture too big for it fails here too), and prints a census — node, box and fragment counts and
record sizes, list capacities, text and attribute buffers, and a
histogram of the layout's allocations by size, the layout arena's
bytes by allocating source line, and the inline layouts' counts
(lines made, appends that grew a list, the scratch stack's peak and
how often a pass fell back to the arena) — and `WEBSHOT_REGION=MB`
sizes the region it probes (default 40). `WEBSHOT_NOSCAN=1` turns the
collector's stack scan off (unsafe; for comparison). `WEBSHOT_BUDGET=N`
is the scripts' execution budget in millions of steps (300 by default):
a script that never ends stops with a RangeError, and the log carries
the frames it was in, innermost first, and the compile tallies (how
many bodies the parser dropped and why the rest stayed).
`WEBSHOT_DARK=1` renders as the session's dark appearance does
(`prefers-color-scheme: dark`), `WEBSHOT_VH=N` sets the viewport's
height (800) for `vh` and media queries, and `WEBSHOT_CLICK=x,y` (with
scripts) clicks there once the timers settle — the element the page's
hit test finds gets the `click` event, the timers settle again, and the
picture is what the page's script made of it; the line it prints names
the element hit. Headless
Chrome with the page's User-Agent (`Mozilla/5.0 (moss; aarch64) Moss/0.1`,
`x86_64` on that port; `lib/web/agent.zig`, the one string requests
carry and `navigator.userAgent` reads) makes the
reference, and `tools/webref` makes the comparison: one cached page,
one viewport, both renderers over the same bytes and no network (each in
an empty network namespace; Chrome's requests answered from
`zig-out/webshot-cache` over the DevTools protocol, the rest refused),
every element's box matched by its path (`WEBSHOT_GEOM=PATH` writes
moss's side; `tools/webref-geom.js` Chrome's) and the differences ranked
by cause: structural (a layout feature) apart from text (fonts), with
the CSS features Chrome says the element uses, transforms compared, and
a picture, moss | Chrome | the pixels that differ. `WEBSHOT_CLICK=#id`
clicks an element's centre and `WEBSHOT_CLICKS=N` repeats the click.
HACKING.md has the workflow; DESIGN.md, "A reference browser was on
the machine all day", what it measured first.

On the device, `tools/guidrive.py LOG PORT URL...` drives a headless
desktop: start `run-gui`'s QEMU by hand with `-display none -qmp
tcp:127.0.0.1:PORT,server=on,wait=off -serial file:LOG -append
"profile=guishell interactive"`, and the script signs in, opens Web,
types each URL and waits for the page domain's `webpage: loaded in`
line, which carries the phase times, the document and layout bytes,
the script count and errors, and the script heap; every script fetched
logs its size and the document heap's fill beside it, which is how a
page that fills the heap between two fetches is told from one that is
merely big; each reclaim logs what it freed and both script heaps; and
when the region runs out the page prints its document allocations by
size and by the return address that asked (`objdump -d -l` on the page
image names them). A page that says
"No page host: …" in its status line names the step of the host's
setup that refused (the image's manifest, the stage, the spawn);
init's `store:` line at boot says what the program store installed,
pruned and failed to write, and the MB left.

## Dig deeper

- `ROADMAP.md`, "A web browser": the arc, its locked decisions and
  stages, each with its exit criterion and what it found.
- `DESIGN.md`, "The web": the as-built story of every stage.
- `docs/networking.md`: `fetch`, the HTML and CSS commands, `web-render`.
- `docs/testing.md`: the `web`, `webpage` and `browser` drills.
