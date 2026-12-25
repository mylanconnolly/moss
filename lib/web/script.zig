//! Scripts meet the page: the DOM a script sees, over `dom.Document`,
//! for the JavaScript engine in `lib/js`. One comptime interface table
//! (`interfaces`) names every interface, its parent, its methods,
//! attributes and constants; `Page.init` walks it once to build the
//! prototype chain (EventTarget → Node → Element → HTMLElement …) and
//! the constructors on the global, so a binding is one table row and
//! one native. A node's wrapper is an object of class `dom` whose
//! internal slot is the node's index — made on first touch, kept in a
//! table the collector traces, so `a === a.parentNode.firstChild` holds
//! and listeners live on the wrapper. Events dispatch through the DOM
//! Events phases (capture, target, bubble) over the wrappers that exist
//! — a node no script has touched has no listeners. Timers and animation
//! frames queue here and run when the page's loop asks (`runDue`); the
//! engine's own job queue is the microtask queue. The page that embeds
//! this decides what a mutation means (`takeDirty`: lay out again) and
//! where `console` goes (`Host.log`); this file knows no channel.
const std = @import("std");
const js = @import("../js.zig");
const dom = @import("dom.zig");
const html = @import("html.zig");
const selectors = @import("selectors.zig");
const url = @import("url.zig");
const framing = @import("framing.zig");
const css = @import("css.zig");
const stylelib = @import("style.zig");
const invalidate = @import("invalidate.zig");
const observers = @import("observers.zig");
const lazy = @import("script_lazy.zig");
pub const BoxQuery = observers.BoxQuery;
pub const BoxAnswer = observers.BoxAnswer;
const Vm = js.vm.Vm;
const Value = js.value.Value;
const Object = js.object.Object;
const Symbol = js.object.Symbol;
const Key = js.object.Key;
const Error = js.vm.Error;
const NativeFn = js.vm.NativeFn;
const NodeId = dom.NodeId;

pub const Level = enum { log, warn, err };

/// What the embedder provides: where console lines and script errors
/// go, and how an external script's text is fetched (null: `src`
/// scripts are skipped, with a log line).
pub const Host = struct {
    ctx: *anyopaque,
    log: *const fn (ctx: *anyopaque, level: Level, text: []const u8) void,
    /// A wall clock in milliseconds, for the setup line `init` logs
    /// (the VM's `host_now` is the page's own clock, which a tool may
    /// drive by hand). Without one, no line.
    clock: ?*const fn () u64 = null,
    /// A finer clock, in nanoseconds, for what the page counts in small
    /// pieces (`Page.parse_ns`). Without one, nothing is counted.
    ns_clock: ?*const fn () u64 = null,
    fetch: ?*const fn (ctx: *anyopaque, abs_url: []const u8) ?[]const u8 = null,
    /// A fetched body is done with (the code keeps its own copy): the
    /// host may free it.
    release: ?*const fn (ctx: *anyopaque, body: []const u8) void = null,
    /// A reclaim (`Page.reclaim`) asks the host for the nodes it holds
    /// by id (a focus, a pressed control): `p.markRoot` each.
    roots: ?*const fn (ctx: *anyopaque, p: *Page) void = null,
    /// A node's slot was reclaimed: whatever the host kept by its id (a
    /// decoded picture) goes.
    swept: ?*const fn (ctx: *anyopaque, id: NodeId) void = null,
    /// The same for a node of frame document `di` (a host that keeps a
    /// frame's pictures by their document and node).
    swept_frame: ?*const fn (ctx: *anyopaque, di: u32, id: NodeId) void = null,
    /// Where the host is with picture element `id` of the current
    /// document (`Page.cur`): `img.complete` is false while it is
    /// fetching or decoding it. Null hook: always complete.
    picture_state: ?*const fn (ctx: *anyopaque, id: NodeId) PictureState = null,
    /// An element's box in CSS pixels relative to the viewport (x, y, w,
    /// h), laid out fresh if the document changed; null when it has no box.
    rect: ?*const fn (ctx: *anyopaque, id: NodeId) ?[4]f64 = null,
    /// A picture's natural size in CSS pixels (its density applied), from
    /// what the host decoded — no style or layout asked; null when the
    /// host has none decoded for it (HTML: no image available, so 0).
    natural: ?*const fn (ctx: *anyopaque, id: NodeId) ?[2]f64 = null,
    /// A computed property's value as CSS text, into `buf`; null when the
    /// property is not one the cascade computes.
    computed: ?*const fn (ctx: *anyopaque, id: NodeId, name: []const u8, buf: []u8) ?[]const u8 = null,
    /// The same for the element's generated box (`getComputedStyle(el,
    /// '::before')`): `pe` 0 is `::before`, 1 `::after`.
    computed_pseudo: ?*const fn (ctx: *anyopaque, id: NodeId, pe: u8, name: []const u8, buf: []u8) ?[]const u8 = null,
    /// Scroll the viewport to a document position (CSS pixels).
    scroll: ?*const fn (ctx: *anyopaque, x: f64, y: f64) void = null,
    /// An element's own scroll offset (a scroll container's): read it
    /// (`set` null), or set it; the offset after.
    element_scroll: ?*const fn (ctx: *anyopaque, id: NodeId, set: ?f64) f64 = null,
    /// The same across (`scrollLeft`). A host snaps either to the
    /// container's snap positions (CSS Scroll Snap 1).
    element_scroll_x: ?*const fn (ctx: *anyopaque, id: NodeId, set: ?f64) f64 = null,
    /// A box's scrollable size in CSS pixels (`scrollWidth`,
    /// `scrollHeight`); null: none known (its client size stands).
    scroll_size: ?*const fn (ctx: *anyopaque, id: NodeId) ?[2]f64 = null,
    /// The observers' questions (`observers.zig`): each element's box in
    /// the viewport, what clips it short of its root, the root's area —
    /// from the layout the host last made (laid out first only if the
    /// document changed since, as `rect`). Null: nothing has a box.
    boxes: ?*const fn (ctx: *anyopaque, q: []const BoxQuery, out: []BoxAnswer) void = null,
    /// A script's own request (`fetch`, XMLHttpRequest): the whole
    /// resource through the host's broker into `a`; false when refused,
    /// with `out.refused` saying why. `origin` is the page's for a
    /// cross-origin request (the host does the CORS check), else empty.
    request: ?*const fn (ctx: *anyopaque, a: std.mem.Allocator, abs_url: []const u8, post: bool, body: []const u8, origin: []const u8, out: *Response) bool = null,
    /// A frame's navigation (HTML §7.4.2 for a child navigable): the
    /// document at `abs_url` for the page's frame slot `slot`, from its
    /// document slot `parent` under referrer policy `policy`, whole into
    /// `a`. The host decides whether it may be framed (`X-Frame-Options`,
    /// `frame-ancestors`) and records it as that slot's: the page's later
    /// requests for the slot are answered for it. False when refused.
    frame_load: ?*const fn (ctx: *anyopaque, a: std.mem.Allocator, abs_url: []const u8, parent: u4, slot: u4, policy: u3, out: *Response) bool = null,
    /// A script's request started without waiting (`fetch`,
    /// XMLHttpRequest, `navigator.sendBeacon`): the id its arrivals come
    /// back under (`Page.netDeliver`), or null when the host cannot (the
    /// request is then made whole through `request`). `keepalive`: it
    /// outlives the document; `detached`: nobody takes the answer.
    /// `headers`: the script's own, "name: value" lines (the host keeps
    /// what a page may set: `netqueue.pageHeaders`).
    start: ?*const fn (ctx: *anyopaque, abs_url: []const u8, post: bool, body: []const u8, origin: []const u8, headers: []const u8, keepalive: bool, detached: bool, creds: Creds, no_cors: bool) ?u32 = null,
    /// The script lets request `id` go (an abort).
    abort: ?*const fn (ctx: *anyopaque, id: u32) void = null,
    /// Request `id` to its end now, its arrivals delivered meanwhile
    /// (`netDeliver` with `nested`): a synchronous XMLHttpRequest.
    wait: ?*const fn (ctx: *anyopaque, id: u32) void = null,
    /// What became of request `id`'s answer, for the host's line: "read:
    /// text" (how the body was read), "threw: …" (the script it went to
    /// threw), "json: …" (it did not parse).
    note: ?*const fn (ctx: *anyopaque, id: u32, what: []const u8) void = null,
    /// Start fetching a subresource the page will ask `fetch` for soon
    /// (a script a script inserted, a module an import names), at a
    /// `netqueue.Priority`: the host's requests go side by side.
    prefetch: ?*const fn (ctx: *anyopaque, abs_url: []const u8, prio: u3) void = null,
    /// Whether `fetch(abs_url)` would return now, without waiting on the
    /// network: false while what was started early for it is on its way.
    ready: ?*const fn (ctx: *anyopaque, abs_url: []const u8) bool = null,
    /// `localStorage` (and, `session`, the tab's `sessionStorage`), kept
    /// by the host per origin under a quota; `document.cookie` and the
    /// storage's usage are operations of the same call. A text answer
    /// may be the host's own memory (a long value), valid until the
    /// next call.
    storage: ?*const fn (ctx: *anyopaque, op: StorageOp, session: bool, key: []const u8, value: []const u8, buf: []u8) StorageResult = null,
    /// The user-agent stylesheet, parsed: what `getComputedStyle` runs
    /// the cascade with for a document that is not the page's (an
    /// iframe's, one a script made), which the page does not lay out.
    ua_sheet: ?*const stylelib.Sheet = null,
    /// An allocator for a native's heavy transient work (a frame's
    /// cascade), used as a stack within one native and freed before it
    /// returns: the page's layout scratch, not the script heap, whose
    /// size classes never give a big block back (2026-09-28: three
    /// hundred frame cascades exhausted a 16 MB heap). Null: `a`.
    scratch: ?*const fn (ctx: *anyopaque) std.mem.Allocator = null,
    /// A script navigates (`location.href = …`, `assign`, `reload`): the
    /// host loads the URL once the script is done.
    navigate: ?*const fn (ctx: *anyopaque, abs_url: []const u8) void = null,
    /// The document's URL (pushState, a hash) or title changed under
    /// script: the host's chrome follows.
    changed: ?*const fn (ctx: *anyopaque, what: Changed, text: []const u8) void = null,
    /// `form.submit()`: the host submits the form as a click would.
    submit: ?*const fn (ctx: *anyopaque, form: NodeId) void = null,
    /// `el.click()` not prevented: the host does what a click does.
    activate: ?*const fn (ctx: *anyopaque, id: NodeId) void = null,
    /// A script moved the focus (`el.focus()`, `el.blur()`: null is the
    /// viewport): the host's caret and focus ring follow. The page has
    /// fired the focus events already; the host does not call `focus`.
    focused: ?*const fn (ctx: *anyopaque, id: ?NodeId) void = null,
    /// A document's script element ran: what fetching, compiling and
    /// running it took (by `clock`; nothing is timed without one), for
    /// the host's log — a load's "scripts N ms" says nothing of where.
    ran: ?*const fn (ctx: *anyopaque, name: []const u8, t: ScriptTimes) void = null,
    /// The element of the current document at a viewport point (CSS
    /// pixels): `elementFromPoint`.
    hit: ?*const fn (ctx: *anyopaque, x: f64, y: f64) ?NodeId = null,
    /// The host lays frames out (`web.frameview`): its geometry hooks
    /// (`rect`, `computed`, `natural`, the scrolls) answer for the
    /// current document (`Page.cur`), a frame's included, and its
    /// `submit`, `activate` and `focused` act in it. Off, a frame's
    /// geometry is a cascade run here and its activations go nowhere.
    frames: bool = false,
};

/// One script element's cost, in milliseconds of the host's clock.
pub const ScriptTimes = struct { fetch_ms: u64 = 0, compile_ms: u64 = 0, run_ms: u64 = 0, bytes: usize = 0 };

pub const Changed = enum { url, title };

/// What the page's scripts are running as, for a change's account: a
/// relayout between two scroll steps said only "a relayout" on the board
/// (Reddit's front page, 2026-12-17), and the question was who made it.
/// A task that runs longer than this is stopped (`Vm.poll`): the page
/// survives a script stuck in a loop, where the host's watchdog (30 s
/// of a page not answering) would have killed it.
pub const task_limit_ms: f64 = 10_000;
/// Times a timer's function may be stopped before its timers go.
pub const offender_limit: u8 = 3;
const Offender = struct { func: Value, n: u8 };

pub const Task = enum {
    none,
    script,
    timer,
    animation_frame,
    message,
    load_event,
    observers,
    intersection_callback,
    idle_callback,
    network,

    pub fn text(t: Task) []const u8 {
        return switch (t) {
            // Scripts run outside the loop's own tasks only from what
            // the host sends: a click, a key, a scroll, a history step.
            .none => "an event the host sent",
            .script => "a script element",
            .timer => "a timer",
            .animation_frame => "an animation frame",
            .message => "a posted message",
            .load_event => "a load event",
            .observers => "a resize observer's callback",
            .intersection_callback => "an intersection observer's callback",
            .idle_callback => "an idle callback",
            .network => "a network answer",
        };
    }
};

/// The first change that made the document need a relayout since the
/// host last asked (`Page.takeDirty`): what kind, on which node, under
/// which task — "attribute class on <div class=x> in a timer" — so a
/// host's log names the cause of a relayout instead of counting it.
/// Changes to nodes outside the document (a template being filled, a
/// fragment built before insertion) make none: nothing laid out can see
/// them.
pub const Change = struct {
    kind: Kind = .none,
    node: NodeId = 0,
    name_buf: [32]u8 = undefined,
    name_len: u8 = 0,
    task: Task = .none,

    pub const Kind = enum { none, attribute, attribute_removed, inserted, removed, text, focus, shadow_root, sheet, defined, title, value, checked, form_reset, document, reclaim };

    pub fn name(c: *const Change) []const u8 {
        return c.name_buf[0..c.name_len];
    }

    /// One line's worth: `kind name on <tag id/class> in task`.
    pub fn describe(c: *const Change, doc: *const dom.Document, buf: []u8) []const u8 {
        var el_buf: [96]u8 = undefined;
        const el = describeNode(doc, c.node, &el_buf);
        const kind = switch (c.kind) {
            .none => "nothing",
            .attribute => "attribute",
            .attribute_removed => "attribute removed",
            .inserted => "a node inserted into",
            .removed => "a node removed from",
            .text => "text of",
            .focus => "the focus",
            .shadow_root => "a shadow root on",
            .sheet => "a style sheet",
            .defined => "a custom element defined:",
            .title => "the title",
            .value => "a control's value on",
            .checked => "checkedness on",
            .form_reset => "a form reset:",
            .document => "the document rewritten",
            .reclaim => "nodes reclaimed",
        };
        return std.fmt.bufPrint(buf, "{s}{s}{s} {s} in {s}", .{ kind, if (c.name_len > 0) " " else "", c.name(), el, c.task.text() }) catch buf[0..0];
    }
};

/// `<tag id=…>` or `<tag class=…>` (the first 40 bytes), for a log.
pub fn describeNode(doc: *const dom.Document, id: NodeId, buf: []u8) []const u8 {
    if (id >= doc.nodes.len) return "(gone)";
    const n = doc.get(id);
    if (n.kind == .text) return if (n.parent) |par| (if (par != id) describeNode(doc, par, buf) else "#text") else "#text";
    if (n.kind != .element) return if (id == dom.document_id) "the document" else "a node";
    if (doc.getAttr(id, "id")) |v| return std.fmt.bufPrint(buf, "<{s} id={s}>", .{ n.name[0..@min(n.name.len, 24)], v[0..@min(v.len, 40)] }) catch "<?>";
    if (doc.getAttr(id, "class")) |v| return std.fmt.bufPrint(buf, "<{s} class={s}>", .{ n.name[0..@min(n.name.len, 24)], v[0..@min(v.len, 40)] }) catch "<?>";
    return std.fmt.bufPrint(buf, "<{s}>", .{n.name[0..@min(n.name.len, 40)]}) catch "<?>";
}

/// How the document's URL last changed under script, for the host's
/// `changed(.url, …)` to read off the page (`url_change`, with
/// `history_index` saying where in the document's entries it is now):
/// a new entry (`pushState`, a fragment), the current entry rewritten
/// (`replaceState`), or a step through the entries (`back`, `go`, the
/// host's own `traverse`). None of them is a load.
pub const UrlChange = enum(u8) { push = 1, replace = 2, traverse = 3 };

/// A script request's credentials mode (Fetch §2.2.5), told to the host,
/// which decides what it means for the request's cookies.
pub const Creds = enum(u2) { same_origin = 0, omit = 1, include = 2 };

pub const StorageOp = enum { get, set, remove, clear, key_at, length, usage, cookie_get, cookie_set, cookie_enabled };
pub const StorageResult = union(enum) { ok, none, text: []const u8, count: u32, quota };

/// What a request came back with.
pub const Response = struct {
    status: u16 = 0,
    url: []const u8 = "",
    content_type: []const u8 = "",
    body: []const u8 = "",
    refused: []const u8 = "",
};

/// A node wrapper's, token list's or event's internal slot.
const Slot = extern struct {
    kind: u32,
    id: u32,
    flags: u32 = 0,
    /// Which of the page's documents the node is in (0: the page's own).
    doc: u32 = 0,
};
const slot_node: u32 = 0;
const slot_tokens: u32 = 1;
const slot_event: u32 = 2;
/// An element's `style` (flags 0) or its computed style (flags 1).
const slot_style: u32 = 3;
const style_computed: u32 = 1;
/// A computed style of the element's `::before` / `::after` box.
const style_before: u32 = 2;
const style_after: u32 = 4;
/// A Storage: flags 0 = the host's `localStorage`, 1 = `sessionStorage`.
const slot_storage: u32 = 4;
const storage_session: u32 = 1;
/// A CSSStyleSheet over a `<style>` or `<link>` element (`id`).
const slot_sheet: u32 = 5;
/// A NodeIterator or TreeWalker (`id` = its root; the rest in properties).
const slot_traversal: u32 = 6;
/// A Range (`id` unused; the boundary points in properties).
const slot_range: u32 = 7;

// Event flags.
const ev_stop: u32 = 1 << 0;
const ev_stop_immediate: u32 = 1 << 1;
const ev_canceled: u32 = 1 << 2;
const ev_dispatching: u32 = 1 << 3;
const ev_bubbles: u32 = 1 << 4;
const ev_cancelable: u32 = 1 << 5;
const ev_trusted: u32 = 1 << 6;
/// The event crosses shadow boundaries (DOM §2.2 "composed flag").
const ev_composed: u32 = 1 << 7;
/// A passive listener is running: preventDefault is ignored.
const ev_in_passive: u32 = 1 << 8;
/// A constructed CSSStyleSheet: the slot's `id` is its index in the
/// document's `constructed` list, not an element.
const sheet_constructed: u32 = 1 << 31;

const Method = struct { name: []const u8, len: u32 = 0, f: NativeFn };
const Attr = struct { name: []const u8, get: NativeFn, set: ?NativeFn = null };
const Const = struct { name: []const u8, value: i32 };
const Iface = struct {
    name: []const u8,
    parent: ?[]const u8 = null,
    /// `new X(...)` is allowed (Event); every other constructor throws.
    constructible: bool = false,
    methods: []const Method = &.{},
    attrs: []const Attr = &.{},
    consts: []const Const = &.{},
};

const node_consts = [_]Const{
    .{ .name = "ELEMENT_NODE", .value = 1 },
    .{ .name = "ATTRIBUTE_NODE", .value = 2 },
    .{ .name = "TEXT_NODE", .value = 3 },
    .{ .name = "CDATA_SECTION_NODE", .value = 4 },
    .{ .name = "PROCESSING_INSTRUCTION_NODE", .value = 7 },
    .{ .name = "COMMENT_NODE", .value = 8 },
    .{ .name = "DOCUMENT_NODE", .value = 9 },
    .{ .name = "DOCUMENT_TYPE_NODE", .value = 10 },
    .{ .name = "DOCUMENT_FRAGMENT_NODE", .value = 11 },
};

/// The query methods any node with children answers.
const parent_methods = [_]Method{
    .{ .name = "querySelector", .len = 1, .f = querySelector },
    .{ .name = "querySelectorAll", .len = 1, .f = querySelectorAll },
    .{ .name = "getElementsByTagName", .len = 1, .f = getElementsByTagName },
    .{ .name = "getElementsByClassName", .len = 1, .f = getElementsByClassName },
    .{ .name = "append", .f = appendNodes },
    .{ .name = "prepend", .f = prependNodes },
    .{ .name = "replaceChildren", .f = replaceChildren },
};
const parent_attrs = [_]Attr{
    .{ .name = "children", .get = getChildren },
    .{ .name = "firstElementChild", .get = getFirstElementChild },
    .{ .name = "lastElementChild", .get = getLastElementChild },
    .{ .name = "childElementCount", .get = getChildElementCount },
};

/// The table. Parents come before their children: the chain is built
/// in one pass.
pub const interfaces = [_]Iface{
    .{ .name = "EventTarget", .constructible = true, .methods = &.{
        .{ .name = "addEventListener", .len = 2, .f = addEventListener },
        .{ .name = "removeEventListener", .len = 2, .f = removeEventListener },
        .{ .name = "dispatchEvent", .len = 1, .f = dispatchEventNative },
    } },
    .{ .name = "Node", .parent = "EventTarget", .consts = &node_consts, .attrs = &.{
        .{ .name = "nodeType", .get = getNodeType },
        .{ .name = "nodeName", .get = getNodeName },
        .{ .name = "nodeValue", .get = getNodeValue, .set = setNodeValue },
        .{ .name = "textContent", .get = getTextContent, .set = setTextContent },
        .{ .name = "parentNode", .get = getParentNode },
        .{ .name = "parentElement", .get = getParentElement },
        .{ .name = "childNodes", .get = getChildNodes },
        .{ .name = "firstChild", .get = getFirstChild },
        .{ .name = "lastChild", .get = getLastChild },
        .{ .name = "previousSibling", .get = getPreviousSibling },
        .{ .name = "nextSibling", .get = getNextSibling },
        .{ .name = "ownerDocument", .get = getOwnerDocument },
        .{ .name = "isConnected", .get = getIsConnected },
        .{ .name = "baseURI", .get = getBaseURI },
    }, .methods = &.{
        .{ .name = "appendChild", .len = 1, .f = appendChild },
        .{ .name = "insertBefore", .len = 2, .f = insertBefore },
        .{ .name = "removeChild", .len = 1, .f = removeChild },
        .{ .name = "replaceChild", .len = 2, .f = replaceChild },
        .{ .name = "cloneNode", .f = cloneNode },
        .{ .name = "contains", .len = 1, .f = containsNode },
        .{ .name = "hasChildNodes", .f = hasChildNodes },
        .{ .name = "compareDocumentPosition", .len = 1, .f = compareDocumentPosition },
        .{ .name = "getRootNode", .f = getRootNode },
        .{ .name = "isSameNode", .len = 1, .f = isSameNode },
        .{ .name = "isEqualNode", .len = 1, .f = isEqualNode },
        .{ .name = "normalize", .f = normalizeNode },
    } },
    .{ .name = "Document", .parent = "Node", .constructible = true, .attrs = &parent_attrs ++ [_]Attr{
        .{ .name = "documentElement", .get = getDocumentElement },
        .{ .name = "head", .get = getHead },
        .{ .name = "body", .get = getBody },
        .{ .name = "title", .get = getTitle, .set = setTitle },
        .{ .name = "URL", .get = getDocumentURL },
        .{ .name = "documentURI", .get = getDocumentURL },
        .{ .name = "readyState", .get = getReadyState },
        .{ .name = "defaultView", .get = getDefaultView },
        .{ .name = "characterSet", .get = getCharacterSet },
        .{ .name = "compatMode", .get = getCompatMode },
        .{ .name = "activeElement", .get = getActiveElement },
        .{ .name = "implementation", .get = getImplementation },
        .{ .name = "doctype", .get = getDoctype },
        .{ .name = "location", .get = getLocation },
        .{ .name = "referrer", .get = getReferrer },
        .{ .name = "domain", .get = getDomain, .set = setDomain },
        .{ .name = "forms", .get = getForms },
        .{ .name = "images", .get = getImages },
        .{ .name = "links", .get = getLinks },
        .{ .name = "scripts", .get = getScripts },
        .{ .name = "styleSheets", .get = getStyleSheets },
        .{ .name = "adoptedStyleSheets", .get = getAdoptedSheets, .set = setAdoptedSheets },
    }, .methods = &parent_methods ++ [_]Method{
        .{ .name = "getElementById", .len = 1, .f = getElementById },
        .{ .name = "createElement", .len = 1, .f = createElement },
        .{ .name = "createElementNS", .len = 2, .f = createElementNS },
        .{ .name = "createTextNode", .len = 1, .f = createTextNode },
        .{ .name = "createComment", .len = 1, .f = createComment },
        .{ .name = "createCDATASection", .len = 1, .f = createCDATASection },
        .{ .name = "createProcessingInstruction", .len = 2, .f = createProcessingInstruction },
        .{ .name = "createDocumentFragment", .f = createDocumentFragment },
        .{ .name = "createEvent", .len = 1, .f = createEvent },
        .{ .name = "createNodeIterator", .len = 1, .f = createNodeIterator },
        .{ .name = "createTreeWalker", .len = 1, .f = createTreeWalker },
        .{ .name = "createRange", .f = createRange },
        .{ .name = "importNode", .len = 1, .f = importNode },
        .{ .name = "adoptNode", .len = 1, .f = adoptNode },
        .{ .name = "hasFocus", .f = hasFocus },
        .{ .name = "elementFromPoint", .len = 2, .f = elementFromPoint },
        .{ .name = "write", .f = documentWrite },
        .{ .name = "writeln", .f = documentWriteln },
        .{ .name = "open", .f = documentOpen },
        .{ .name = "close", .f = documentClose },
    } },
    .{ .name = "DocumentFragment", .parent = "Node", .constructible = true, .attrs = &parent_attrs, .methods = &parent_methods ++ [_]Method{
        .{ .name = "getElementById", .len = 1, .f = getElementById },
    } },
    .{ .name = "ShadowRoot", .parent = "DocumentFragment", .attrs = &.{
        .{ .name = "mode", .get = shadowMode },
        .{ .name = "host", .get = shadowHost },
        .{ .name = "delegatesFocus", .get = shadowDelegatesFocus },
        .{ .name = "slotAssignment", .get = shadowSlotAssignment },
        .{ .name = "clonable", .get = shadowClonable },
        .{ .name = "serializable", .get = shadowSerializable },
        .{ .name = "innerHTML", .get = getInnerHTML, .set = setInnerHTML },
        .{ .name = "activeElement", .get = getActiveElement },
        .{ .name = "adoptedStyleSheets", .get = getAdoptedSheets, .set = setAdoptedSheets },
    }, .methods = &.{
        .{ .name = "getHTML", .f = getHTMLNative },
        .{ .name = "setHTMLUnsafe", .len = 1, .f = setHTMLUnsafeNative },
    } },
    .{ .name = "DocumentType", .parent = "Node", .attrs = &.{
        .{ .name = "name", .get = getNodeName },
        .{ .name = "publicId", .get = getPublicId },
        .{ .name = "systemId", .get = getSystemId },
    } },
    .{ .name = "CharacterData", .parent = "Node", .attrs = &.{
        .{ .name = "data", .get = getNodeValue, .set = setNodeValue },
        .{ .name = "length", .get = getDataLength },
    }, .methods = &.{
        .{ .name = "remove", .f = removeSelf },
        .{ .name = "before", .f = insertBeforeSelf },
        .{ .name = "after", .f = insertAfterSelf },
        .{ .name = "replaceWith", .f = replaceWith },
        .{ .name = "substringData", .len = 2, .f = cdSubstringData },
        .{ .name = "appendData", .len = 1, .f = cdAppendData },
        .{ .name = "insertData", .len = 2, .f = cdInsertData },
        .{ .name = "deleteData", .len = 2, .f = cdDeleteData },
        .{ .name = "replaceData", .len = 3, .f = cdReplaceData },
    } },
    .{ .name = "Text", .parent = "CharacterData", .constructible = true, .attrs = &.{
        .{ .name = "wholeText", .get = getNodeValue },
        .{ .name = "assignedSlot", .get = getAssignedSlot },
    }, .methods = &.{
        .{ .name = "splitText", .len = 1, .f = textSplit },
    } },
    .{ .name = "NodeIterator", .attrs = &.{
        .{ .name = "root", .get = travRoot },
        .{ .name = "whatToShow", .get = travWhatToShow },
        .{ .name = "filter", .get = travFilter },
        .{ .name = "referenceNode", .get = iterReferenceNode },
        .{ .name = "pointerBeforeReferenceNode", .get = iterPointerBefore },
    }, .methods = &.{
        .{ .name = "nextNode", .f = iterNextNode },
        .{ .name = "previousNode", .f = iterPreviousNode },
        .{ .name = "detach", .f = noopNative },
    } },
    .{ .name = "TreeWalker", .attrs = &.{
        .{ .name = "root", .get = travRoot },
        .{ .name = "whatToShow", .get = travWhatToShow },
        .{ .name = "filter", .get = travFilter },
        .{ .name = "currentNode", .get = walkerCurrent, .set = walkerSetCurrent },
    }, .methods = &.{
        .{ .name = "parentNode", .f = walkerParentNode },
        .{ .name = "firstChild", .f = walkerFirstChild },
        .{ .name = "lastChild", .f = walkerLastChild },
        .{ .name = "previousSibling", .f = walkerPreviousSibling },
        .{ .name = "nextSibling", .f = walkerNextSibling },
        .{ .name = "previousNode", .f = walkerPreviousNode },
        .{ .name = "nextNode", .f = walkerNextNode },
    } },
    .{ .name = "Range", .constructible = true, .consts = &.{
        .{ .name = "START_TO_START", .value = 0 },
        .{ .name = "START_TO_END", .value = 1 },
        .{ .name = "END_TO_END", .value = 2 },
        .{ .name = "END_TO_START", .value = 3 },
    }, .attrs = &.{
        .{ .name = "startContainer", .get = rangeStartContainer },
        .{ .name = "startOffset", .get = rangeStartOffset },
        .{ .name = "endContainer", .get = rangeEndContainer },
        .{ .name = "endOffset", .get = rangeEndOffset },
        .{ .name = "collapsed", .get = rangeCollapsed },
        .{ .name = "commonAncestorContainer", .get = rangeCommonAncestor },
    }, .methods = &.{
        .{ .name = "setStart", .len = 2, .f = rangeSetStart },
        .{ .name = "setEnd", .len = 2, .f = rangeSetEnd },
        .{ .name = "setStartBefore", .len = 1, .f = rangeSetStartBefore },
        .{ .name = "setStartAfter", .len = 1, .f = rangeSetStartAfter },
        .{ .name = "setEndBefore", .len = 1, .f = rangeSetEndBefore },
        .{ .name = "setEndAfter", .len = 1, .f = rangeSetEndAfter },
        .{ .name = "collapse", .f = rangeCollapse },
        .{ .name = "selectNode", .len = 1, .f = rangeSelectNode },
        .{ .name = "selectNodeContents", .len = 1, .f = rangeSelectNodeContents },
        .{ .name = "compareBoundaryPoints", .len = 2, .f = rangeCompareBoundaryPoints },
        .{ .name = "deleteContents", .f = rangeDeleteContents },
        .{ .name = "extractContents", .f = rangeExtractContents },
        .{ .name = "cloneContents", .f = rangeCloneContents },
        .{ .name = "insertNode", .len = 1, .f = rangeInsertNode },
        .{ .name = "surroundContents", .len = 1, .f = rangeSurroundContents },
        .{ .name = "cloneRange", .f = rangeCloneRange },
        .{ .name = "detach", .f = noopNative },
        .{ .name = "toString", .f = rangeToString },
        .{ .name = "isPointInRange", .len = 2, .f = rangeIsPointInRange },
        .{ .name = "comparePoint", .len = 2, .f = rangeComparePoint },
        .{ .name = "intersectsNode", .len = 1, .f = rangeIntersectsNode },
        .{ .name = "createContextualFragment", .len = 1, .f = rangeCreateContextualFragment },
    } },
    .{ .name = "Comment", .parent = "CharacterData", .constructible = true },
    .{ .name = "CDATASection", .parent = "Text" },
    .{ .name = "ProcessingInstruction", .parent = "CharacterData", .attrs = &.{
        .{ .name = "target", .get = getPiTarget },
    } },
    .{ .name = "Element", .parent = "Node", .attrs = &parent_attrs ++ [_]Attr{
        .{ .name = "tagName", .get = getTagName },
        .{ .name = "localName", .get = getLocalName },
        .{ .name = "prefix", .get = getPrefix },
        .{ .name = "namespaceURI", .get = getNamespaceURI },
        .{ .name = "id", .get = getId, .set = setId },
        .{ .name = "className", .get = getClassName, .set = setClassName },
        .{ .name = "classList", .get = getClassList },
        .{ .name = "innerHTML", .get = getInnerHTML, .set = setInnerHTML },
        .{ .name = "outerHTML", .get = getOuterHTML, .set = setOuterHTML },
        .{ .name = "nextElementSibling", .get = getNextElementSibling },
        .{ .name = "previousElementSibling", .get = getPreviousElementSibling },
        .{ .name = "style", .get = getStyle },
        .{ .name = "clientWidth", .get = getClientWidth },
        .{ .name = "clientHeight", .get = getClientHeight },
        .{ .name = "clientTop", .get = getZero },
        .{ .name = "clientLeft", .get = getZero },
        .{ .name = "scrollTop", .get = getScrollTop, .set = setScrollTop },
        .{ .name = "scrollLeft", .get = getScrollLeft, .set = setScrollLeft },
        .{ .name = "scrollWidth", .get = getScrollWidth },
        .{ .name = "scrollHeight", .get = getScrollHeight },
        .{ .name = "shadowRoot", .get = getShadowRoot },
        .{ .name = "slot", .get = getSlotAttr, .set = setSlotAttr },
        .{ .name = "assignedSlot", .get = getAssignedSlot },
    }, .methods = &parent_methods ++ [_]Method{
        .{ .name = "attachShadow", .len = 1, .f = attachShadow },
        .{ .name = "scroll", .f = elementScrollTo },
        .{ .name = "scrollTo", .f = elementScrollTo },
        .{ .name = "scrollBy", .f = elementScrollBy },
        .{ .name = "getBoundingClientRect", .f = getBoundingClientRect },
        .{ .name = "getClientRects", .f = getClientRects },
        .{ .name = "scrollIntoView", .f = scrollIntoView },
        .{ .name = "getAttribute", .len = 1, .f = getAttribute },
        .{ .name = "__popoverOpen", .len = 1, .f = popoverOpen },
        .{ .name = "setAttribute", .len = 2, .f = setAttribute },
        .{ .name = "removeAttribute", .len = 1, .f = removeAttribute },
        .{ .name = "hasAttribute", .len = 1, .f = hasAttribute },
        .{ .name = "getAttributeNS", .len = 2, .f = getAttributeNS },
        .{ .name = "setAttributeNS", .len = 3, .f = setAttributeNS },
        .{ .name = "removeAttributeNS", .len = 2, .f = removeAttributeNS },
        .{ .name = "hasAttributeNS", .len = 2, .f = hasAttributeNS },
        .{ .name = "hasAttributes", .f = hasAttributes },
        .{ .name = "toggleAttribute", .len = 1, .f = toggleAttribute },
        .{ .name = "getAttributeNames", .f = getAttributeNames },
        .{ .name = "matches", .len = 1, .f = matchesSelector },
        .{ .name = "closest", .len = 1, .f = closest },
        .{ .name = "remove", .f = removeSelf },
        .{ .name = "before", .f = insertBeforeSelf },
        .{ .name = "after", .f = insertAfterSelf },
        .{ .name = "replaceWith", .f = replaceWith },
        .{ .name = "insertAdjacentHTML", .len = 2, .f = insertAdjacentHTML },
        .{ .name = "getHTML", .f = getHTMLNative },
        .{ .name = "setHTMLUnsafe", .len = 1, .f = setHTMLUnsafeNative },
        .{ .name = "insertAdjacentElement", .len = 2, .f = insertAdjacentElement },
        .{ .name = "insertAdjacentText", .len = 2, .f = insertAdjacentText },
    } },
    .{ .name = "HTMLElement", .parent = "Element", .attrs = &.{
        .{ .name = "innerText", .get = getTextContent, .set = setTextContent },
        .{ .name = "outerText", .get = getTextContent, .set = setTextContent },
        .{ .name = "hidden", .get = getHidden, .set = setHidden },
        .{ .name = "title", .get = getTitleAttr, .set = setTitleAttr },
        .{ .name = "lang", .get = getLang, .set = setLang },
        .{ .name = "dir", .get = getDir, .set = setDir },
        .{ .name = "tabIndex", .get = getTabIndex, .set = setTabIndex },
        .{ .name = "htmlFor", .get = getHtmlFor, .set = setHtmlFor },
        .{ .name = "data", .get = getDataAttr, .set = setDataAttr },
        .{ .name = "src", .get = getSrcAttr, .set = setSrcAttr },
        .{ .name = "alt", .get = getAltAttr, .set = setAltAttr },
        .{ .name = "offsetWidth", .get = getClientWidth },
        .{ .name = "offsetHeight", .get = getClientHeight },
        .{ .name = "offsetTop", .get = getOffsetTop },
        .{ .name = "offsetLeft", .get = getOffsetLeft },
        .{ .name = "offsetParent", .get = getParentElement },
        .{ .name = "contentDocument", .get = getContentDocument },
        .{ .name = "contentWindow", .get = getContentWindow },
    }, .methods = &.{
        .{ .name = "getSVGDocument", .f = getContentDocument },
        .{ .name = "click", .f = clickNative },
        .{ .name = "focus", .f = focusNative },
        .{ .name = "blur", .f = blurNative },
    } },
    .{ .name = "HTMLInputElement", .parent = "HTMLElement", .attrs = &.{
        .{ .name = "value", .get = getValueAttr, .set = setValueAttr },
        .{ .name = "checked", .get = getChecked, .set = setChecked },
        .{ .name = "disabled", .get = getDisabled, .set = setDisabled },
        .{ .name = "type", .get = getTypeAttr, .set = setTypeAttr },
        .{ .name = "name", .get = getNameAttr, .set = setNameAttr },
        .{ .name = "placeholder", .get = getPlaceholder, .set = setPlaceholder },
        .{ .name = "form", .get = getOwnerForm },
        .{ .name = "selectedIndex", .get = getSelectedIndex, .set = setSelectedIndex },
        .{ .name = "options", .get = getOptions },
        .{ .name = "defaultValue", .get = getValueAttrRaw, .set = setValueAttrRaw },
        .{ .name = "defaultChecked", .get = getDefaultChecked, .set = setDefaultChecked },
        .{ .name = "maxLength", .get = getMaxLength, .set = setMaxLength },
        .{ .name = "selectionStart", .get = getSelectionStart, .set = setSelectionStart },
        .{ .name = "selectionEnd", .get = getSelectionEnd, .set = setSelectionEnd },
        .{ .name = "selectionDirection", .get = getSelectionDirection },
    }, .methods = &.{
        .{ .name = "add", .len = 1, .f = selectAdd },
        .{ .name = "remove", .f = selectRemove },
        .{ .name = "select", .f = selectText },
        .{ .name = "setSelectionRange", .len = 2, .f = setSelectionRange },
        .{ .name = "checkValidity", .f = trueNative },
        .{ .name = "reportValidity", .f = trueNative },
    } },
    .{ .name = "HTMLTableElement", .parent = "HTMLElement", .attrs = &.{
        .{ .name = "caption", .get = tableCaption, .set = tableSetCaption },
        .{ .name = "tHead", .get = tableTHead, .set = tableSetTHead },
        .{ .name = "tFoot", .get = tableTFoot, .set = tableSetTFoot },
        .{ .name = "tBodies", .get = tableTBodies },
        .{ .name = "rows", .get = tableRows },
    }, .methods = &.{
        .{ .name = "createCaption", .f = tableCreateCaption },
        .{ .name = "deleteCaption", .f = tableDeleteCaption },
        .{ .name = "createTHead", .f = tableCreateTHead },
        .{ .name = "deleteTHead", .f = tableDeleteTHead },
        .{ .name = "createTFoot", .f = tableCreateTFoot },
        .{ .name = "deleteTFoot", .f = tableDeleteTFoot },
        .{ .name = "createTBody", .f = tableCreateTBody },
        .{ .name = "insertRow", .f = tableInsertRow },
        .{ .name = "deleteRow", .len = 1, .f = tableDeleteRow },
    } },
    .{ .name = "HTMLTableSectionElement", .parent = "HTMLElement", .attrs = &.{
        .{ .name = "rows", .get = sectionRows },
    }, .methods = &.{
        .{ .name = "insertRow", .f = sectionInsertRow },
        .{ .name = "deleteRow", .len = 1, .f = sectionDeleteRow },
    } },
    .{ .name = "HTMLTableRowElement", .parent = "HTMLElement", .attrs = &.{
        .{ .name = "rowIndex", .get = rowIndex },
        .{ .name = "sectionRowIndex", .get = sectionRowIndex },
        .{ .name = "cells", .get = rowCells },
    }, .methods = &.{
        .{ .name = "insertCell", .f = rowInsertCell },
        .{ .name = "deleteCell", .len = 1, .f = rowDeleteCell },
    } },
    .{ .name = "HTMLTableCellElement", .parent = "HTMLElement", .attrs = &.{
        .{ .name = "cellIndex", .get = cellIndex },
    } },
    .{ .name = "SVGElement", .parent = "Element", .attrs = &.{
        .{ .name = "ownerSVGElement", .get = svgOwner },
    } },
    .{ .name = "SVGRectElement", .parent = "SVGElement", .attrs = &.{
        .{ .name = "x", .get = svgLengthX },
        .{ .name = "y", .get = svgLengthY },
        .{ .name = "width", .get = svgLengthWidth },
        .{ .name = "height", .get = svgLengthHeight },
    } },
    .{ .name = "SVGTextContentElement", .parent = "SVGElement", .methods = &.{
        .{ .name = "getNumberOfChars", .f = svgNumberOfChars },
        .{ .name = "getComputedTextLength", .f = svgComputedTextLength },
    } },
    .{ .name = "HTMLSlotElement", .parent = "HTMLElement", .attrs = &.{
        .{ .name = "name", .get = getNameAttr, .set = setNameAttr },
    }, .methods = &.{
        .{ .name = "assignedNodes", .f = slotAssignedNodes },
        .{ .name = "assignedElements", .f = slotAssignedElements },
    } },
    .{ .name = "HTMLTemplateElement", .parent = "HTMLElement", .attrs = &.{
        .{ .name = "content", .get = templateContent },
    } },
    .{ .name = "HTMLMetaElement", .parent = "HTMLElement", .attrs = &.{
        .{ .name = "httpEquiv", .get = getHttpEquiv, .set = setHttpEquiv },
        .{ .name = "content", .get = getContentAttr, .set = setContentAttr },
        .{ .name = "media", .get = getMediaAttr, .set = setMediaAttr },
    } },
    .{ .name = "HTMLLinkElement", .parent = "HTMLElement", .attrs = &.{
        .{ .name = "href", .get = getHrefAttrResolved, .set = setHrefAttrRaw },
        .{ .name = "rel", .get = getRelAttr, .set = setRelAttr },
        .{ .name = "type", .get = getTypeAttrRaw, .set = setTypeAttr },
        .{ .name = "media", .get = getMediaAttr, .set = setMediaAttr },
        .{ .name = "as", .get = getAsAttr, .set = setAsAttr },
        .{ .name = "crossOrigin", .get = getCrossOriginAttr, .set = setCrossOriginAttr },
        .{ .name = "integrity", .get = getIntegrityAttr, .set = setIntegrityAttr },
        .{ .name = "disabled", .get = getDisabled, .set = setDisabled },
    } },
    .{ .name = "HTMLScriptElement", .parent = "HTMLElement", .attrs = &.{
        .{ .name = "src", .get = getSrcAttr, .set = setSrcAttr },
        .{ .name = "type", .get = getTypeAttrRaw, .set = setTypeAttr },
        .{ .name = "async", .get = getAsyncAttr, .set = setAsyncAttr },
        .{ .name = "defer", .get = getDeferAttr, .set = setDeferAttr },
        .{ .name = "noModule", .get = getNoModuleAttr, .set = setNoModuleAttr },
        .{ .name = "text", .get = getTextContent, .set = setTextContent },
        .{ .name = "crossOrigin", .get = getCrossOriginAttr, .set = setCrossOriginAttr },
        .{ .name = "integrity", .get = getIntegrityAttr, .set = setIntegrityAttr },
    } },
    // A canvas this engine does not draw (2026-12-19): no rendering
    // context (`getContext` answers null, as HTML §4.12.5.1 allows for a
    // type not supported), its size as its attributes say, and
    // `toDataURL` "data:," — the spec's answer for a bitmap with nothing
    // in it, said plainly rather than a picture that was never drawn.
    .{ .name = "HTMLCanvasElement", .parent = "HTMLElement", .attrs = &.{
        .{ .name = "width", .get = canvasWidth, .set = setWidthAttr },
        .{ .name = "height", .get = canvasHeight, .set = setHeightAttr },
    }, .methods = &.{
        .{ .name = "getContext", .len = 1, .f = getNull },
        .{ .name = "toDataURL", .len = 0, .f = canvasToDataURL },
        .{ .name = "transferControlToOffscreen", .len = 0, .f = getNull },
    } },
    .{ .name = "HTMLImageElement", .parent = "HTMLElement", .attrs = &.{
        .{ .name = "width", .get = imageWidth, .set = setWidthAttr },
        .{ .name = "height", .get = imageHeight, .set = setHeightAttr },
        .{ .name = "naturalWidth", .get = naturalWidth },
        .{ .name = "naturalHeight", .get = naturalHeight },
        .{ .name = "complete", .get = imageComplete },
    } },
    // Media elements: the interfaces, whose members the prelude gives
    // (this engine plays no media, and says so as a browser that cannot
    // play a type does).
    .{ .name = "HTMLMediaElement", .parent = "HTMLElement" },
    .{ .name = "HTMLVideoElement", .parent = "HTMLMediaElement" },
    .{ .name = "HTMLAudioElement", .parent = "HTMLMediaElement" },
    .{ .name = "HTMLOptionElement", .parent = "HTMLElement", .attrs = &.{
        .{ .name = "defaultSelected", .get = getSelectedAttr, .set = setSelectedAttr },
        .{ .name = "selected", .get = getSelectedAttr, .set = setSelectedAttr },
        .{ .name = "value", .get = optionValueAttr, .set = setValueAttr },
        .{ .name = "text", .get = getTextContent, .set = setTextContent },
        .{ .name = "index", .get = optionIndex },
        .{ .name = "disabled", .get = getDisabled, .set = setDisabled },
    } },
    .{ .name = "HTMLFormElement", .parent = "HTMLElement", .attrs = &.{
        .{ .name = "action", .get = getActionAttr, .set = setActionAttr },
        .{ .name = "method", .get = getMethodAttr, .set = setMethodAttr },
        .{ .name = "name", .get = getNameAttr, .set = setNameAttr },
        .{ .name = "elements", .get = getFormElements },
        .{ .name = "length", .get = getFormLength },
    }, .methods = &.{
        .{ .name = "submit", .f = formSubmit },
        .{ .name = "requestSubmit", .f = formRequestSubmit },
        .{ .name = "reset", .f = formReset },
    } },
    .{ .name = "HTMLAnchorElement", .parent = "HTMLElement", .attrs = &.{
        .{ .name = "href", .get = getHref, .set = setHref },
    } },
    .{ .name = "CSSStyleDeclaration", .attrs = styleAttrs() ++ [_]Attr{
        .{ .name = "cssText", .get = styleCssText, .set = styleSetCssText },
        .{ .name = "length", .get = styleLength },
        .{ .name = "parentRule", .get = getNull },
    }, .methods = &.{
        .{ .name = "getPropertyValue", .len = 1, .f = styleGetPropertyValue },
        .{ .name = "getPropertyPriority", .len = 1, .f = styleGetPropertyPriority },
        .{ .name = "setProperty", .len = 2, .f = styleSetProperty },
        .{ .name = "removeProperty", .len = 1, .f = styleRemoveProperty },
        .{ .name = "item", .len = 1, .f = styleItem },
    } },
    .{ .name = "DOMTokenList", .attrs = &.{
        .{ .name = "length", .get = tokensLength },
        .{ .name = "value", .get = tokensValue, .set = tokensSetValue },
    }, .methods = &.{
        .{ .name = "item", .len = 1, .f = tokensItem },
        .{ .name = "contains", .len = 1, .f = tokensContains },
        .{ .name = "add", .f = tokensAdd },
        .{ .name = "remove", .f = tokensRemove },
        .{ .name = "toggle", .len = 1, .f = tokensToggle },
        .{ .name = "replace", .len = 2, .f = tokensReplace },
        .{ .name = "toString", .f = tokensValue },
    } },
    .{ .name = "Event", .constructible = true, .consts = &.{
        .{ .name = "NONE", .value = 0 },
        .{ .name = "CAPTURING_PHASE", .value = 1 },
        .{ .name = "AT_TARGET", .value = 2 },
        .{ .name = "BUBBLING_PHASE", .value = 3 },
    }, .attrs = &.{
        .{ .name = "bubbles", .get = eventBubbles },
        .{ .name = "cancelable", .get = eventCancelable },
        .{ .name = "defaultPrevented", .get = eventDefaultPrevented },
        .{ .name = "isTrusted", .get = eventIsTrusted },
        .{ .name = "composed", .get = eventComposed },
        .{ .name = "cancelBubble", .get = eventCancelBubble, .set = eventSetCancelBubble },
        .{ .name = "returnValue", .get = eventReturnValue, .set = eventSetReturnValue },
        .{ .name = "srcElement", .get = eventSrcElement },
    }, .methods = &.{
        .{ .name = "preventDefault", .f = eventPreventDefault },
        .{ .name = "stopPropagation", .f = eventStopPropagation },
        .{ .name = "stopImmediatePropagation", .f = eventStopImmediate },
        .{ .name = "composedPath", .f = eventComposedPath },
    } },
    .{ .name = "CustomEvent", .parent = "Event", .constructible = true },
    .{ .name = "CSSStyleSheet", .constructible = true, .attrs = &.{
        .{ .name = "href", .get = sheetHref },
        .{ .name = "ownerNode", .get = sheetOwnerNode },
        .{ .name = "type", .get = sheetType },
        .{ .name = "media", .get = sheetMedia },
        .{ .name = "title", .get = sheetTitle },
        .{ .name = "disabled", .get = sheetDisabled, .set = sheetSetDisabled },
        .{ .name = "cssRules", .get = sheetRules },
        .{ .name = "rules", .get = sheetRules },
    }, .methods = &.{
        .{ .name = "insertRule", .len = 1, .f = sheetInsertRule },
        .{ .name = "deleteRule", .len = 1, .f = sheetDeleteRule },
        .{ .name = "replace", .len = 1, .f = sheetReplace },
        .{ .name = "replaceSync", .len = 1, .f = sheetReplaceSync },
    } },
    .{ .name = "MutationObserver", .constructible = true, .methods = &.{
        .{ .name = "observe", .len = 1, .f = moObserve },
        .{ .name = "disconnect", .f = moDisconnect },
        .{ .name = "takeRecords", .f = moTakeRecords },
    } },
    .{ .name = "Storage", .attrs = &.{
        .{ .name = "length", .get = storageLength },
    }, .methods = &.{
        .{ .name = "getItem", .len = 1, .f = storageGetItem },
        .{ .name = "setItem", .len = 2, .f = storageSetItem },
        .{ .name = "removeItem", .len = 1, .f = storageRemoveItem },
        .{ .name = "clear", .f = storageClear },
        .{ .name = "key", .len = 1, .f = storageKey },
    } },
    .{ .name = "XMLHttpRequest", .parent = "EventTarget", .constructible = true, .consts = &.{
        .{ .name = "UNSENT", .value = 0 },
        .{ .name = "OPENED", .value = 1 },
        .{ .name = "HEADERS_RECEIVED", .value = 2 },
        .{ .name = "LOADING", .value = 3 },
        .{ .name = "DONE", .value = 4 },
    }, .methods = &.{
        .{ .name = "open", .len = 2, .f = xhrOpen },
        .{ .name = "setRequestHeader", .len = 2, .f = noopNative },
        .{ .name = "overrideMimeType", .len = 1, .f = noopNative },
        .{ .name = "send", .f = xhrSend },
        .{ .name = "abort", .f = xhrAbort },
        .{ .name = "getResponseHeader", .len = 1, .f = xhrGetResponseHeader },
        .{ .name = "getAllResponseHeaders", .f = xhrGetAllResponseHeaders },
    } },
    .{ .name = "UIEvent", .parent = "Event", .constructible = true },
    .{ .name = "MouseEvent", .parent = "UIEvent", .constructible = true },
    .{ .name = "KeyboardEvent", .parent = "UIEvent", .constructible = true, .methods = &.{
        .{ .name = "getModifierState", .len = 1, .f = keyGetModifierState },
    } },
    .{ .name = "InputEvent", .parent = "UIEvent", .constructible = true },
    .{ .name = "FocusEvent", .parent = "UIEvent", .constructible = true },
};

/// The CSS properties `style` and `getComputedStyle` name as camelCase
/// members (`backgroundColor`); any other is reached by `getPropertyValue`.
const css_properties = [_][]const u8{
    "display",             "position",          "float",            "clear",                 "visibility",
    "opacity",             "z-index",           "box-sizing",       "overflow",              "overflow-x",
    "overflow-y",          "width",             "height",           "min-width",             "min-height",
    "max-width",           "max-height",        "top",              "right",                 "bottom",
    "left",                "margin",            "margin-top",       "margin-right",          "margin-bottom",
    "margin-left",         "padding",           "padding-top",      "padding-right",         "padding-bottom",
    "padding-left",        "border",            "border-width",     "border-style",          "border-color",
    "border-top",          "border-right",      "border-bottom",    "border-left",           "border-radius",
    "color",               "background",        "background-color", "background-image",      "background-position",
    "background-size",     "background-repeat", "font",             "font-size",             "font-weight",
    "font-style",          "font-family",       "line-height",      "text-align",            "text-decoration",
    "text-transform",      "text-indent",       "white-space",      "vertical-align",        "letter-spacing",
    "word-spacing",        "list-style",        "list-style-type",  "cursor",                "pointer-events",
    "transform",           "translate",         "transition",       "animation",             "flex",
    "flex-direction",      "flex-wrap",         "flex-grow",        "flex-shrink",           "flex-basis",
    "justify-content",     "align-items",       "align-self",       "align-content",         "gap",
    "row-gap",             "column-gap",        "order",            "grid-template-columns", "grid-template-rows",
    "grid-template-areas", "grid-area",         "grid-column",      "grid-row",              "outline",
    "box-shadow",          "text-shadow",       "content",          "fill",                  "stroke",
};

/// `background-color` → `backgroundColor`; `float` is `cssFloat` too.
fn camelCase(comptime kebab: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(20000);
        var out: [kebab.len]u8 = undefined;
        var n: usize = 0;
        var up = false;
        for (kebab) |c| {
            if (c == '-') {
                up = true;
                continue;
            }
            out[n] = if (up) std.ascii.toUpper(c) else c;
            up = false;
            n += 1;
        }
        const final = out[0..n].*;
        return &final;
    }
}

fn styleAttrs() []const Attr {
    comptime {
        @setEvalBranchQuota(20000);
        var attrs: [css_properties.len + 1]Attr = undefined;
        for (css_properties, 0..) |name, i| {
            const gen = struct {
                fn get(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
                    return stylePropertyGet(vm, this, name);
                }
                fn set(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
                    return stylePropertySet(vm, this, name, arg(args, 0), false);
                }
            };
            attrs[i] = .{ .name = camelCase(name), .get = gen.get, .set = gen.set };
        }
        attrs[css_properties.len] = .{ .name = "cssFloat", .get = struct {
            fn get(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
                return stylePropertyGet(vm, this, "float");
            }
        }.get, .set = struct {
            fn set(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
                return stylePropertySet(vm, this, "float", arg(args, 0), false);
            }
        }.set };
        const final = attrs;
        return &final;
    }
}

fn ifaceIndex(comptime name: []const u8) comptime_int {
    comptime {
        @setEvalBranchQuota(100_000);
        for (interfaces, 0..) |i, k| if (std.mem.eql(u8, i.name, name)) return k;
        @compileError("no interface " ++ name);
    }
}

const I = struct {
    const event_target = ifaceIndex("EventTarget");
    const node = ifaceIndex("Node");
    const document = ifaceIndex("Document");
    const fragment = ifaceIndex("DocumentFragment");
    const doctype = ifaceIndex("DocumentType");
    const text = ifaceIndex("Text");
    const comment = ifaceIndex("Comment");
    const cdata = ifaceIndex("CDATASection");
    const pi = ifaceIndex("ProcessingInstruction");
    const element = ifaceIndex("Element");
    const html_element = ifaceIndex("HTMLElement");
    const input = ifaceIndex("HTMLInputElement");
    const anchor = ifaceIndex("HTMLAnchorElement");
    const form = ifaceIndex("HTMLFormElement");
    const table = ifaceIndex("HTMLTableElement");
    const table_section = ifaceIndex("HTMLTableSectionElement");
    const table_row = ifaceIndex("HTMLTableRowElement");
    const table_cell = ifaceIndex("HTMLTableCellElement");
    const option = ifaceIndex("HTMLOptionElement");
    const image = ifaceIndex("HTMLImageElement");
    const script_el = ifaceIndex("HTMLScriptElement");
    const link = ifaceIndex("HTMLLinkElement");
    const template = ifaceIndex("HTMLTemplateElement");
    const meta = ifaceIndex("HTMLMetaElement");
    const svg_element = ifaceIndex("SVGElement");
    const svg_rect = ifaceIndex("SVGRectElement");
    const svg_text = ifaceIndex("SVGTextContentElement");
    const tokens = ifaceIndex("DOMTokenList");
    const style = ifaceIndex("CSSStyleDeclaration");
    const event = ifaceIndex("Event");
    const custom_event = ifaceIndex("CustomEvent");
    const xhr = ifaceIndex("XMLHttpRequest");
    const storage = ifaceIndex("Storage");
    const sheet = ifaceIndex("CSSStyleSheet");
    const shadow_root = ifaceIndex("ShadowRoot");
    const slot = ifaceIndex("HTMLSlotElement");
    const mutation_observer = ifaceIndex("MutationObserver");
    const node_iterator = ifaceIndex("NodeIterator");
    const tree_walker = ifaceIndex("TreeWalker");
    const range = ifaceIndex("Range");
    const keyboard_event = ifaceIndex("KeyboardEvent");
    const input_event = ifaceIndex("InputEvent");
    const mouse_event = ifaceIndex("MouseEvent");
    const focus_event = ifaceIndex("FocusEvent");
};

const Timer = struct {
    id: u32,
    when: f64,
    /// Repeats every this many ms; null for a one-shot.
    interval: ?f64,
    func: Value,
    args: [4]Value,
    argc: u8,
    /// An animation frame: the callback takes the time.
    raf: bool,
    /// HTML §8.6's timer nesting level: a timeout set from a timer's
    /// callback nests one deeper, and past five levels waits at least
    /// 4 ms.
    nesting: u8 = 0,
};

pub const ReadyState = enum { loading, interactive, complete };

/// Where the page's own document's load is (`Page.runLoadTask`).
pub const LoadStage = enum { scripts, dom_content_loaded, load, done };

const HistoryEntry = struct { url: []u8, state: Value };
const Observation = struct {
    observer: Value,
    doc: u32,
    target: NodeId,
    child_list: bool,
    attributes: bool,
    character_data: bool,
    subtree: bool,
    attribute_old_value: bool = false,
    character_data_old_value: bool = false,
    /// `attributeFilter`: the names (the page's copies), or null for all.
    filter: ?[][]u8 = null,

    fn free(ob: *Observation, a: std.mem.Allocator) void {
        if (ob.filter) |f| {
            for (f) |n| a.free(n);
            a.free(f);
        }
        ob.filter = null;
    }
};
const PendingRecord = struct { observer: Value, record: Value };
const MutationKind = enum { child_list, attributes, character_data };

/// A document the page holds: its own (index 0), an iframe's or an
/// `<object>`'s (fetched and parsed on first `contentDocument`), or one a
/// script made through `document.implementation`. `doc` on the page is
/// the current one: every native switches to its `this` node's.
/// A realm's DOM interface objects: one table per frame document.
const Ifaces = struct { protos: [interfaces.len]*Object = undefined, ctors: [interfaces.len]*Object = undefined };
/// The element a frame document hangs from, in which document.
const FrameOwner = struct { doc: u32, id: NodeId };

/// What a host knows of a picture element (`Host.picture_state`): nothing
/// yet (not near the view, never asked), on its way, decoded, or given up.
pub const PictureState = enum { unknown, pending, loaded, failed };

/// An element of one of the page's documents, for an event the host owes
/// it (`ok`: a picture's `load`, else its `error`).
const DocNode = struct { doc: u32, id: NodeId, ok: bool = true };

/// Remove (`doc`, `id`) from `list`: true when it was there.
fn takeDocNode(list: *std.ArrayList(DocNode), doc: u32, id: NodeId) bool {
    for (list.items, 0..) |e, i| if (e.doc == doc and e.id == id) {
        _ = list.swapRemove(i);
        return true;
    };
    return false;
}

const DocEntry = struct {
    doc: *dom.Document,
    /// The arena the document lives in (null: the page's, not ours).
    arena: ?*std.heap.ArenaAllocator,
    is_html: bool,
    /// The element that holds it (an iframe, an object), if any.
    owner: ?struct { doc: u32, id: NodeId },
    /// Its `defaultView`, made on first use (a plain object standing in
    /// for a window when the document has no realm of its own).
    view: Value,
    url: []const u8,
    /// `document.referrer` (empty: none), by the referrer policy.
    referrer: []const u8 = "",
    /// A frame's origin, serialized ("null": opaque; empty: the page's
    /// own document, whose origin is its `url`'s), its window's name,
    /// the slot the host knows its requests by (`Page.requestDoc`) and
    /// the one it holds (freed when it goes), its sandbox.
    origin: []const u8 = "",
    name: []const u8 = "",
    slot: u4 = 0,
    own_slot: u4 = 0,
    sandbox: Sandbox = .{},
    ready: ReadyState = .loading,
    /// Its window's `location`, the realm's cross-origin window maker
    /// and message helpers (taken from its prelude), its own history.
    loc: Value = Value.undefined_,
    xo_make: Value = Value.undefined_,
    dom_exc: Value = Value.undefined_,
    msg_clone: Value = Value.undefined_,
    msg_deliver: Value = Value.undefined_,
    hist_len: u32 = 1,
    hist_state: Value = Value.null_,
    /// A frame whose element left the document: torn down
    /// (`tearDownFrame`); its entry stays, its realm is let go.
    gone: bool = false,
    /// A frame's document runs its scripts in a realm of its own, with
    /// its own interface objects; null for the page's document (whose
    /// table is the page's) and for documents made by scripts (a
    /// DOMParser's), which use their maker's.
    realm: ?*js.vm.Realm = null,
    ifaces: ?*Ifaces = null,
    /// An XHTML frame that was not well-formed, or whose root is not in
    /// the XHTML namespace: its scripts do not run (Acid3's test 80).
    scripts_off: bool = false,
    /// A frame's document changed since its host last laid it out
    /// (`takeFrameChanged`): set by every change `touchAt` sees in it.
    changed: bool = true,
    /// Its viewport as its host laid it out was said (`setFrameViewport`;
    /// the first saying is no resize), a `resize` and a `scroll` owed,
    /// and its scroll position (CSS pixels).
    viewport_said: bool = false,
    view_w: u32 = 300,
    view_h: u32 = 150,
    resize_owed: bool = false,
    scroll_owed: bool = false,
    laid_owed: bool = false,
    laid_said: bool = false,
    scroll_x: f64 = 0,
    scroll_y: f64 = 0,
    /// `document.open()`'s state: what `write` gathers until `close`.
    open: bool = false,
    write_buf: std.ArrayList(u8) = .empty,
    /// A document a script made and dropped: its arena went back
    /// (`Page.releaseDocuments`); `doc` is the page's empty stand-in and
    /// nothing names this entry any more.
    released: bool = false,
};

const ImportEntry = struct { key: []const u8, value: []const u8 };

/// What a `class` or `id` change can match differently: the tokens one
/// value has and the other lacks (null for any other attribute).
fn tokenKeys(old: []const u8, new: []const u8, name: []const u8) ?invalidate.KeyBloom {
    const kind: u8 = if (std.ascii.eqlIgnoreCase(name, "class")) '.' else if (std.ascii.eqlIgnoreCase(name, "id")) '#' else return null;
    var b: invalidate.KeyBloom = .{ 0, 0, 0, 0 };
    invalidate.tokenChange(&b, kind, old, new);
    return b;
}

/// Change records kept between a host's restyles (`Page.invals`): a
/// task that changes more than this restyles everything.
pub const max_invals = 512;

pub const Page = struct {
    vm: *Vm,
    /// The current document (see `DocEntry`).
    doc: *dom.Document,
    docs: std.ArrayList(DocEntry) = .empty,
    cur: u32 = 0,
    /// Bookkeeping memory (the wrapper table, timers).
    a: std.mem.Allocator,
    host: Host,
    url: []const u8 = "about:blank",
    viewport_w: u32 = 800,
    viewport_h: u32 = 600,
    scroll_x: f64 = 0,
    scroll_y: f64 = 0,
    /// The viewport moved since the scroll events last went (CSSOM View
    /// §13.3 "run the scroll steps": one `scroll` a rendering
    /// opportunity, however many steps the wheel took), and the
    /// elements of the page's document whose own offset moved.
    scroll_owed: bool = false,
    /// The viewport's size changed since the page last heard it (HTML's
    /// "run the resize steps": one `resize` at the window a rendering
    /// opportunity, before the scroll steps).
    resize_owed: bool = false,
    /// The host has said the viewport's size (the first saying is not a
    /// resize: the document never had another).
    viewport_said: bool = false,
    scrolled_elements: std.ArrayList(NodeId) = .empty,
    /// When `scrollend` is due (page time): this long after the last
    /// `scroll`, the gesture is taken to be over; and at whom.
    scrollend_at: ?f64 = null,
    scrollend_doc: bool = false,
    scrollend_elements: std.ArrayList(NodeId) = .empty,
    /// Node wrappers by (document, node).
    wrappers: std.AutoHashMapUnmanaged(u64, *Object) = .empty,
    /// The wrappers `trace` did not root (their nodes out of a live
    /// tree), for the ephemeron pass that keeps a detached tree's
    /// wrappers together (`detachedEphemerons`); rebuilt per collection.
    gc_detached: std.ArrayList(u64) = .empty,
    /// In a census, the wrappers the table roots, marked after the rest.
    census_rooted: std.ArrayList(*Object) = .empty,
    /// Wrappers the collector took out of the table since it was last
    /// rehashed: a removal leaves a tombstone each later lookup steps
    /// over, and with bare wrappers collected the table churns (`wrap`
    /// rehashes it; dom-build ran 13% slower without, 2026-12-19).
    wrappers_gone: usize = 0,
    /// The page's own document (the one `reclaim` sweeps), whatever
    /// `doc` currently is.
    main_doc: *dom.Document = undefined,
    /// Slots the last `reclaim` freed, for the host's line.
    reclaimed: usize = 0,
    /// The bitmap of a reclaim in progress (`markRoot` sets bits in it).
    reclaim_bits: ?[]u8 = null,
    /// The document the reclaim in progress sweeps (`markRoot`'s).
    reclaim_doc: ?*dom.Document = null,
    /// Made documents given back whole (`releaseDocuments`).
    released_docs: usize = 0,
    made_since: u32 = 0,
    /// The page's own document's interface prototypes and constructors
    /// (`protosOf` picks the current document's table).
    protos: [interfaces.len]*Object = undefined,
    ctors: [interfaces.len]*Object = undefined,
    sym_listeners: *Symbol = undefined,
    sym_slot: *Symbol = undefined,
    sym_style: *Symbol = undefined,
    /// A text control's selection (`setSelectionRange`), on its wrapper.
    sym_selection: *Symbol = undefined,
    document_obj: *Object = undefined,
    location_obj: *Object = undefined,
    dom_exception_proto: Value = Value.undefined_,
    timers: std.ArrayList(Timer) = .empty,
    next_timer: u32 = 1,
    /// The nesting level of the timer whose callback is running (0 when
    /// none is).
    timer_nesting: u8 = 0,
    /// Timer callbacks the interrupt stopped (`Vm.poll`), by function,
    /// and how many times: at `offender_limit` its timers are cancelled
    /// and it is not scheduled again.
    offenders: [8]Offender = undefined,
    n_offenders: u8 = 0,
    /// Every script's text, kept: the engine holds slices of it.
    url_owned: bool = false,
    /// The DOM changed since the embedder last asked.
    dirty: bool = false,
    /// What the scripts are running as now, and the first change since
    /// the embedder last asked with how many followed (`Change`); `taken`
    /// is the account the last `takeDirty` that answered true took.
    task: Task = .none,
    change: Change = .{},
    changes: u32 = 0,
    taken: Change = .{},
    taken_changes: u32 = 0,
    /// Some change since the last take paints where no box or style
    /// says so (`paintsUnseen`): the host's damage paint cannot see it.
    unseen: bool = false,
    taken_unseen: bool = false,
    /// The subtrees changes put ids, classes, attributes or tags into
    /// since the host last took them (`takeKeyRoots`): its sheet cache
    /// reads only these for keys a dropped rule waits for. More than fit
    /// make `key_roots_all`.
    key_roots: [256]NodeId = undefined,
    n_key_roots: u16 = 0,
    key_roots_all: bool = false,
    /// Every change since the host last took them, as records its
    /// restyle reads (`web.invalidate`); more than fit make
    /// `invals_all` (restyle everything). `takeDirty` moves them to
    /// `taken_invals`.
    invals: [max_invals]invalidate.Change = undefined,
    n_invals: u16 = 0,
    invals_all: bool = false,
    taken_invals: [max_invals]invalidate.Change = undefined,
    n_taken_invals: u16 = 0,
    taken_invals_all: bool = false,
    /// What the next `touchAt` records beyond its kind and node: the
    /// node inserted or removed (the element that had the focus), and
    /// the class or id tokens an attribute change added or took away.
    pend_child: NodeId = 0,
    pend_next: ?NodeId = null,
    pend_keys: ?invalidate.KeyBloom = null,
    /// A stylesheet changed too (a `<style>`'s text, a `<link>`, a rule
    /// inserted): the embedder must read the sheets again, which costs
    /// a parse it should not pay for every other mutation.
    sheets_dirty: bool = false,
    /// A synchronous XMLHttpRequest was said in the log (once a page).
    sync_xhr_said: bool = false,
    /// How the next cross-origin window handed out was reached ("top",
    /// "parent", …: a static string), and the last refused read of one,
    /// said with an uncaught SecurityError (`xoDenied`).
    xo_how: []const u8 = "",
    xo_detail: [480]u8 = undefined,
    xo_detail_len: usize = 0,
    /// A script's request started without waiting, by id: the document
    /// whose realm started it (`__netStart` ran there), so its answer is
    /// delivered to that realm's `fetch` and nobody else's.
    net_realms: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    ready_state: ReadyState = .loading,
    /// The page's own document's load after its parser-blocking scripts
    /// (`beginScripts`), as tasks the embedder runs one at a time
    /// between its input (`runLoadTask`): the scripts that run when the
    /// document has finished parsing (HTML §13.2.7 "the end": the
    /// `defer` and `async` classic scripts with a `src`, and the module
    /// scripts, in document order), then `DOMContentLoaded`, then
    /// `load`. Until 2026-12-18 they all ran inside one call with the
    /// parse, and a site's twelve seconds of them took no input.
    load_list: std.ArrayList(NodeId) = .empty,
    load_pos: usize = 0,
    load_stage: LoadStage = .done,
    /// The last load task: what it was and what it cost (by `host.clock`),
    /// for the embedder's log.
    last_task_name: []const u8 = "",
    /// `requestIdleCallback`s are waiting (the prelude's list): the
    /// embedder offers them its idle time (`runIdle`).
    idle_wanted: bool = false,
    /// What the embedder's window must know to scroll without the page
    /// (an asynchronous scroll): how many `wheel` or `mousewheel`
    /// listeners were added, how many of them not passive (one may cancel
    /// a scroll, so the window asks first), and how many key listeners
    /// (`keydown`, `keypress`: one may take a Space or an arrow). Counted
    /// as added, never taken back: a removed listener makes the window
    /// ask when it need not, never the other way.
    wheel_listeners: u32 = 0,
    wheel_cancelable: u32 = 0,
    key_listeners: u32 = 0,
    /// When no host clock is set: the time the tests advance by hand.
    fake_now: f64 = 0,
    /// Parsing markup a script handed over (`innerHTML`, a fragment, a
    /// range's `createContextualFragment`) and adopting its nodes, in all
    /// (by `host.ns_clock`).
    parse_ns: u64 = 0,
    scripts_run: u32 = 0,
    script_errors: u32 = 0,
    /// The last classic script's compile and run, by the host's clock
    /// (`runSource`), for `Host.ran`.
    last_compile_ms: u64 = 0,
    last_run_ms: u64 = 0,
    /// A line per compile (a tool's diagnosis of a site's scripts).
    verbose: bool = false,
    /// The parser-inserted script running now: `document.write` puts
    /// its markup right after it, as the parser would have.
    current_script: ?NodeId = null,
    /// Which of the page's documents `current_script` is in.
    current_script_doc: u32 = 0,
    /// The error event of an exception being reported (`reportToWindow`):
    /// the window's `onerror` gets it as five arguments.
    reporting: ?*Object = null,
    /// Live ranges and node iterators: the DOM's mutations move them.
    ranges: std.ArrayList(Value) = .empty,
    iterators: std.ArrayList(Value) = .empty,
    /// Frames (2026-12-19): the host's slots in use (bit per slot), the
    /// cross-origin windows made, window messages on their way, frame
    /// navigations waiting for the loop, how many frames are live and
    /// how many were torn down; the page's own document's referrer and
    /// origin (cached by its URL).
    frame_slots: u16 = 1,
    /// Some frame's document changed since the host last asked
    /// (`takeFramesDirty`; which ones: `DocEntry.changed`), and the
    /// document the user's input goes to now (`inputTo`: a frame the
    /// pointer or the focus is in; 0, the page's own).
    frames_dirty: bool = false,
    input_doc: u32 = 0,
    /// A frame's window owes a `resize` or its document a `scroll`
    /// (`setFrameViewport`, `setFrameScroll`): the next turn fires them.
    frame_steps_owed: bool = false,
    /// Elements of frames' documents the host scrolled
    /// (`frameElementScrolled`), and pictures it decoded or gave up on
    /// (`pictureSettled`): their `scroll`, `load` or `error` at the next
    /// turn, with the frames' steps.
    frame_scrolled: std.ArrayList(DocNode) = .empty,
    pic_events: std.ArrayList(DocNode) = .empty,
    /// The frame document a sweep is reclaiming nodes of (`sweptInFrame`).
    sweep_di: u32 = 0,
    /// While the host's `frame_load` runs for a frame's POST navigation:
    /// the body it posts (null: a GET).
    frame_nav_body: ?[]const u8 = null,
    /// `loading=lazy` frames waiting for their host to see them near the
    /// view (HTML §4.8.5's "will lazy load element steps", for a host
    /// that lays frames out): not loaded, and their documents' `load` not
    /// waiting for them; and those the host released
    /// (`releaseLazyFrame`), loaded at the next turn.
    lazy_frames: std.ArrayList(DocNode) = .empty,
    lazy_released: std.ArrayList(DocNode) = .empty,
    xo: std.ArrayList(XoEntry) = .empty,
    messages: std.ArrayList(Message) = .empty,
    next_msg: u64 = 0,
    frame_navs: std.ArrayList(FrameNav) = .empty,
    live_frames: u32 = 0,
    frames_torn: u32 = 0,
    torn_pending: bool = false,
    referrer: []const u8 = "",
    top_origin: [512]u8 = undefined,
    top_origin_len: usize = 0,
    top_origin_for: [512]u8 = undefined,
    top_origin_for_len: usize = 0,
    /// The import map's `imports`, keys and values as given, read from
    /// the document on the first module load (null until then).
    import_map: ?std.ArrayList(ImportEntry) = null,
    /// Frames and pictures inserted by script: each gets its `load`
    /// event from the next turn of the loop (a task, not a microtask).
    pending_loads: std.ArrayList(PendingLoad) = .empty,
    /// Script elements a script inserted (HTML §4.12.1.1 "prepare the
    /// script element"): a `src` or a module runs from the loop's next
    /// turn, in insertion order, then hears `load` (or `error`).
    pending_scripts: std.ArrayList(struct { doc: u32, id: NodeId }) = .empty,
    /// The session history the page's scripts made: `pushState` entries
    /// and where the page is in them (the host keeps the real history).
    history: std.ArrayList(HistoryEntry) = .empty,
    history_index: usize = 0,
    /// What the last URL change was (see `UrlChange`).
    url_change: UrlChange = .push,
    modules_run: u32 = 0,
    /// MutationObservers: what each watches, and the records queued for
    /// it until the delivery microtask runs.
    observers: std.ArrayList(Observation) = .empty,
    mutation_records: std.ArrayList(PendingRecord) = .empty,
    deliver_fn: Value = Value.undefined_,
    delivery_queued: bool = false,
    /// The setup's clock stamps (ms since `init` began, by `host.clock`):
    /// after the interfaces, the window's natives, the storage proxies
    /// and rule lists, the prelude, and the rest of the window.
    setup_t0: u64 = 0,
    setup_ms: [5]u32 = @splat(0),
    /// Custom elements (HTML §4.13): the page's registry object, its
    /// definitions, the reactions queued and not yet run, the
    /// `whenDefined` promises waiting on a name.
    ce_registry: Value = Value.undefined_,
    ce_defs: std.ArrayList(CeDef) = .empty,
    /// The definitions by name, and how many are customized built-ins
    /// (`ceLookup`: a page that defines 219 elements walked all 219 for
    /// every element it inserted, and a define walked them per element
    /// of the document; 60 ms of a heavy load, 2026-12-18).
    ce_index: std.StringHashMapUnmanaged(u32) = .empty,
    ce_customized: u32 = 0,
    /// `ceDefine`'s candidates for an upgrade, valid at a tree epoch.
    ce_candidates: std.ArrayList(NodeId) = .empty,
    ce_candidates_epoch: u32 = 0,
    ce_candidates_valid: bool = false,
    ce_reactions: std.ArrayList(CeReaction) = .empty,
    ce_waiting: std.ArrayList(CeWait) = .empty,
    ce_defining: bool = false,
    /// `slotchange` (DOM §4.2.2.5): what each slot was last assigned (a
    /// hash of the nodes), and whether a change may have moved any — the
    /// check runs as a microtask, once.
    slot_seen: std.AutoHashMapUnmanaged(NodeId, u64) = .empty,
    slots_queued: bool = false,
    slot_fn: Value = Value.undefined_,
    /// The focused element of the main document (HTML §6.6.4's focused
    /// area; null: the viewport, `activeElement` is the body), and a
    /// text control's value when it took the focus or last committed —
    /// `change` fires when the user commits a different one.
    focused: ?NodeId = null,
    focus_value: std.ArrayList(u8) = .empty,
    /// Messages posted (`postMessage` on a MessagePort or the window):
    /// each a task of the loop's next turn, in order (HTML §9.4's posted
    /// message task source), not a timer.
    posted: std.ArrayList(Value) = .empty,
    /// The intersection and resize observers (`observers.zig`).
    obs: observers.State = .{},
    /// The caught-exception log (`noteCaught`): the distinct (kind,
    /// message, site) triples seen, how many were said, how many not;
    /// `quiet` while the platform evaluates on its own behalf (setup,
    /// describing a value) and nothing it raises is the page's.
    caught_seen: std.AutoHashMapUnmanaged(u64, void) = .empty,
    caught_shown: u32 = 0,
    caught_hidden: u32 = 0,
    quiet: u32 = 0,
    /// Whether the caught-exception log is kept (the host tests that
    /// compare a page's log line for line turn it off).
    log_caught: bool = true,
    /// The atoms of `absent_apis`, kept alive while they are watched.
    watched: std.ArrayList(*js.vm.String) = .empty,
    navigator_obj: ?*Object = null,
    /// The census has been said (`logCensus`: once, the first time the
    /// cell heap is full).
    census_said: bool = false,

    /// Install the bindings into `vm` for `doc`. The VM's `host_data`
    /// becomes this page and its embedder roots this page's tables.
    pub fn init(p: *Page, vm: *Vm, doc: *dom.Document, a: std.mem.Allocator, host: Host) Error!void {
        p.* = .{ .vm = vm, .doc = doc, .main_doc = doc, .a = a, .host = host };
        try p.docs.append(a, .{ .doc = doc, .arena = null, .is_html = true, .owner = null, .view = Value.undefined_, .url = "" });
        vm.host_data = p;
        vm.host_ephemerons = madeEphemerons;
        vm.track_rejections = true;
        vm.embedder_roots = .{ .ctx = p, .trace = trace, .name = "the page" };
        vm.host_census_label = censusLabel;
        vm.on_budget = budgetHook;
        vm.on_terminate = terminateHook;
        // The interrupt: a task (a timer, a delivery, an event, a script,
        // with its microtasks) past `task_limit_ms` of the host's clock is
        // stopped, and the page goes on (a host without a clock: none).
        if (host.clock) |c| {
            vm.task_clock = c;
            vm.setTaskDeadline(task_limit_ms);
        }
        vm.dom_finalizer = domFinalizer;
        p.sym_listeners = try vm.newSymbol(try vm.strings.fromUtf8("listeners"));
        p.sym_slot = try vm.newSymbol(try vm.strings.fromUtf8("slot"));
        p.sym_style = try vm.newSymbol(try vm.strings.fromUtf8("style"));
        p.sym_selection = try vm.newSymbol(try vm.strings.fromUtf8("selection"));
        if (host.clock) |c| p.setup_t0 = c();
        // What the setup raises is the platform's own (feature tests in
        // the prelude), not the page's.
        p.quiet += 1;
        try p.installInterfaces();
        p.stamp(0);
        try p.installWindow(null);
        p.stamp(4);
        p.quiet -= 1;
        vm.on_throw = engineThrow;
        vm.on_watched_miss = watchedMiss;
        for (absent_apis) |name| {
            const at = try vm.atom(name);
            at.watched = true;
            try p.watched.append(a, at);
        }
        vm.host_load = hostLoad;
        vm.host_prefetch = hostPrefetch;
        vm.host_ready = hostImportReady;
        vm.host_import_meta = hostImportMeta;
        if (host.clock != null) {
            const m = p.setup_ms;
            p.logf(.log, "script: setup {d} ms: interfaces {d}, window natives {d}, storage proxies {d}, prelude {d}, rest {d}; {d} KB of cells", .{ m[4], m[0], m[1] -| m[0], m[2] -| m[1], m[3] -| m[2], m[4] -| m[3], (vm.heap.live_bytes + vm.heap.allocated_since) / 1024 });
        }
    }

    /// Stamp setup phase `i` (see `setup_ms`).
    fn stamp(p: *Page, i: usize) void {
        if (p.host.clock) |c| p.setup_ms[i] = @intCast(@min(c() -| p.setup_t0, std.math.maxInt(u32)));
    }

    pub fn deinit(p: *Page) void {
        for (p.docs.items) |d| if (d.ifaces) |t| p.a.destroy(t);
        for (p.docs.items) |d| if (d.arena) |ar| {
            ar.deinit();
            p.a.destroy(ar);
        };
        for (p.docs.items) |*d| d.write_buf.deinit(p.a);
        p.docs.deinit(p.a);
        p.net_realms.deinit(p.a);
        p.wrappers.deinit(p.a);
        p.census_rooted.deinit(p.a);
        p.gc_detached.deinit(p.a);
        p.timers.deinit(p.a);
        for (p.history.items) |h| p.a.free(h.url);
        p.history.deinit(p.a);
        p.focus_value.deinit(p.a);
        p.posted.deinit(p.a);
        for (p.messages.items) |m| p.a.free(m.origin);
        p.messages.deinit(p.a);
        for (p.frame_navs.items) |n| {
            p.a.free(n.url);
            if (n.body) |b| p.a.free(b);
        }
        p.frame_navs.deinit(p.a);
        p.xo.deinit(p.a);
        for (p.observers.items) |*ob| ob.free(p.a);
        p.observers.deinit(p.a);
        p.mutation_records.deinit(p.a);
        p.ranges.deinit(p.a);
        p.iterators.deinit(p.a);
        p.pending_loads.deinit(p.a);
        p.pending_scripts.deinit(p.a);
        p.load_list.deinit(p.a);
        p.scrolled_elements.deinit(p.a);
        p.scrollend_elements.deinit(p.a);
        p.frame_scrolled.deinit(p.a);
        p.pic_events.deinit(p.a);
        p.lazy_frames.deinit(p.a);
        p.lazy_released.deinit(p.a);
        p.slot_seen.deinit(p.a);
        p.caught_seen.deinit(p.a);
        p.watched.deinit(p.a);
        p.vm.on_throw = null;
        p.vm.on_watched_miss = null;
        ceDeinit(p);
        if (p.import_map) |*m| {
            for (m.items) |e| {
                p.a.free(e.key);
                p.a.free(e.value);
            }
            m.deinit(p.a);
        }
        if (p.url_owned) p.a.free(p.url);
        p.vm.embedder_roots = null;
        p.vm.host_reactions = null;
        p.vm.host_data = null;
        p.vm.host_ephemerons = null;
        p.vm.compile_scratch = null;
    }

    fn trace(ctx: *anyopaque, m: *js.heap.Marker) void {
        const p: *Page = @ptrCast(@alignCast(ctx));
        for (p.offenders[0..p.n_offenders]) |o| m.markValue(o.func);
        // A wrapper is a root while its node is in the page's tree (its
        // listeners and expandos live with the node); a detached node's
        // wrapper lives only as long as a script holds it, and its node
        // with it (`reclaim`). So in a frame's document, which lives with
        // the element that holds it. In a document a script made, the
        // wrappers of its tree live while any wrapper of it does
        // (`madeEphemerons`): the document lives as long as the script
        // can reach it. Until 2026-12-18 every wrapper of every other
        // document was a root, so no made document ever went: WPT's
        // Range-deleteContents kept 1,364 of them, 64 MB.
        p.gc_detached.clearRetainingCapacity();
        m.section("the page: wrappers of nodes in a tree");
        var it = p.wrappers.iterator();
        while (it.next()) |e| {
            const k = e.key_ptr.*;
            const di: u32 = @truncate(k >> 32);
            const id: NodeId = @truncate(k);
            // A custom element's wrapper is its JavaScript object (its
            // fields, its shadow root's state): it lives with the node.
            const rooted = if (di == 0)
                p.inMainTree(id) or p.isCustomNode(id)
            else if (di < p.docs.items.len and p.docs.items[di].owner != null and !p.docs.items[di].gone)
                p.inDocTree(di, id)
            else
                false;
            if (!rooted) {
                p.gc_detached.append(p.a, k) catch {};
            } else if (p.isBare(e.value_ptr.*, di) and !p.touchedSince(e.value_ptr.*, m.census == null)) {
                // Nothing of the script's is on it and nothing asked for
                // it since the last collection: it lives while something
                // holds it, and `wrap` makes it again after.
            } else if (m.census != null) {
                // A census marks these last (`madeEphemerons`): what else
                // holds them is what it says holds them.
                p.census_rooted.append(p.a, e.value_ptr.*) catch m.markCell(e.value_ptr.*.cell());
            } else m.markCell(e.value_ptr.*.cell());
        }
        m.section("the page: interfaces and its own objects");
        for (p.protos) |o| m.markCell(o.cell());
        for (p.ctors) |o| m.markCell(o.cell());
        m.markCell(&p.sym_listeners.header);
        m.markCell(&p.sym_slot.header);
        m.markCell(&p.sym_style.header);
        m.markCell(&p.sym_selection.header);
        m.markCell(p.document_obj.cell());
        m.markCell(p.location_obj.cell());
        m.markValue(p.dom_exception_proto);
        m.section("the page: timers");
        for (p.timers.items) |t| {
            m.markValue(t.func);
            for (t.args[0..t.argc]) |v| m.markValue(v);
        }
        m.section("the page: posted tasks, history, observers");
        for (p.posted.items) |f| m.markValue(f);
        for (p.history.items) |h| m.markValue(h.state);
        for (p.observers.items) |o| m.markValue(o.observer);
        for (p.mutation_records.items) |r| {
            m.markValue(r.observer);
            m.markValue(r.record);
        }
        m.markValue(p.deliver_fn);
        m.markValue(p.slot_fn);
        observers.trace(&p.obs, m);
        for (p.watched.items) |s| m.markCell(s.cell());
        m.section("the page: documents, frames, messages");
        for (p.docs.items) |d| {
            m.markValue(d.view);
            m.markValue(d.loc);
            m.markValue(d.xo_make);
            m.markValue(d.dom_exc);
            m.markValue(d.msg_clone);
            m.markValue(d.msg_deliver);
            m.markValue(d.hist_state);
        }
        for (p.xo.items) |e| {
            m.markValue(e.proxy);
            m.markValue(e.pm);
            m.markValue(e.loc);
        }
        for (p.messages.items) |msg| {
            m.markValue(msg.data);
            m.markValue(msg.ports);
        }
        // The live ranges are not roots: one nothing else holds goes
        // (`domFinalizer` drops it from the list), or every Range a page
        // ever made would live, and every mutation walk them all.
        for (p.iterators.items) |r| m.markValue(r);
        m.section("the page: custom element registry and reactions");
        ceTrace(p, m);
    }

    /// A census's name for one of the page's objects (`Vm.census`): a
    /// node's wrapper by its interface, or a custom element's by its
    /// class; the rest by what their slot says.
    fn censusLabel(vm: *Vm, o: *Object, buf: []u8) []const u8 {
        const p: *Page = @ptrCast(@alignCast(vm.host_data orelse return "dom object"));
        const s = o.internal(Slot);
        return switch (s.kind) {
            slot_node => blk: {
                const proto = o.shape.proto;
                for (p.protos, 0..) |pr, i| if (proto.isObject() and Vm.asObject(proto) == pr) {
                    break :blk std.fmt.bufPrint(buf, "wrapper {s}", .{interfaces[i].name}) catch "wrapper";
                };
                var nb: [48]u8 = undefined;
                const n = vm.censusClassName(proto, &nb);
                break :blk std.fmt.bufPrint(buf, "wrapper of a custom element {s}", .{n}) catch "wrapper";
            },
            slot_tokens => "DOMTokenList",
            slot_event => "event",
            slot_style => "style declaration",
            slot_storage => "Storage",
            slot_sheet => "CSSStyleSheet",
            slot_traversal => "NodeIterator/TreeWalker",
            slot_range => "Range",
            else => "dom object (other)",
        };
    }

    /// The census as lines in the page's log (`Vm.census`): the first
    /// time the cell heap is full, and when a host asks.
    pub fn logCensus(p: *Page, ntop: usize) void {
        const cs = p.a.create(js.heap.Census) catch return;
        defer p.a.destroy(cs);
        p.vm.census(cs);
        defer cs.deinit();
        cs.lines(ntop, p, struct {
            fn say(pg: *Page, text: []const u8) void {
                pg.logf(.warn, "{s}", .{text});
            }
        }.say);
    }

    /// A wrapper with nothing on it but what `wrap` gives: no own
    /// property (an expando, its listeners, its style), no element, its
    /// interface's prototype, extensible, never held weakly (a WeakMap
    /// key's identity must outlive the script's last reference). Its
    /// node in the tree does not keep it: one nothing holds is collected
    /// and made again, the same to the script, when the node is touched.
    /// Until 2026-12-19 every wrapper of a node in the tree was a root —
    /// a scan of the whole document (`querySelectorAll('[data-track]')`,
    /// a TreeWalker over a template's clone, a listener's composed path)
    /// made one for every node it passed, kept for the page's life.
    fn isBare(p: *const Page, o: *Object, di: u32) bool {
        if (o.shape.count != 0 or o.shape.dictionary or o.elements != null or o.overflow != null) return false;
        if (!o.extensible or o.held_weakly or o.is_prototype) return false;
        const s = o.internal(Slot);
        const iface = s.flags & ~wrapper_touched;
        if (s.kind != slot_node or iface == 0 or iface > interfaces.len) return false;
        const protos = if (di < p.docs.items.len) (if (p.docs.items[di].ifaces) |t| &t.protos else &p.protos) else return false;
        const proto = o.shape.proto;
        return proto.isObject() and Vm.asObject(proto) == protos[iface - 1];
    }

    /// A node wrapper's slot flag: `wrap` handed it out since the last
    /// collection. A bare wrapper so asked for is kept through the next
    /// collection (and the flag cleared, unless `clear` is false: a
    /// census): what a page touches again and again — an event's path, a
    /// query run each frame — is not made anew after every collection.
    /// Without it, dom-events ran 18% slower and dom-query 11%
    /// (2026-12-19). A wrapper from a one-off scan goes within two.
    const wrapper_touched: u32 = 1 << 31;

    fn touchedSince(_: *const Page, o: *Object, clear: bool) bool {
        const s = o.internal(Slot);
        if (s.flags & wrapper_touched == 0) return false;
        if (clear) s.flags &= ~wrapper_touched;
        return true;
    }

    fn isCustomNode(p: *const Page, id: NodeId) bool {
        const d = p.main_doc;
        if (id >= d.nodes.len) return false;
        return d.get(id).flags.ce == .custom;
    }

    /// Run the custom element reactions queued since `base` (see
    /// `hostReactions`), in the page's main document.
    fn runReactions(p: *Page, base: u32) void {
        const saved_doc = p.cur;
        defer p.switchTo(saved_doc);
        while (p.ce_reactions.items.len > base) {
            const first = p.ce_reactions.items[base];
            var i: usize = base;
            while (i < p.ce_reactions.items.len) {
                const r = p.ce_reactions.items[i];
                if (r.doc != first.doc or r.id != first.id) {
                    i += 1;
                    continue;
                }
                _ = p.ce_reactions.orderedRemove(i);
                p.vm.reaction_count = @intCast(p.ce_reactions.items.len);
                ceRunOne(p, r);
                ceFreeReaction(p, r);
                // A reaction that failed its upgrade emptied the element's
                // queue: what follows `i` may have moved down past it.
                if (i > p.ce_reactions.items.len) i = p.ce_reactions.items.len;
            }
        }
        p.vm.reaction_count = @intCast(p.ce_reactions.items.len);
    }

    // ---------------------------------------------------- documents

    fn key(p: *Page, id: NodeId) u64 {
        return (@as(u64, p.cur) << 32) | id;
    }

    /// Make document `i` the current one.
    fn switchTo(p: *Page, i: u32) void {
        if (i >= p.docs.items.len) return;
        p.cur = i;
        p.doc = p.docs.items[i].doc;
    }

    /// The current document's interface prototypes and constructors.
    fn protosOf(p: *Page) *[interfaces.len]*Object {
        if (p.docs.items[p.cur].ifaces) |t| return &t.protos;
        return &p.protos;
    }
    fn ctorsOf(p: *Page) *[interfaces.len]*Object {
        if (p.docs.items[p.cur].ifaces) |t| return &t.ctors;
        return &p.ctors;
    }

    /// A frame document gets a realm of its own: the interfaces and the
    /// window installed on a fresh global (its `parent` the owner's
    /// window, its `top` the page's, its `frameElement` the frame), then
    /// its scripts run there. A script of the frame reaching for
    /// `parent.f` calls into the page's realm and back (Acid3's test 80:
    /// the XHTML frames' scripts, 2026-09-28).
    fn realmFor(p: *Page, idx: u32, owner: FrameOwner) Error!void {
        const vm = p.vm;
        const saved_doc = p.cur;
        const saved_realm = vm.realm;
        const table = try p.a.create(Ifaces);
        table.* = .{};
        p.docs.items[idx].ifaces = table;
        const r = try vm.createRealm();
        r.tag = idx;
        p.docs.items[idx].realm = r;
        p.live_frames += 1;
        // A new frame document: its host lays it out (nothing else may
        // change after its load to say so).
        p.frames_dirty = true;
        defer {
            vm.switchRealm(saved_realm);
            p.switchTo(saved_doc);
        }
        p.switchTo(idx);
        try p.installInterfaces();
        try p.installWindow(owner);
    }

    /// Back to the page's own document (every entry from the embedder).
    fn resetDoc(p: *Page) void {
        p.switchTo(0);
    }

    /// To the document the user's input goes to (`inputTo`): a live
    /// frame's, else the page's own. The user's events (a click, a key,
    /// the focus) enter here; everything else enters at `resetDoc`.
    fn toInput(p: *Page) void {
        const d = p.input_doc;
        if (d != 0 and d < p.docs.items.len and !p.docs.items[d].gone and p.docs.items[d].owner != null and p.docs.items[d].realm != null) return p.switchTo(d);
        p.input_doc = 0;
        p.switchTo(0);
    }

    /// The user's next events go to document `di` (a frame the host hit
    /// or focused; 0, the page's own) until said otherwise: dispatched
    /// there only, its listeners and its default actions, never the
    /// page's (a frame of another origin is told nothing of the page's
    /// input, nor the page of its).
    pub fn inputTo(p: *Page, di: u32) void {
        p.input_doc = di;
    }

    // ------------------------------------------------ for a host's frames

    /// The live frame document element `id` of document `owner` holds
    /// (an `<iframe>`'s), if any: what a host lays out in its box.
    pub fn frameOf(p: *const Page, owner: u32, id: NodeId) ?u32 {
        if (p.live_frames == 0) return null;
        for (p.docs.items, 0..) |d, i| if (d.owner) |o| if (o.doc == owner and o.id == id and !d.gone and d.realm != null) return @intCast(i);
        return null;
    }

    /// Document `di` (0: the page's own).
    pub fn docAt(p: *const Page, di: u32) *dom.Document {
        return p.docs.items[di].doc;
    }

    /// Document `di`'s URL, the base its sheets' URLs resolve against.
    pub fn docUrl(p: *const Page, di: u32) []const u8 {
        return p.docUrlOf(di);
    }

    /// The URL document `di`'s relative URLs resolve against (HTML's
    /// fallback base URL): its own, but an `about:srcdoc` or
    /// `about:blank` document's is its parent's (a `srcdoc` frame's
    /// picture `a.png` is the parent's `a.png`).
    pub fn docBase(p: *const Page, di: u32) []const u8 {
        var d = di;
        var guard: u32 = 0;
        while (d != 0 and guard <= max_frame_depth + 1) : (guard += 1) {
            const u = p.docUrlOf(d);
            if (!std.ascii.eqlIgnoreCase(u, "about:srcdoc") and !std.ascii.eqlIgnoreCase(u, "about:blank")) return u;
            d = p.parentDoc(d);
        }
        return p.docUrlOf(d);
    }

    /// Which document `di`'s requests are for, as the host numbers them
    /// (`requestDoc` for a document that is not the running realm's): a
    /// frame's sheet is asked for as the frame's.
    pub fn slotOf(p: *const Page, di: u32) u4 {
        if (di == 0 or di >= p.docs.items.len) return 0;
        const e = &p.docs.items[di];
        if (e.gone) return no_document_slot;
        return e.slot;
    }

    /// Document `di`'s sandbox flags (HTML §7.6.5): what its host may
    /// let its forms, links and popups do.
    pub fn sandboxOf(p: *const Page, di: u32) Sandbox {
        if (di >= p.docs.items.len) return .{};
        return p.docs.items[di].sandbox;
    }

    /// Whether documents `a` and `b` are of one origin (HTML §7.1.1).
    pub fn sameOrigin(p: *Page, a: u32, b: u32) bool {
        return p.sameOriginDocs(a, b);
    }

    /// The document that holds frame `di`'s element (0 for the top's frames).
    pub fn parentOf(p: *const Page, di: u32) u32 {
        return p.parentDoc(di);
    }

    /// Whether document `di` is a frame's that is still there.
    pub fn liveFrame(p: *const Page, di: u32) bool {
        return di != 0 and di < p.docs.items.len and !p.docs.items[di].gone and p.docs.items[di].owner != null and p.docs.items[di].realm != null;
    }

    /// The host changed what frame `di` shows without its document
    /// changing (the element under the pointer, a control's value): it is
    /// laid out again.
    pub fn markFrameChanged(p: *Page, di: u32) void {
        if (!p.liveFrame(di)) return;
        p.docs.items[di].changed = true;
        p.frames_dirty = true;
    }

    /// Whether some frame's document changed since the last asking.
    pub fn takeFramesDirty(p: *Page) bool {
        const d = p.frames_dirty;
        p.frames_dirty = false;
        return d;
    }

    /// Whether frame `di`'s document changed since its host last laid it
    /// out; asked once per layout.
    pub fn takeFrameChanged(p: *Page, di: u32) bool {
        if (di == 0 or di >= p.docs.items.len) return false;
        const c = p.docs.items[di].changed;
        p.docs.items[di].changed = false;
        return c;
    }

    /// Frame `di`'s viewport as its host laid it out (CSS pixels): its
    /// window's `innerWidth` and `innerHeight` (and outer sizes, a frame
    /// having no chrome), and a `resize` at its window when they changed
    /// after its first saying (HTML's resize steps, at the next turn).
    pub fn setFrameViewport(p: *Page, di: u32, w: u32, h: u32) void {
        if (di == 0 or di >= p.docs.items.len) return;
        const e = &p.docs.items[di];
        const r = e.realm orelse return;
        if (e.gone) return;
        const g = p.vm.globalOf(r);
        const same = e.view_w == w and e.view_h == h;
        if (same and e.viewport_said) return;
        p.vm.defineValue(g, "innerWidth", Value.fromInt(@intCast(@min(w, 1 << 30))), .hidden) catch {};
        p.vm.defineValue(g, "innerHeight", Value.fromInt(@intCast(@min(h, 1 << 30))), .hidden) catch {};
        p.vm.defineValue(g, "outerWidth", Value.fromInt(@intCast(@min(w, 1 << 30))), .hidden) catch {};
        p.vm.defineValue(g, "outerHeight", Value.fromInt(@intCast(@min(h, 1 << 30))), .hidden) catch {};
        e.view_w = w;
        e.view_h = h;
        if (e.viewport_said and !same) {
            e.resize_owed = true;
            p.frame_steps_owed = true;
        }
        e.viewport_said = true;
    }

    /// Frame `di`'s scroll position as its host has it (CSS pixels): its
    /// window's `scrollX`/`scrollY`, and a `scroll` at its document at
    /// the next turn when it moved.
    pub fn setFrameScroll(p: *Page, di: u32, x: f64, y: f64) void {
        if (di == 0 or di >= p.docs.items.len) return;
        const e = &p.docs.items[di];
        const r = e.realm orelse return;
        if (e.gone) return;
        if (x == e.scroll_x and y == e.scroll_y) return;
        e.scroll_x = x;
        e.scroll_y = y;
        e.scroll_owed = true;
        p.frame_steps_owed = true;
        const g = p.vm.globalOf(r);
        p.vm.defineValue(g, "scrollX", Value.fromF64(x), .hidden) catch {};
        p.vm.defineValue(g, "scrollY", Value.fromF64(y), .hidden) catch {};
        p.vm.defineValue(g, "pageXOffset", Value.fromF64(x), .hidden) catch {};
        p.vm.defineValue(g, "pageYOffset", Value.fromF64(y), .hidden) catch {};
    }

    /// The frames' owed `resize` and `scroll` events (their windows' and
    /// documents'), fired with the page's at the head of a turn.
    fn frameViewportSteps(p: *Page) void {
        if (p.live_frames == 0) return;
        var i: usize = 1;
        while (i < p.docs.items.len) : (i += 1) {
            const e = &p.docs.items[i];
            if (e.gone or e.realm == null or e.owner == null) continue;
            if (!e.resize_owed and !e.scroll_owed and !e.laid_owed) continue;
            const resize = e.resize_owed;
            const scrolled = e.scroll_owed;
            const laid = e.laid_owed;
            e.resize_owed = false;
            e.scroll_owed = false;
            e.laid_owed = false;
            p.switchTo(@intCast(i));
            const realm = e.realm.?;
            const g = p.vm.globalOf(realm).asValue();
            if (resize) _ = p.fireSimple(g, "resize", false, false);
            if (scrolled) {
                const dv = p.wrapValue(dom.document_id) catch {
                    p.resetDoc();
                    continue;
                };
                _ = p.fireSimple(dv, "scroll", true, false);
            }
            // Laid out again: its window's observers look (the prelude's
            // stand-ins, `__obsCheck`), as the page's do after its layouts.
            if (laid) p.frameObserversLook(realm);
            p.resetDoc();
        }
    }

    fn frameObserversLook(p: *Page, realm: *js.vm.Realm) void {
        const vm = p.vm;
        const saved = vm.realm;
        defer vm.switchRealm(saved);
        vm.switchRealm(realm);
        const g = vm.globalOf(realm);
        vm.defineValue(g, "__frameLaid", Value.true_, .hidden) catch {};
        const k: Key = .{ .atom = vm.atom("__obsCheck") catch return };
        const f = vm.get(g, k, g.asValue()) catch return;
        if (!vm.isCallable(f)) return;
        _ = vm.callRooted(f, g.asValue(), &.{}) catch |err| p.reportError(err, "a frame's observers");
    }

    /// Element `id` of frame `di`'s document was scrolled by the host (the
    /// wheel over a scroll container in a frame, its script's
    /// `scrollTop`): its `scroll` at the next turn, not bubbling, as the
    /// page's own (`elementScrolled`).
    pub fn frameElementScrolled(p: *Page, di: u32, id: NodeId) void {
        if (!p.liveFrame(di)) return;
        for (p.frame_scrolled.items) |e| if (e.doc == di and e.id == id) return;
        p.frame_scrolled.append(p.a, .{ .doc = di, .id = id }) catch return;
        p.frame_steps_owed = true;
    }

    /// The host decoded picture element `id` of document `di` (0: the
    /// page's own) for the first time (`ok`), or gave it up: `load` or
    /// `error` at it at the next turn (HTML §4.8.4.3's "update the image
    /// data" queues them as tasks; neither bubbles). A host fires them
    /// for the pictures it fetches — those near the view (DESIGN, "A
    /// picture store that keeps what is near the view").
    pub fn pictureSettled(p: *Page, di: u32, id: NodeId, ok: bool) void {
        if (di != 0 and !p.liveFrame(di)) return;
        p.pic_events.append(p.a, .{ .doc = di, .id = id, .ok = ok }) catch return;
        p.frame_steps_owed = true;
    }

    fn hostElementEvents(p: *Page) void {
        if (p.frame_scrolled.items.len > 0) {
            const els = p.frame_scrolled.toOwnedSlice(p.a) catch return;
            defer p.a.free(els);
            for (els) |e| p.fireAtNode(e.doc, e.id, "scroll");
        }
        if (p.pic_events.items.len > 0) {
            const evs = p.pic_events.toOwnedSlice(p.a) catch return;
            defer p.a.free(evs);
            for (evs) |e| p.fireAtNode(e.doc, e.id, if (e.ok) "load" else "error");
        }
    }

    /// A simple event (not bubbling, not cancelable) at element `id` of
    /// document `di`, if both are still there.
    fn fireAtNode(p: *Page, di: u32, id: NodeId, name: []const u8) void {
        if (di != 0 and !p.liveFrame(di)) return;
        p.switchTo(di);
        defer p.resetDoc();
        if (id >= p.doc.nodes.len or p.doc.get(id).kind != .element) return;
        const target = p.wrapValue(id) catch return;
        _ = p.fireSimple(target, name, false, false);
        p.runJobs();
    }

    /// The host laid frame `di` out (again): its observers look at the
    /// next turn.
    pub fn frameLaidOut(p: *Page, di: u32) void {
        if (!p.liveFrame(di)) return;
        p.docs.items[di].laid_owed = true;
        p.docs.items[di].laid_said = true;
        p.frame_steps_owed = true;
    }

    /// The host synced its frames: a live frame it has not laid out (no
    /// box: `display: none`, or not shown) is told once all the same, so
    /// its observers say what they see (nothing in view).
    pub fn framesUnlaidLook(p: *Page) void {
        if (p.live_frames == 0) return;
        for (p.docs.items, 0..) |*e, i| {
            if (i == 0 or e.laid_said or e.gone or e.owner == null or e.realm == null) continue;
            e.laid_said = true;
            e.laid_owed = true;
            p.frame_steps_owed = true;
        }
    }

    /// The host navigates frame `di` to `abs` (a link followed or a form
    /// submitted in it, by the user): from the loop's next turn, as a
    /// script's `location` would.
    pub fn navigateFrame(p: *Page, di: u32, abs: []const u8) void {
        p.queueFrameNav(di, abs) catch {};
    }

    /// The host navigates frame `di` to `abs` with a POST of `body` (a
    /// form of the frame's submitted, form-urlencoded): from the loop's
    /// next turn; the host's `frame_load` reads the body as
    /// `frame_nav_body` while it opens the frame's document.
    pub fn navigateFramePost(p: *Page, di: u32, abs: []const u8, body: []const u8) void {
        p.queueFramePost(di, abs, body) catch {};
    }

    /// Document `di`'s viewport (the page's, or a frame's as its host
    /// laid it out, else its element's attributes) and scroll position.
    fn viewportOf(p: *const Page, di: u32) [2]f64 {
        if (di == 0 or di >= p.docs.items.len or p.docs.items[di].owner == null) return .{ @floatFromInt(p.viewport_w), @floatFromInt(p.viewport_h) };
        return .{ @floatFromInt(p.docs.items[di].view_w), @floatFromInt(p.docs.items[di].view_h) };
    }
    fn scrollOf(p: *const Page, di: u32) [2]f64 {
        if (di == 0 or di >= p.docs.items.len or p.docs.items[di].owner == null) return .{ p.scroll_x, p.scroll_y };
        return .{ p.docs.items[di].scroll_x, p.docs.items[di].scroll_y };
    }

    /// For a window's own natives (`scrollTo`, `matchMedia`): the
    /// document of the realm running, made current so the host's hooks
    /// answer for it; false for a frame when the host does not lay
    /// frames out (its scroll is not the page's to move).
    fn toWindowDoc(p: *Page) bool {
        const d = p.realmDocument();
        if (d != 0 and !p.host.frames) return false;
        p.switchTo(d);
        return true;
    }

    /// The focused element of document `di` (its own focus: a frame's
    /// is its document's, the page's `focused`).
    pub fn focusedIn(p: *const Page, di: u32) ?NodeId {
        if (di == 0) return p.focused;
        if (di >= p.docs.items.len or p.docs.items[di].gone) return null;
        return p.docs.items[di].doc.focused;
    }

    fn isHtmlDoc(p: *Page) bool {
        return p.docs.items[p.cur].is_html;
    }

    /// A new document of the page's, in an arena of its own.
    /// The document of the realm running now (HTML's "current global
    /// object's associated Document"): a frame's for its realm, else
    /// the page's.
    fn realmDocument(p: *const Page) u32 {
        const t = p.vm.realm.tag;
        return if (t < p.docs.items.len) @intCast(t) else 0;
    }

    fn newDocument(p: *Page, markup: ?[]const u8, is_html: bool, owner: ?struct { doc: u32, id: NodeId }, url_text: []const u8) Error!u32 {
        // A script that makes documents in a loop (a test's fixture made
        // afresh for each case) drops them as fast: every 32, a collection
        // and the dropped ones given back, inside the task that made them
        // (a reclaim between tasks came too late for a page that made
        // 1,364 in one).
        if (owner == null) {
            p.made_since += 1;
            if (p.made_since >= 32) {
                p.made_since = 0;
                p.vm.heap.collect();
                p.releaseDocuments();
            }
        }
        const ar = try p.a.create(std.heap.ArenaAllocator);
        ar.* = std.heap.ArenaAllocator.init(p.a);
        errdefer {
            ar.deinit();
            p.a.destroy(ar);
        }
        const a = ar.allocator();
        const doc: *dom.Document = if (markup) |m| try html.parse(a, m, .{ .scripting = true }) else blk: {
            const d = try a.create(dom.Document);
            d.* = try dom.Document.init(a);
            break :blk d;
        };
        const idx: u32 = @intCast(p.docs.items.len);
        try p.docs.append(p.a, .{ .doc = doc, .arena = ar, .is_html = is_html, .owner = if (owner) |o| .{ .doc = o.doc, .id = o.id } else null, .view = Value.undefined_, .url = try a.dupe(u8, url_text) });
        return idx;
    }

    /// The document an iframe or object holds, loaded on first touch:
    /// its `src` (an object's `data`) fetched through the host, parsed
    /// as the page's document was; nothing to fetch gives an empty one.
    fn frameDocument(p: *Page, id: NodeId) Error!u32 {
        for (p.docs.items, 0..) |d, i| if (d.owner) |o| if (o.doc == p.cur and o.id == id and !d.gone) return @intCast(i);
        return p.loadFrame(p.cur, id, null);
    }

    /// Load frame element `id` of document `owner_doc` (HTML §7.4.2
    /// "navigate" a child navigable): its `srcdoc`, its `src` (or
    /// `nav_url`, a navigation of the frame) through the host's frame
    /// navigation — which decides whether the document may be framed and
    /// records it as the frame's — or `about:blank`. The document gets
    /// its own URL, origin, referrer, name and realm, and its scripts run.
    fn loadFrame(p: *Page, owner_doc: u32, id: NodeId, nav_url: ?[]const u8) Error!u32 {
        // A POST's body is this navigation's alone: the frames its
        // document holds load with none.
        const post_body = p.frame_nav_body;
        p.frame_nav_body = null;
        p.switchTo(owner_doc);
        var scratch = std.heap.ArenaAllocator.init(p.a);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const parent_url = p.docUrlOf(owner_doc);
        var origin: []const u8 = p.originOf(owner_doc);
        var slot: u4 = p.docs.items[owner_doc].slot;
        var own_slot: u4 = 0;
        var markup: []const u8 = "";
        var abs: []const u8 = "about:blank";
        var referrer: []const u8 = "";
        const is_iframe = p.doc.isHtml(id, "iframe");
        // The sandbox (HTML §7.6.5): flags that refuse unless allowed.
        var sb: Sandbox = .{};
        if (is_iframe) if (p.doc.getAttr(id, "sandbox")) |v| {
            sb.on = true;
            var it = std.mem.tokenizeAny(u8, v, " \t\r\n\x0c");
            while (it.next()) |t| {
                if (std.ascii.eqlIgnoreCase(t, "allow-scripts")) sb.scripts = true;
                if (std.ascii.eqlIgnoreCase(t, "allow-same-origin")) sb.same_origin = true;
                if (std.ascii.eqlIgnoreCase(t, "allow-forms")) sb.forms = true;
                if (std.ascii.eqlIgnoreCase(t, "allow-popups")) sb.popups = true;
                if (std.ascii.eqlIgnoreCase(t, "allow-top-navigation")) sb.top_nav = true;
            }
        };
        // A sandboxed document's frames are sandboxed as much at least.
        if (p.docs.items[owner_doc].sandbox.on) {
            const ps = p.docs.items[owner_doc].sandbox;
            if (!sb.on) sb = ps else {
                sb.scripts = sb.scripts and ps.scripts;
                sb.same_origin = sb.same_origin and ps.same_origin;
                sb.forms = sb.forms and ps.forms;
                sb.popups = sb.popups and ps.popups;
                sb.top_nav = sb.top_nav and ps.top_nav;
            }
        }
        const srcdoc: ?[]const u8 = if (is_iframe and nav_url == null) p.doc.getAttr(id, "srcdoc") else null;
        if (srcdoc) |sd| {
            // HTML §7.4.2.3: an about:srcdoc document of the parent's origin.
            markup = sd;
            abs = "about:srcdoc";
            referrer = try sa.dupe(u8, parent_url);
        } else {
            const attr = if (p.doc.isHtml(id, "object")) "data" else "src";
            const raw: []const u8 = nav_url orelse (p.doc.getAttr(id, attr) orelse "");
            if (raw.len > 0) {
                const base = url.parse(sa, parent_url, null) catch null;
                if (url.parse(sa, raw, if (base) |*b| b else null)) |u| {
                    abs = try u.href(sa);
                } else |_| {}
            }
            if (std.ascii.startsWithIgnoreCase(abs, "about:")) {
                // about:blank: the parent's origin, synchronously.
            } else if (std.ascii.startsWithIgnoreCase(abs, "javascript:")) {
                abs = "about:blank";
            } else if (std.ascii.startsWithIgnoreCase(abs, "data:")) {
                // A data: document has an opaque origin (HTML §7.4.2 step
                // "navigate to a fetch response": a data: URL's is opaque).
                if (url.decodeData(sa, abs) catch null) |d| markup = d.bytes;
                origin = "null";
                slot = no_document_slot;
            } else {
                const policy: framing.Policy = if (is_iframe) (if (p.doc.getAttr(id, "referrerpolicy")) |rp| framing.Policy.parseToken(rp) orelse .default else .default) else .default;
                var rbuf: [2048]u8 = undefined;
                if (framing.referrer(policy, parent_url, abs, &rbuf)) |r| {
                    referrer = try sa.dupe(u8, r);
                }
                if (p.ancestorHasUrl(owner_doc, abs)) {
                    // HTML §7.4.2.1: a frame may not hold one of its own
                    // ancestors (else it would hold itself for ever).
                    p.logf(.warn, "frame: {s} not loaded: a frame above it shows it already", .{abs[0..@min(abs.len, 120)]});
                    abs = "about:blank";
                } else if (p.host.frame_load) |fl| {
                    own_slot = p.takeFrameSlot();
                    if (own_slot == 0) {
                        p.logf(.warn, "frame: {s} not loaded: the page has {d} frames already", .{ abs[0..@min(abs.len, 120)], max_frame_slots });
                        origin = "null";
                        slot = no_document_slot;
                    } else {
                        var res: Response = .{};
                        p.frame_nav_body = post_body;
                        const loaded = fl(p.host.ctx, sa, abs, p.docs.items[owner_doc].slot, own_slot, @intFromEnum(policy), &res);
                        p.frame_nav_body = null;
                        if (loaded) {
                            markup = res.body;
                            abs = try sa.dupe(u8, res.url);
                            origin = try sa.dupe(u8, originText(sa, abs));
                            slot = own_slot;
                        } else {
                            // A refused navigation (the network, or a document
                            // that forbids being framed) leaves an empty
                            // document of an opaque origin: the frame still
                            // fires `load` (as browsers do), and nothing in it
                            // can speak for the site it named.
                            p.logf(.log, "frame: {s} not shown: {s}", .{ abs[0..@min(abs.len, 120)], res.refused });
                            p.freeFrameSlot(own_slot);
                            own_slot = 0;
                            origin = "null";
                            slot = no_document_slot;
                        }
                    }
                } else {
                    // A host with no frame navigation (the tests' own): the
                    // document fetched as before, its origin its URL's.
                    if (p.host.fetch) |f| if (f(p.host.ctx, abs)) |text| {
                        markup = text;
                    };
                    origin = try sa.dupe(u8, originText(sa, abs));
                }
            }
        }
        // A picture or plain text in a frame is a document around it.
        const lower = try std.ascii.allocLowerString(sa, abs);
        if (std.mem.endsWith(u8, lower, ".png") or std.mem.endsWith(u8, lower, ".jpg") or std.mem.endsWith(u8, lower, ".jpeg") or std.mem.endsWith(u8, lower, ".gif") or std.mem.endsWith(u8, lower, ".webp")) {
            markup = try std.fmt.allocPrint(sa, "<html><head><title></title></head><body><img src=\"{s}\"></body></html>", .{abs});
        } else if (std.mem.endsWith(u8, lower, ".txt")) {
            var esc: std.ArrayList(u8) = .empty;
            for (markup) |ch| switch (ch) {
                '<' => try esc.appendSlice(sa, "&lt;"),
                '&' => try esc.appendSlice(sa, "&amp;"),
                else => try esc.append(sa, ch),
            };
            markup = try std.fmt.allocPrint(sa, "<html><head><title></title></head><body><pre>{s}</pre></body></html>", .{esc.items});
        }
        // XHTML by the look of it is held to XML's rules: a document that
        // is not well-formed shows an error and runs nothing, and one whose
        // root is not in the XHTML namespace is not HTML, so its <script>
        // is not a script (Acid3's test 80).
        var scripts_ok = true;
        if (looksXml(markup)) {
            if (!xmlWellFormed(sa, markup)) {
                markup = "<html><head><title>XML parse error</title></head><body><p>This page contains the following errors: XML parse error</p></body></html>";
                scripts_ok = false;
            } else if (xmlRootNamespace(markup)) |ns| {
                if (!std.mem.eql(u8, ns, "http://www.w3.org/1999/xhtml")) scripts_ok = false;
            }
        }
        // A sandbox without allow-same-origin: a unique opaque origin
        // (requests go as a document with none); without allow-scripts,
        // nothing runs.
        if (sb.on and !sb.same_origin) {
            origin = "null";
            slot = no_document_slot;
        }
        if (sb.on and !sb.scripts) scripts_ok = false;
        const name = if (is_iframe) (p.doc.getAttr(id, "name") orelse "") else "";
        const name_copy = try sa.dupe(u8, name);
        const idx = try p.newDocument(markup, true, .{ .doc = owner_doc, .id = id }, abs);
        {
            const e = &p.docs.items[idx];
            const da = e.arena.?.allocator();
            e.origin = try da.dupe(u8, origin);
            e.referrer = try da.dupe(u8, referrer);
            e.name = try da.dupe(u8, name_copy);
            e.slot = slot;
            e.own_slot = own_slot;
            e.sandbox = sb;
            e.scripts_off = !scripts_ok;
        }
        // Its own realm, and its scripts run in it.
        p.realmFor(idx, .{ .doc = owner_doc, .id = id }) catch |e| p.reportError(e, "a frame's realm");
        p.defineFrameIndex(owner_doc) catch {};
        if (scripts_ok) p.runScriptsIn(idx) else {
            p.loadParserFramesIn(idx);
            p.docs.items[idx].ready = .complete;
        }
        p.switchTo(owner_doc);
        return idx;
    }

    /// The page's frame slots (`wire.Req.doc`): 1..14, taken by a frame
    /// the host navigated, freed when it goes.
    fn takeFrameSlot(p: *Page) u4 {
        var s: u5 = 1;
        while (s <= max_frame_slots) : (s += 1) {
            const bit = @as(u16, 1) << @intCast(s);
            if (p.frame_slots & bit == 0) {
                p.frame_slots |= bit;
                return @intCast(s);
            }
        }
        return 0;
    }

    fn freeFrameSlot(p: *Page, s: u4) void {
        if (s == 0 or s == no_document_slot) return;
        p.frame_slots &= ~(@as(u16, 1) << s);
    }

    /// The URL a node of the current document resolves against: a
    /// frame's document's own; a document a script made (a DOMParser's)
    /// has its maker's realm's document's, as it is now (WPT's
    /// DOMParser tests push a state and read `document.URL`).
    fn nodeBase(p: *const Page) []const u8 {
        if (p.cur != 0 and p.cur < p.docs.items.len and p.docs.items[p.cur].owner != null) return p.docs.items[p.cur].url;
        return p.docUrlOf(p.realmDocument());
    }

    /// The URL of document `i` (the page's own is `url`).
    fn docUrlOf(p: *const Page, i: u32) []const u8 {
        return if (i == 0 or i >= p.docs.items.len) p.url else p.docs.items[i].url;
    }

    /// Document `i`'s origin, serialized ("null" for an opaque one).
    fn originOf(p: *Page, i: u32) []const u8 {
        if (i != 0 and i < p.docs.items.len and p.docs.items[i].origin.len > 0) return p.docs.items[i].origin;
        if (p.top_origin_len == 0 or !std.mem.eql(u8, p.top_origin_for[0..@min(p.top_origin_for_len, p.top_origin_for.len)], p.url[0..@min(p.url.len, p.top_origin_for.len)])) p.computeTopOrigin();
        return p.top_origin[0..p.top_origin_len];
    }

    fn computeTopOrigin(p: *Page) void {
        var fba_buf: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
        const o = originText(fba.allocator(), p.url);
        const n = @min(o.len, p.top_origin.len);
        @memcpy(p.top_origin[0..n], o[0..n]);
        p.top_origin_len = n;
        const m = @min(p.url.len, p.top_origin_for.len);
        @memcpy(p.top_origin_for[0..m], p.url[0..m]);
        p.top_origin_for_len = p.url.len;
    }

    /// HTML §7.1.1 "same origin": tuple origins equal; an opaque origin
    /// only with itself (the same document here).
    fn sameOriginDocs(p: *Page, a: u32, b: u32) bool {
        if (a == b) return true;
        const oa = p.originOf(a);
        const ob = p.originOf(b);
        if (std.mem.eql(u8, oa, "null") or std.mem.eql(u8, ob, "null")) return false;
        return std.mem.eql(u8, oa, ob);
    }

    /// The document whose realm called the running native (HTML's
    /// incumbent settings object, near enough): the viewer for the
    /// same-origin checks.
    fn incumbent(p: *Page) u32 {
        if (p.vm.native_caller) |r| return @intCast(r.tag);
        return p.realmDocument();
    }

    /// Which of the page's documents a request made now is for, as the
    /// host numbers them (`wire.Req.doc`): the running realm's frame,
    /// or 0 for the page's own. A torn-down frame's left-over code asks
    /// as a document with none (`no_document_slot`: no origin, no
    /// cookies at the host).
    pub fn requestDoc(p: *const Page) u4 {
        const d = p.realmDocument();
        if (d == 0 or d >= p.docs.items.len) return 0;
        const e = &p.docs.items[d];
        if (e.gone) return no_document_slot;
        return e.slot;
    }

    /// The window document `i` has, as document `viewer` may see it: its
    /// global when they are of one origin, else the cross-origin
    /// WindowProxy (HTML §7.2.3: only `postMessage`, `location`'s
    /// setter, `close`, `closed`, `focus`, `blur`, `frames`, `length`,
    /// `top`, `parent`, `opener`, `self` and `window`; anything else is a
    /// SecurityError), made once per (viewer, target) in the viewer's
    /// realm so `===` holds. Null for a document that is gone.
    fn windowFor(p: *Page, viewer: u32, target: u32) Error!Value {
        if (target >= p.docs.items.len) return Value.null_;
        if (target != 0 and (p.docs.items[target].gone or p.docs.items[target].realm == null)) return Value.null_;
        if (p.sameOriginDocs(viewer, target)) return p.viewOf(target);
        // How the script came by it (`xo_how`, set by the getter that
        // hands it out), for the log line of a read it is refused.
        const how = p.xo_how;
        p.xo_how = "";
        for (p.xo.items) |*e| if (e.viewer == viewer and e.target == target) {
            if (how.len > 0) e.how = how;
            return e.proxy;
        };
        const make = p.docs.items[viewer].xo_make;
        if (!make.isObject()) return Value.null_;
        const vm = p.vm;
        const saved_realm = vm.realm;
        defer vm.switchRealm(saved_realm);
        if (viewer == 0) vm.switchRealm(vm.realms.items[0]) else if (p.docs.items[viewer].realm) |r| vm.switchRealm(r);
        const proxy = try vm.callRooted(make, Value.undefined_, &.{Value.fromInt(@intCast(target))});
        try p.xo.append(p.a, .{ .viewer = viewer, .target = target, .proxy = proxy, .how = if (how.len > 0) how else "a window reference" });
        return proxy;
    }

    /// The document whose window global `v` is, if any.
    fn docOfGlobal(p: *Page, v: Value) ?u32 {
        if (!v.isObject()) return null;
        const o = Vm.asObject(v);
        if (o == p.vm.globalOf(p.vm.realms.items[0])) return 0;
        for (p.docs.items, 0..) |d, i| if (d.realm) |r| if (!d.gone and p.vm.globalOf(r) == o) return @intCast(i);
        return null;
    }

    /// The parent document of frame document `i` (itself for the top).
    fn parentDoc(p: *const Page, i: u32) u32 {
        if (i == 0 or i >= p.docs.items.len) return 0;
        const o = p.docs.items[i].owner orelse return 0;
        return o.doc;
    }

    /// Document `i`'s live child frames, the `k`th in creation order (the
    /// window's indexed access, `frames[k]`); null past the last.
    fn childFrame(p: *const Page, i: u32, k: u32) ?u32 {
        var n: u32 = 0;
        for (p.docs.items, 0..) |d, j| if (d.owner) |o| if (o.doc == i and !d.gone and d.realm != null) {
            if (n == k) return @intCast(j);
            n += 1;
        };
        return null;
    }

    fn childCount(p: *const Page, i: u32) u32 {
        var n: u32 = 0;
        for (p.docs.items) |d| if (d.owner) |o| if (o.doc == i and !d.gone and d.realm != null) {
            n += 1;
        };
        return n;
    }

    /// `window[k]` for each of a window's frames: an accessor on its
    /// global, added as frames come (the global is an ordinary object).
    fn defineFrameIndex(p: *Page, owner_doc: u32) Error!void {
        const vm = p.vm;
        const n = p.childCount(owner_doc);
        if (n == 0) return;
        const g: *Object = if (owner_doc == 0) vm.globalOf(vm.realms.items[0]) else if (p.docs.items[owner_doc].realm) |r| vm.globalOf(r) else return;
        const saved_realm = vm.realm;
        defer vm.switchRealm(saved_realm);
        if (owner_doc == 0) vm.switchRealm(vm.realms.items[0]) else vm.switchRealm(p.docs.items[owner_doc].realm.?);
        var k: u32 = 0;
        while (k < n) : (k += 1) {
            const ik: Key = .{ .index = k };
            if (try vm.objects.getOwn(g, ik) != null) continue;
            const getter = try vm.newNative("get frame", 0, windowIndexGet, Value.fromInt(@intCast(k)));
            try vm.defineAccessor(g, ik, getter, null, .{ .enumerable = false, .configurable = true });
        }
    }

    /// Frames whose element left its document are torn down (HTML
    /// §7.3.1.3 "destroy a child navigable": the element removed): their
    /// documents, timers, messages and realm go. Cheap when there are
    /// none; called on each removal and each turn of the loop.
    fn sweepFrames(p: *Page) void {
        if (p.live_frames == 0) return;
        var i: usize = 1;
        while (i < p.docs.items.len) : (i += 1) {
            const d = p.docs.items[i];
            if (d.gone or d.realm == null) continue;
            const o = d.owner orelse continue;
            const od = p.docs.items[o.doc];
            if (od.gone or o.id >= od.doc.nodes.len or !od.doc.isConnected(o.id)) p.tearDownFrame(@intCast(i));
        }
    }

    fn tearDownFrame(p: *Page, di: u32) void {
        const e = &p.docs.items[di];
        if (e.gone) return;
        e.gone = true;
        if (p.live_frames > 0) p.live_frames -= 1;
        p.freeFrameSlot(e.own_slot);
        e.own_slot = 0;
        const r = e.realm;
        // Its frames first.
        for (p.docs.items, 0..) |d, j| if (d.owner) |o| if (o.doc == di and !d.gone) p.tearDownFrame(@intCast(j));
        // Its timers and animation frames, by the realm of their callback.
        if (r) |realm_p| {
            var k: usize = 0;
            while (k < p.timers.items.len) {
                const t = p.timers.items[k];
                if (funcRealm(t.func) == realm_p) {
                    _ = p.timers.orderedRemove(k);
                    continue;
                }
                k += 1;
            }
            var q: usize = 0;
            while (q < p.posted.items.len) {
                if (funcRealm(p.posted.items[q]) == realm_p) {
                    _ = p.posted.orderedRemove(q);
                    continue;
                }
                q += 1;
            }
        }
        // Messages to it, and the cross-origin views it had or was.
        var m: usize = 0;
        while (m < p.messages.items.len) {
            if (p.messages.items[m].target == di or p.messages.items[m].source == di) {
                p.a.free(p.messages.items[m].origin);
                _ = p.messages.orderedRemove(m);
                continue;
            }
            m += 1;
        }
        var x: usize = 0;
        while (x < p.xo.items.len) {
            if (p.xo.items[x].viewer == di or p.xo.items[x].target == di) {
                _ = p.xo.orderedRemove(x);
                continue;
            }
            x += 1;
        }
        var s: usize = 0;
        while (s < p.pending_scripts.items.len) {
            if (p.pending_scripts.items[s].doc == di) {
                _ = p.pending_scripts.orderedRemove(s);
                continue;
            }
            s += 1;
        }
        var l: usize = 0;
        while (l < p.pending_loads.items.len) {
            if (p.pending_loads.items[l].doc == di) {
                _ = p.pending_loads.orderedRemove(l);
                continue;
            }
            l += 1;
        }
        var n: usize = 0;
        while (n < p.frame_navs.items.len) {
            if (p.frame_navs.items[n].doc == di) {
                p.a.free(p.frame_navs.items[n].url);
                if (p.frame_navs.items[n].body) |b| p.a.free(b);
                _ = p.frame_navs.orderedRemove(n);
                continue;
            }
            n += 1;
        }
        e.loc = Value.undefined_;
        e.xo_make = Value.undefined_;
        e.dom_exc = Value.undefined_;
        e.msg_clone = Value.undefined_;
        e.msg_deliver = Value.undefined_;
        e.hist_state = Value.null_;
        if (e.ifaces) |t| p.a.destroy(t);
        e.ifaces = null;
        e.realm = null;
        if (r) |realm_p| p.vm.dropRealm(realm_p);
        p.frames_torn += 1;
        p.torn_pending = true;
    }

    /// A frame's navigation (`location.href = …` in it, or of it from a
    /// window that may): the frame's document is replaced by a new one
    /// from `abs`, from the loop's next turn, and its element hears
    /// `load` again.
    fn queueFrameNav(p: *Page, di: u32, abs: []const u8) Error!void {
        if (di == 0 or di >= p.docs.items.len or p.docs.items[di].gone) return;
        try p.frame_navs.append(p.a, .{ .doc = di, .url = try p.a.dupe(u8, abs) });
    }

    /// A frame's form posted (`method=post`, form-urlencoded): the frame
    /// navigated to `abs` with `body` from the loop's next turn, the host
    /// asked for a POST (`frame_nav_body` around its `frame_load`).
    fn queueFramePost(p: *Page, di: u32, abs: []const u8, body: []const u8) Error!void {
        if (di == 0 or di >= p.docs.items.len or p.docs.items[di].gone) return;
        const u = try p.a.dupe(u8, abs);
        errdefer p.a.free(u);
        try p.frame_navs.append(p.a, .{ .doc = di, .url = u, .body = try p.a.dupe(u8, body) });
    }

    fn runFrameNav(p: *Page, nav: FrameNav) void {
        defer p.a.free(nav.url);
        defer if (nav.body) |b| p.a.free(b);
        if (nav.doc >= p.docs.items.len or p.docs.items[nav.doc].gone) return;
        const o = p.docs.items[nav.doc].owner orelse return;
        p.tearDownFrame(nav.doc);
        p.frame_nav_body = nav.body;
        _ = p.loadFrame(o.doc, o.id, nav.url) catch |e| p.reportError(e, "a frame's navigation");
        p.frame_nav_body = null;
        p.switchTo(o.doc);
        const target = p.wrapValue(o.id) catch return;
        p.task = .load_event;
        _ = p.fireSimple(target, "load", false, false);
        p.runJobs();
        p.resetDoc();
    }

    /// A message posted to document `target`'s window from document
    /// `source`'s (HTML §9.3.3 "window post message steps"): the target
    /// origin checked — "*" any, "/" the source's own, else an origin a
    /// mismatch of which drops the message silently — and the data
    /// cloned into the target's realm now (a DataCloneError is the
    /// sender's), its transferred ports moved there; delivered as a task.
    fn postTo(p: *Page, target: u32, source: u32, args: []const Value) Error!Value {
        const vm = p.vm;
        if (target >= p.docs.items.len or (target != 0 and (p.docs.items[target].gone or p.docs.items[target].realm == null))) return Value.undefined_;
        var sc = Scratch.init(vm);
        defer sc.deinit();
        var target_origin: []const u8 = "/";
        var transfer = arg(args, 2);
        const opt = arg(args, 1);
        if (opt.isObject() and !vm.isCallable(opt)) {
            const t = try vm.get(Vm.asObject(opt), .{ .atom = try vm.atom("targetOrigin") }, opt);
            if (!t.isUndefined()) target_origin = try strArg(vm, t, sc.a());
            transfer = try vm.get(Vm.asObject(opt), .{ .atom = try vm.atom("transfer") }, opt);
        } else if (!opt.isUndefined()) target_origin = try strArg(vm, opt, sc.a());
        const want: []const u8 = if (std.mem.eql(u8, target_origin, "/")) p.originOf(source) else if (std.mem.eql(u8, target_origin, "*")) "*" else blk: {
            const u = url.parse(sc.a(), target_origin, null) catch return throwDom(vm, .SyntaxError, "postMessage: the target origin is not a URL");
            break :blk try u.origin(sc.a());
        };
        if (!std.mem.eql(u8, want, "*") and !std.mem.eql(u8, want, p.originOf(target))) return Value.undefined_;
        const clone = p.docs.items[target].msg_clone;
        if (!clone.isObject()) return Value.undefined_;
        const saved_realm = vm.realm;
        if (target == 0) vm.switchRealm(vm.realms.items[0]) else vm.switchRealm(p.docs.items[target].realm.?);
        const pair_v = vm.callRooted(clone, Value.undefined_, &.{ arg(args, 0), transfer }) catch |e| {
            vm.switchRealm(saved_realm);
            return e;
        };
        vm.switchRealm(saved_realm);
        if (!pair_v.isObject()) return Value.undefined_;
        const pair = Vm.asObject(pair_v);
        const data = try vm.get(pair, .{ .index = 0 }, pair_v);
        const ports = try vm.get(pair, .{ .index = 1 }, pair_v);
        // A task of the posted message task source (HTML §9.3.3 step 8),
        // in order with a MessagePort's and `__postTask`'s: a native that
        // delivers message `id` goes on the same queue.
        p.next_msg += 1;
        const id = p.next_msg;
        const f = try vm.newNative("deliverMessage", 0, deliverQueuedMessage, Value.fromInt(@intCast(id & 0x3fff_ffff)));
        try p.messages.append(p.a, .{ .id = @intCast(id & 0x3fff_ffff), .target = target, .source = source, .data = data, .ports = ports, .origin = try p.a.dupe(u8, p.originOf(source)) });
        try p.posted.append(p.a, f.asValue());
        return Value.undefined_;
    }

    /// One posted window message, delivered: a `message` event at the
    /// target's window with the sender's origin, a window of the sender's
    /// as the target may see it, and the ports.
    fn deliverMessage(p: *Page, m: Message) void {
        defer p.a.free(m.origin);
        if (m.target >= p.docs.items.len) return;
        const e = p.docs.items[m.target];
        if (m.target != 0 and (e.gone or e.realm == null)) return;
        const deliver = e.msg_deliver;
        if (!deliver.isObject()) return;
        const vm = p.vm;
        const mark = vm.heap.tempMark();
        defer vm.heap.tempRelease(mark);
        if (m.data.isCell()) vm.heap.tempPush(m.data.asCell());
        if (m.ports.isCell()) vm.heap.tempPush(m.ports.asCell());
        p.xo_how = "a message event's source";
        const src = p.windowFor(m.target, m.source) catch Value.null_;
        if (src.isCell()) vm.heap.tempPush(src.asCell());
        const origin = vm.str(m.origin) catch return;
        if (origin.isCell()) vm.heap.tempPush(origin.asCell());
        const saved_realm = vm.realm;
        defer vm.switchRealm(saved_realm);
        if (m.target == 0) vm.switchRealm(vm.realms.items[0]) else vm.switchRealm(e.realm.?);
        p.switchTo(m.target);
        p.task = .message;
        _ = vm.callRooted(deliver, Value.undefined_, &.{ m.data, origin, src, m.ports }) catch |err| p.reportError(err, "a window's message");
        p.runJobs();
        p.resetDoc();
    }

    /// A navigation of document `target`'s window asked by document
    /// `viewer` (its `location` set, from inside or from a window that
    /// may): `raw` resolved against the viewer's URL. A frame's is
    /// queued; the top's, from a frame of another origin or a sandbox
    /// without `allow-top-navigation`, is refused (browsers block a
    /// cross-origin frame's top navigation without the user's gesture,
    /// and the engine has none to give).
    fn navigateOther(p: *Page, viewer: u32, target: u32, raw: []const u8) Error!void {
        var scratch = std.heap.ArenaAllocator.init(p.a);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const base = url.parse(sa, p.docUrlOf(viewer), null) catch null;
        const u = url.parse(sa, raw, if (base) |*b| b else null) catch return p.vm.throwError(.SyntaxError, "not a valid URL");
        const abs = try u.href(sa);
        if (target == 0) {
            if (viewer == 0) return p.navigateTo(raw);
            const sb = p.docs.items[viewer].sandbox;
            if ((sb.on and !sb.top_nav) or !p.sameOriginDocs(viewer, 0)) {
                p.logf(.warn, "frame: a frame of {s} may not navigate the page (to {s})", .{ p.originOf(viewer), abs[0..@min(abs.len, 120)] });
                return;
            }
            return p.navigateTo(abs);
        }
        // A fragment of the same document is no navigation.
        const cur = p.docUrlOf(target);
        const here = cur[0 .. std.mem.indexOfScalar(u8, cur, '#') orelse cur.len];
        const there = abs[0 .. std.mem.indexOfScalar(u8, abs, '#') orelse abs.len];
        if (std.mem.eql(u8, here, there) and abs.len > there.len) return p.frameUrlChanged(target, abs);
        try p.queueFrameNav(target, abs);
    }

    /// A frame's URL changed within its document (a fragment,
    /// `pushState`): its `location` follows; a fragment fires
    /// `hashchange` at its window.
    fn frameUrlChanged(p: *Page, di: u32, next: []const u8) Error!void {
        const e = &p.docs.items[di];
        if (e.gone) return;
        const old = e.url;
        const da = e.arena.?.allocator();
        e.url = try da.dupe(u8, next);
        if (e.loc.isObject()) try p.fillLocationFor(Vm.asObject(e.loc), e.url, di);
        const old_base = old[0 .. std.mem.indexOfScalar(u8, old, '#') orelse old.len];
        const new_base = next[0 .. std.mem.indexOfScalar(u8, next, '#') orelse next.len];
        if (std.mem.eql(u8, old_base, new_base) and !std.mem.eql(u8, old, next) and std.mem.indexOfScalar(u8, next, '#') != null) {
            if (e.realm) |r| {
                const saved = p.vm.realm;
                defer p.vm.switchRealm(saved);
                p.vm.switchRealm(r);
                _ = p.fireSimple(p.vm.global.asValue(), "hashchange", false, false);
            }
        }
    }

    /// A document's `defaultView`: the window for the page's own, a
    /// window-like object for the others (their `document`, and
    /// `getComputedStyle`), made once.
    fn viewOf(p: *Page, i: u32) Error!Value {
        if (i == 0) return p.vm.globalOf(p.vm.realms.items[0]).asValue();
        if (p.docs.items[i].gone) return Value.null_;
        if (p.docs.items[i].realm) |r| return p.vm.globalOf(r).asValue();
        if (p.docs.items[i].view.isObject()) return p.docs.items[i].view;
        const vm = p.vm;
        const o = try vm.newObject();
        const saved = p.cur;
        p.switchTo(i);
        const docv = try p.wrapValue(dom.document_id);
        p.switchTo(saved);
        try vm.defineValue(o, "document", docv, .default);
        try vm.defineValue(o, "window", o.asValue(), .default);
        try vm.defineValue(o, "self", o.asValue(), .default);
        try vm.defineValue(o, "parent", vm.global.asValue(), .default);
        try vm.defineValue(o, "top", vm.global.asValue(), .default);
        _ = try vm.defineNative(o, "getComputedStyle", 1, getComputedStyle);
        _ = try vm.defineNative(o, "postMessage", 1, noopNative);
        p.docs.items[i].view = o.asValue();
        return o.asValue();
    }

    /// Whether the DOM changed since the last call (and forget it).
    pub fn takeDirty(p: *Page) bool {
        const d = p.dirty;
        p.dirty = false;
        if (d) {
            p.taken = p.change;
            p.taken_changes = p.changes;
            p.taken_unseen = p.unseen;
            p.change = .{};
            p.changes = 0;
            p.unseen = false;
            @memcpy(p.taken_invals[0..p.n_invals], p.invals[0..p.n_invals]);
            p.n_taken_invals = p.n_invals;
            p.taken_invals_all = p.invals_all;
            p.n_invals = 0;
            p.invals_all = false;
        }
        return d;
    }

    /// The changes the last dirty `takeDirty` took, as records for a
    /// restyle (`web.invalidate.mark`); null when there were too many
    /// to keep (restyle everything).
    pub fn takenChanges(p: *const Page) ?[]const invalidate.Change {
        if (p.taken_invals_all) return null;
        return p.taken_invals[0..p.n_taken_invals];
    }

    fn record(p: *Page, c: invalidate.Change) void {
        if (p.invals_all) return;
        if (p.n_invals == max_invals) {
            p.invals_all = true;
            return;
        }
        p.invals[p.n_invals] = c;
        p.n_invals += 1;
    }

    /// The last dirty `takeDirty` took, said for a log line: its first
    /// change and how many there were.
    pub fn describeTaken(p: *const Page, buf: []u8) []const u8 {
        var one: [200]u8 = undefined;
        const first = p.taken.describe(p.main_doc, &one);
        if (p.taken_changes <= 1) return std.fmt.bufPrint(buf, "{s}", .{first}) catch buf[0..0];
        return std.fmt.bufPrint(buf, "{s} (and {d} changes more)", .{ first, p.taken_changes - 1 }) catch buf[0..0];
    }

    /// A rendering opportunity's observer step (HTML's "update the
    /// rendering": the resize observers' loop, then the intersection
    /// observations, whose entries a task delivers). The host calls it
    /// once its layout is current, after a layout, a scroll or a resize,
    /// when `observing`; it lays nothing out unless a resize observer's
    /// callback changed the document.
    pub fn updateObservers(p: *Page) void {
        p.resetDoc();
        const task_was = p.task;
        defer p.task = task_was;
        p.task = .observers;
        observers.update(p) catch |e| p.reportError(e, "the observers' update");
        p.runJobs();
    }

    /// Some observer has a target.
    pub fn observing(p: *const Page) bool {
        return p.obs.active;
    }

    /// An `observe` since the last update: the next rendering opportunity
    /// must update even if nothing was laid out or scrolled.
    pub fn observersWanted(p: *const Page) bool {
        return p.obs.active and p.obs.want;
    }

    /// Whether a stylesheet changed since the last call (and forget it).
    pub fn takeSheetsDirty(p: *Page) bool {
        const d = p.sheets_dirty;
        p.sheets_dirty = false;
        return d;
    }

    /// The frames, pictures and stylesheet links in a subtree about to
    /// be inserted get a `load` event from the loop's next turn.
    fn scheduleLoads(p: *Page, id: NodeId) void {
        var w = p.doc.walk(id);
        var cur: ?NodeId = if (p.doc.get(id).kind == .element) id else null;
        while (true) {
            const n = cur orelse (w.next() orelse break);
            cur = null;
            if (p.doc.isHtml(n, "iframe") or p.doc.isHtml(n, "object") or p.doc.isHtml(n, "frame") or p.doc.isHtml(n, "img") or p.doc.isHtml(n, "link")) {
                p.pending_loads.append(p.a, .{ .doc = p.cur, .id = n }) catch {};
            }
        }
    }

    /// Whether `id` is, or holds, a stylesheet element.
    fn touchesSheets(p: *Page, id: NodeId) bool {
        // Shadow trees too: a component's `<style>`, and the sheets its
        // shadow root adopted, style the document once it is in it.
        var w = p.doc.shadowWalk(id);
        while (w.next()) |n| {
            if (isSheetElement(p, n) or p.doc.isHtml(n, "style")) return true;
            if (p.doc.isShadowRoot(n)) for (p.doc.adopted.items) |ad| if (ad.scope == n) return true;
        }
        return false;
    }

    pub fn now(p: *Page) f64 {
        return if (p.vm.host_now) |f| f() else p.fake_now;
    }

    // ------------------------------------------------------- install

    fn installInterfaces(p: *Page) Error!void {
        const vm = p.vm;
        @setEvalBranchQuota(100_000);
        inline for (interfaces, 0..) |iface, k| {
            const parent_proto: Value = if (iface.parent) |pn| p.protosOf()[ifaceIndex(pn)].asValue() else vm.intrinsics.object_prototype.asValue();
            const proto = try vm.objects.create(parent_proto, .ordinary, 0);
            p.protosOf()[k] = proto;
            const ctor = try vm.newNativeNamed(try vm.str(iface.name), 0, construct, Value.fromInt(@intCast(k)), true);
            p.ctorsOf()[k] = ctor;
            if (iface.parent) |pn| _ = try vm.setPrototypeOf(ctor, p.ctorsOf()[ifaceIndex(pn)].asValue());
            try vm.defineValue(ctor, "prototype", proto.asValue(), .frozen);
            try vm.defineValue(proto, "constructor", ctor.asValue(), .hidden);
            try vm.defineValue(vm.global, iface.name, ctor.asValue(), .hidden);
            inline for (iface.methods) |m| _ = try vm.defineNative(proto, m.name, m.len, m.f);
            inline for (iface.attrs) |at| {
                const g = try vm.newNativeNamed(try vm.str("get " ++ at.name), 0, at.get, Value.undefined_, false);
                const s: ?*Object = if (at.set) |sf| try vm.newNativeNamed(try vm.str("set " ++ at.name), 1, sf, Value.undefined_, false) else null;
                try vm.defineAccessor(proto, .{ .atom = try vm.atom(at.name) }, g, s, .{ .enumerable = true, .configurable = true });
            }
            inline for (iface.consts) |c| {
                try vm.defineValue(ctor, c.name, Value.fromInt(c.value), .frozen);
                try vm.defineValue(proto, c.name, Value.fromInt(c.value), .frozen);
            }
            _ = try vm.objects.defineOwn(proto, .{ .symbol = vm.symbols.to_string_tag }, try vm.str(iface.name), .{ .writable = false, .enumerable = false, .configurable = true });
        }
        try p.installHandlerAttributes();
    }

    /// The event handler IDL attributes (HTML §8.1.8.1,
    /// GlobalEventHandlers) on HTMLElement, SVGElement and Document: an
    /// accessor reading null until a script sets one, when the value
    /// becomes the object's own property, where dispatch looks for it
    /// (`invokeHandlerAttribute`). A library asks `'onclick' in el` to
    /// learn an event's name (Preact lowercases `onClick` only when it
    /// is), or `'onhashchange' in window` to choose its router.
    fn installHandlerAttributes(p: *Page) Error!void {
        const vm = p.vm;
        const protos = [_]*Object{ p.protosOf()[I.html_element], p.protosOf()[I.svg_element], p.protosOf()[I.document] };
        inline for (global_handlers) |name| {
            const atom_key: Key = .{ .atom = try vm.atom("on" ++ name) };
            const g = try vm.newNativeNamed(try vm.str("get on" ++ name), 0, getNull, Value.undefined_, false);
            const s = try vm.newNativeNamed(try vm.str("set on" ++ name), 1, setHandlerAttribute, try vm.str("on" ++ name), false);
            for (protos) |proto| try vm.defineAccessor(proto, atom_key, g, s, .{ .enumerable = true, .configurable = true });
        }
    }

    fn installWindow(p: *Page, frame_owner: ?FrameOwner) Error!void {
        const vm = p.vm;
        const g = vm.global;
        // The window is the global: an EventTarget with the Window's
        // members on it.
        _ = try vm.setPrototypeOf(g, p.protosOf()[I.event_target].asValue());
        try vm.defineValue(g, "window", g.asValue(), .hidden);
        try vm.defineValue(g, "self", g.asValue(), .hidden);
        try vm.defineValue(g, "frames", g.asValue(), .hidden);
        const docv = try p.wrap(dom.document_id);
        try vm.defineValue(g, "document", docv.asValue(), .hidden);
        if (frame_owner) |fo| {
            // A frame's window: its parent is the owner document's window,
            // its top the page's, and it knows its element.
            const cur = p.cur;
            _ = fo;
            // `parent`, `top` and `frameElement` as the caller may see
            // them (a cross-origin caller gets a cross-origin window, and
            // no element).
            try vm.defineGetter(g, "parent", windowParentGet);
            try vm.defineGetter(g, "top", windowTopGet);
            try vm.defineGetter(g, "frameElement", frameElementGet);
            const loc = try vm.newObject();
            p.docs.items[cur].loc = loc.asValue();
            try p.fillLocationFor(loc, p.docs.items[cur].url, cur);
            try vm.defineValue(g, "location", loc.asValue(), .hidden);
            try vm.defineValue(g, "name", try vm.str(p.docs.items[cur].name), .default);
        } else {
            try vm.defineValue(g, "parent", g.asValue(), .hidden);
            try vm.defineValue(g, "top", g.asValue(), .hidden);
            p.document_obj = docv;
            p.location_obj = try vm.newObject();
            try p.fillLocation();
            try vm.defineValue(g, "location", p.location_obj.asValue(), .hidden);
        }
        // Every window: its frames' count, its messages, and what the
        // cross-origin windows its realm makes ask (`xoGet`).
        {
            const lg = try vm.newNative("get length", 0, windowLength, Value.undefined_);
            const ls = try vm.newNative("set length", 1, windowLengthSet, Value.undefined_);
            try vm.defineAccessor(g, .{ .atom = try vm.atom("length") }, lg, ls, .{ .enumerable = true, .configurable = true });
        }
        _ = try vm.defineNative(g, "postMessage", 1, windowPostMessage);
        try vm.defineGetter(g, "closed", windowClosed);
        try vm.defineValue(g, "opener", Value.null_, .default);
        _ = try vm.defineNative(g, "__xoGet", 4, xoGet);
        _ = try vm.defineNative(g, "__xoSet", 3, xoSet);
        _ = try vm.defineNative(g, "__xoKeys", 1, xoKeys);
        _ = try vm.defineNative(g, "__xoDeny", 1, xoDeny);
        const nav = try vm.newObject();
        if (frame_owner == null) p.navigator_obj = nav;
        try vm.defineValue(nav, "userAgent", try vm.str(@import("agent.zig").user_agent), .default);
        try vm.defineValue(nav, "language", try vm.str("en"), .default);
        try vm.defineValue(nav, "languages", (try vm.arrayFromList(&.{try vm.str("en")})).asValue(), .default);
        try vm.defineValue(nav, "platform", try vm.str("moss"), .default);
        try vm.defineValue(nav, "onLine", Value.true_, .default);
        // Whether the host keeps cookies at all (Settings may block them).
        var ce_buf: [16]u8 = undefined;
        const ce = if (p.host.storage) |f| f(p.host.ctx, .cookie_enabled, false, "", "", &ce_buf) else StorageResult.none;
        try vm.defineValue(nav, "cookieEnabled", Value.fromBool(ce == .count and ce.count != 0), .default);
        try vm.defineValue(g, "navigator", nav.asValue(), .hidden);
        const console = try vm.newObject();
        _ = try vm.defineNative(console, "log", 0, consoleLog);
        _ = try vm.defineNative(console, "info", 0, consoleLog);
        _ = try vm.defineNative(console, "debug", 0, consoleLog);
        _ = try vm.defineNative(console, "trace", 0, consoleLog);
        _ = try vm.defineNative(console, "warn", 0, consoleWarn);
        _ = try vm.defineNative(console, "error", 0, consoleError);
        _ = try vm.defineNative(console, "assert", 0, consoleAssert);
        _ = try vm.defineNative(console, "group", 0, noopNative);
        _ = try vm.defineNative(console, "groupEnd", 0, noopNative);
        _ = try vm.defineNative(console, "time", 0, noopNative);
        _ = try vm.defineNative(console, "timeEnd", 0, noopNative);
        try vm.defineValue(g, "console", console.asValue(), .hidden);
        _ = try vm.defineNative(g, "setTimeout", 1, setTimeout);
        _ = try vm.defineNative(g, "setInterval", 1, setInterval);
        _ = try vm.defineNative(g, "clearTimeout", 1, clearTimer);
        _ = try vm.defineNative(g, "clearInterval", 1, clearTimer);
        _ = try vm.defineNative(g, "requestAnimationFrame", 1, requestAnimationFrame);
        _ = try vm.defineNative(g, "cancelAnimationFrame", 1, clearTimer);
        _ = try vm.defineNative(g, "queueMicrotask", 1, queueMicrotask);
        _ = try vm.defineNative(g, "reportError", 1, reportErrorNative);
        _ = try vm.defineNative(g, "alert", 0, alert);
        _ = try vm.defineNative(g, "confirm", 0, confirmNative);
        _ = try vm.defineNative(g, "prompt", 0, promptNative);
        _ = try vm.defineNative(g, "getComputedStyle", 1, getComputedStyle);
        _ = try vm.defineNative(g, "__fetch", 3, fetchNative);
        _ = try vm.defineNative(g, "__netStart", 5, netStartNative);
        _ = try vm.defineNative(g, "__cookie", 0, cookieGetNative);
        _ = try vm.defineNative(g, "__cookieSet", 1, cookieSetNative);
        _ = try vm.defineNative(g, "__storageUsage", 0, storageUsageNative);
        _ = try vm.defineNative(g, "__netAbort", 1, netAbortNative);
        _ = try vm.defineNative(g, "__netWait", 1, netWaitNative);
        _ = try vm.defineNative(g, "__netNote", 2, netNoteNative);
        // History's members are its prototype's (HTML §7.4.2), as a
        // browser has them: a navigation polyfill reads `state`'s
        // accessor off `History.prototype` to keep the original while it
        // redefines the object's own, and with the accessor on the object
        // its getter called itself until the stack ran out (a site's
        // polyfill, 2026-12-18).
        const hist_proto = try vm.newObject();
        _ = try vm.defineNative(hist_proto, "pushState", 2, historyPushState);
        _ = try vm.defineNative(hist_proto, "replaceState", 2, historyReplaceState);
        _ = try vm.defineNative(hist_proto, "back", 0, historyBack);
        _ = try vm.defineNative(hist_proto, "forward", 0, historyForward);
        _ = try vm.defineNative(hist_proto, "go", 0, historyGoNative);
        try vm.defineGetter(hist_proto, "length", historyLength);
        try vm.defineGetter(hist_proto, "state", historyState);
        const hist = try vm.objects.create(hist_proto.asValue(), .ordinary, 0);
        try vm.defineValue(hist, "scrollRestoration", try vm.str("auto"), .default);
        try vm.defineValue(g, "history", hist.asValue(), .hidden);
        const local = try vm.objects.create(p.protosOf()[I.storage].asValue(), .dom, @sizeOf(Slot));
        local.internal(Slot).* = .{ .kind = slot_storage, .id = 0, .flags = 0 };
        try vm.defineValue(g, "localStorage", local.asValue(), .hidden);
        const session = try vm.objects.create(p.protosOf()[I.storage].asValue(), .dom, @sizeOf(Slot));
        session.internal(Slot).* = .{ .kind = slot_storage, .id = 0, .flags = storage_session };
        try vm.defineValue(g, "sessionStorage", session.asValue(), .hidden);
        if (frame_owner == null) p.deliver_fn = (try vm.newNative("deliverMutations", 0, deliverMutations, Value.undefined_)).asValue();
        if (frame_owner == null) p.slot_fn = (try vm.newNative("signalSlotChanges", 0, signalSlotChanges, Value.undefined_)).asValue();
        // Named access (`localStorage.foo`) through a Proxy over each store,
        // made by the engine's own Proxy: the bindings have no exotic
        // objects, the language has.
        if (frame_owner == null) p.stamp(1);
        p.runSource(named_storage_source, "the storage proxies");
        p.runSource(live_rules_source, "the live rule lists");
        if (frame_owner == null) p.stamp(2);
        // The platform's smaller APIs, in JavaScript (`script_prelude.zig`),
        // over three natives: the URL parser, the clock, the current script.
        if (frame_owner == null) try ceInstall(p);
        // The observers read the page's layout: the page's window has
        // them; a frame's (not laid out) keeps the prelude's stand-ins.
        if (frame_owner == null) try observers.install(p);
        _ = try vm.defineNative(g, "__urlParse", 2, urlParseNative);
        _ = try vm.defineNative(g, "__perfNow", 0, perfNowNative);
        _ = try vm.defineNative(g, "__postTask", 1, postTaskNative);
        // The page's own window offers its idle time to `requestIdleCallback`
        // (`runIdle`); a frame's keeps the prelude's timer stand-in.
        if (frame_owner == null) _ = try vm.defineNative(g, "__idleWant", 0, idleWantNative);
        _ = try vm.defineNative(g, "__currentScript", 0, currentScriptNative);
        _ = try vm.defineNative(g, "__parseHTMLUnsafe", 1, parseHTMLUnsafeNative);
        _ = try vm.defineNative(g, "__lazy", 1, lazyNative);
        _ = try vm.defineNative(g, "__attrs", 1, attrsNative);
        _ = try vm.defineNative(g, "__cssSupports", 2, cssSupportsNative);
        _ = try vm.defineNative(g, "__flate", 3, flateNative);
        _ = try vm.defineNative(g, "__utf8", 2, utf8Native);
        _ = try vm.defineNative(g, "__u8", 1, u8Native);
        _ = try vm.defineNative(g, "__utf8enc", 1, utf8EncNative);
        _ = try vm.defineNative(g, "__utf8tail", 1, utf8TailNative);
        _ = try vm.defineNative(g, "__digest", 2, digestNative);
        _ = try vm.defineNative(g, "__mediaMatches", 1, mediaMatchesNative);
        p.runSource(comptime lazy.minified(@import("script_prelude.zig").source), "the web APIs prelude");
        try p.takePreludeHooks();
        if (frame_owner == null) p.stamp(3);
        if (frame_owner == null) p.scripts_run = 0; // the page's own count starts at its scripts
        try p.installDomException();
        _ = try vm.defineNative(g, "open", 0, windowOpen);
        _ = try vm.defineNative(g, "close", 0, noopNative);
        _ = try vm.defineNative(g, "focus", 0, noopNative);
        _ = try vm.defineNative(g, "blur", 0, noopNative);
        _ = try vm.defineNative(g, "scrollTo", 0, scrollToNative);
        _ = try vm.defineNative(g, "scroll", 0, scrollToNative);
        _ = try vm.defineNative(g, "scrollBy", 0, scrollByNative);
        // A frame's viewport is its element's size (its `width` and
        // `height`, else 300×150: frames are not laid out here); the
        // window's outer size is the viewport's (no chrome of its own).
        var vw_: u32 = p.viewport_w;
        var vh_: u32 = p.viewport_h;
        if (frame_owner) |fo| {
            const od = p.docs.items[fo.doc].doc;
            vw_ = if (od.getAttr(fo.id, "width")) |v| std.fmt.parseInt(u32, std.mem.trim(u8, v, " px"), 10) catch 300 else 300;
            vh_ = if (od.getAttr(fo.id, "height")) |v| std.fmt.parseInt(u32, std.mem.trim(u8, v, " px"), 10) catch 150 else 150;
        }
        if (frame_owner != null) {
            p.docs.items[p.cur].view_w = vw_;
            p.docs.items[p.cur].view_h = vh_;
            // Its observers wait for the host's first layout of it.
            if (p.host.frames) try vm.defineValue(g, "__frameLaid", Value.false_, .hidden);
        }
        try vm.defineValue(g, "innerWidth", Value.fromInt(@intCast(vw_)), .hidden);
        try vm.defineValue(g, "innerHeight", Value.fromInt(@intCast(vh_)), .hidden);
        try vm.defineValue(g, "outerWidth", Value.fromInt(@intCast(p.viewport_w)), .hidden);
        try vm.defineValue(g, "outerHeight", Value.fromInt(@intCast(p.viewport_h)), .hidden);
        inline for (.{ "screenX", "screenY", "screenLeft", "screenTop" }) |n| try vm.defineValue(g, n, Value.fromInt(0), .hidden);
        try vm.defineValue(g, "devicePixelRatio", Value.fromInt(1), .hidden);
        try vm.defineValue(g, "scrollX", Value.fromInt(0), .hidden);
        try vm.defineValue(g, "scrollY", Value.fromInt(0), .hidden);
        try vm.defineValue(g, "pageXOffset", Value.fromInt(0), .hidden);
        try vm.defineValue(g, "pageYOffset", Value.fromInt(0), .hidden);
        // The window's event handler attributes, null until set: its
        // own properties, where dispatch reads them.
        inline for (global_handlers ++ window_handlers) |name| try vm.defineValue(g, "on" ++ name, Value.null_, .hidden);
    }

    /// `DOMException`: an Error with a `name` and the legacy `code`, and
    /// the code constants on the constructor; `NodeFilter`'s constants.
    fn installDomException(p: *Page) Error!void {
        const vm = p.vm;
        const proto = try vm.objects.create(vm.intrinsics.error_prototype.asValue(), .ordinary, 0);
        const ctor = try vm.newNativeNamed(try vm.str("DOMException"), 0, domExceptionCtor, Value.undefined_, true);
        try vm.defineValue(ctor, "prototype", proto.asValue(), .frozen);
        try vm.defineValue(proto, "constructor", ctor.asValue(), .hidden);
        try vm.defineValue(proto, "name", try vm.str("Error"), .hidden);
        try vm.defineValue(proto, "message", try vm.str(""), .hidden);
        try vm.defineValue(proto, "code", Value.fromInt(0), .hidden);
        inline for (dom_codes) |c| {
            try vm.defineValue(ctor, c.legacy, Value.fromInt(c.code), .frozen);
            try vm.defineValue(proto, c.legacy, Value.fromInt(c.code), .frozen);
        }
        try vm.defineValue(vm.global, "DOMException", ctor.asValue(), .hidden);
        // Each realm its own (a frame's overwrote the page's until
        // 2026-12-19, and kept the frame's realm alive with it).
        if (p.realmDocument() == 0) p.dom_exception_proto = proto.asValue() else p.docs.items[p.realmDocument()].dom_exc = proto.asValue();
        const nf = try vm.newObject();
        inline for (node_filter_consts) |c| try vm.defineValue(nf, c.name, Value.fromF64(c.value), .frozen);
        try vm.defineValue(vm.global, "NodeFilter", nf.asValue(), .hidden);
    }

    /// The viewport size the window reports.
    pub fn setViewport(p: *Page, w: u32, h: u32) void {
        if (p.viewport_said and (w != p.viewport_w or h != p.viewport_h)) p.resize_owed = true;
        p.viewport_said = true;
        p.viewport_w = w;
        p.viewport_h = h;
        const g = p.vm.globalOf(p.vm.realms.items[0]);
        p.vm.defineValue(g, "innerWidth", Value.fromInt(@intCast(w)), .hidden) catch {};
        p.vm.defineValue(g, "innerHeight", Value.fromInt(@intCast(h)), .hidden) catch {};
        p.vm.defineValue(g, "outerWidth", Value.fromInt(@intCast(w)), .hidden) catch {};
        p.vm.defineValue(g, "outerHeight", Value.fromInt(@intCast(h)), .hidden) catch {};
    }

    /// The viewport's scroll position, for `window.scrollX/Y`.
    pub fn setScroll(p: *Page, x: f64, y: f64) void {
        // A move, the user's or a script's, owes the document a `scroll`
        // (2026-12-17: none was ever fired, and a feed that counts on its
        // document's `scroll` listener did nothing as it was scrolled).
        if (x != p.scroll_x or y != p.scroll_y) p.scroll_owed = true;
        p.scroll_x = x;
        p.scroll_y = y;
        const g = p.vm.global;
        p.vm.defineValue(g, "scrollX", Value.fromF64(x), .hidden) catch {};
        p.vm.defineValue(g, "scrollY", Value.fromF64(y), .hidden) catch {};
        p.vm.defineValue(g, "pageXOffset", Value.fromF64(x), .hidden) catch {};
        p.vm.defineValue(g, "pageYOffset", Value.fromF64(y), .hidden) catch {};
    }

    /// A scroll container of the page's document moved (the user's wheel
    /// or a script): its `scroll` at the next rendering opportunity.
    pub fn elementScrolled(p: *Page, id: NodeId) void {
        for (p.scrolled_elements.items) |e| if (e == id) return;
        p.scrolled_elements.append(p.a, id) catch {};
    }

    /// How long after the last `scroll` a `scrollend` follows: a wheel's
    /// steps come tens of milliseconds apart, a gesture's end is a pause.
    const scrollend_after_ms: f64 = 150;

    /// HTML's resize steps: a viewport whose size changed since the last
    /// rendering opportunity owes the window one `resize` (2026-12-17: a
    /// tab's page made smaller by the tab strip heard nothing).
    fn runResizeSteps(p: *Page) bool {
        if (!p.resize_owed) return false;
        p.resize_owed = false;
        p.switchTo(0);
        _ = p.fireSimple(p.vm.global.asValue(), "resize", false, false);
        p.runJobs();
        p.resetDoc();
        return true;
    }

    /// CSSOM View's scroll steps, part of a rendering opportunity (the
    /// host's turn, `runDue`): the owed `scroll` events — at each moved
    /// element, not bubbling, then at the document, bubbling to the
    /// window — and, once the scrolling has paused, `scrollend` likewise.
    fn runScrollSteps(p: *Page, now_ms: f64) bool {
        var ran = false;
        if (p.scroll_owed or p.scrolled_elements.items.len > 0) {
            ran = true;
            p.switchTo(0);
            const els = p.scrolled_elements.toOwnedSlice(p.a) catch &.{};
            defer p.a.free(els);
            for (els) |id| {
                if (id >= p.doc.nodes.len or p.doc.get(id).kind != .element) continue;
                const target = p.wrapValue(id) catch continue;
                _ = p.fireSimple(target, "scroll", false, false);
                p.runJobs();
                p.resetDoc();
                var seen = false;
                for (p.scrollend_elements.items) |e| seen = seen or e == id;
                if (!seen) p.scrollend_elements.append(p.a, id) catch {};
            }
            if (p.scroll_owed) {
                p.scroll_owed = false;
                p.scrollend_doc = true;
                _ = p.fireSimple(p.document_obj.asValue(), "scroll", true, false);
                p.runJobs();
                p.resetDoc();
            }
            p.scrollend_at = now_ms + scrollend_after_ms;
        } else if (p.scrollend_at) |at| if (at <= now_ms) {
            ran = true;
            p.scrollend_at = null;
            p.switchTo(0);
            const els = p.scrollend_elements.toOwnedSlice(p.a) catch &.{};
            defer p.a.free(els);
            for (els) |id| {
                if (id >= p.doc.nodes.len or p.doc.get(id).kind != .element) continue;
                const target = p.wrapValue(id) catch continue;
                _ = p.fireSimple(target, "scrollend", false, false);
                p.runJobs();
                p.resetDoc();
            }
            if (p.scrollend_doc) {
                p.scrollend_doc = false;
                _ = p.fireSimple(p.document_obj.asValue(), "scrollend", true, false);
                p.runJobs();
                p.resetDoc();
            }
        };
        return ran;
    }

    /// The document's URL: `location` and `document.URL` follow.
    pub fn setUrl(p: *Page, text: []const u8) Error!void {
        const copy = try p.a.dupe(u8, text);
        if (p.url_owned) p.a.free(p.url);
        p.url = copy;
        p.url_owned = true;
        try p.fillLocation();
    }

    fn fillLocation(p: *Page) Error!void {
        return p.fillLocationFor(p.location_obj, p.url, 0);
    }

    /// What the prelude leaves for the engine (`__xoMake`, the cross-
    /// origin window maker; `__msgHelpers`, a message's clone and
    /// delivery), taken into the current document's entry and removed
    /// from the global with the natives they call: a page script never
    /// sees them.
    fn takePreludeHooks(p: *Page) Error!void {
        const vm = p.vm;
        const g = vm.global;
        const e = &p.docs.items[p.realmDocument()];
        e.xo_make = try vm.get(g, .{ .atom = try vm.atom("__xoMake") }, g.asValue());
        const mh = try vm.get(g, .{ .atom = try vm.atom("__msgHelpers") }, g.asValue());
        if (mh.isObject()) {
            e.msg_clone = try vm.get(Vm.asObject(mh), .{ .index = 0 }, mh);
            e.msg_deliver = try vm.get(Vm.asObject(mh), .{ .index = 1 }, mh);
        }
        for ([_][]const u8{ "__xoMake", "__msgHelpers", "__xoGet", "__xoSet", "__xoKeys", "__xoDeny" }) |n| _ = try vm.deleteProperty(g, .{ .atom = try vm.atom(n) });
    }

    /// Fill a window's `location` for `href`, document `di`'s.
    fn fillLocationFor(p: *Page, loc: *Object, href_in: []const u8, di: u32) Error!void {
        const vm = p.vm;
        var scratch = std.heap.ArenaAllocator.init(p.a);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const u = url.parse(sa, href_in, null) catch null;
        var href: []const u8 = href_in;
        var protocol: []const u8 = "";
        var hostport: []const u8 = "";
        var hostname: []const u8 = "";
        var port: []const u8 = "";
        var pathname: []const u8 = "";
        var search: []const u8 = "";
        var origin: []const u8 = "null";
        if (u) |*uu| {
            href = try uu.href(sa);
            protocol = try std.fmt.allocPrint(sa, "{s}:", .{uu.scheme});
            if (uu.host != null) {
                // `hostString` is host:port when there is a port.
                hostport = try uu.hostString(sa);
                hostname = hostport;
                if (uu.port) |pt| {
                    port = try std.fmt.allocPrint(sa, "{d}", .{pt});
                    if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |i| hostname = hostport[0..i];
                }
            }
            if (uu.query) |q| search = try std.fmt.allocPrint(sa, "?{s}", .{q});
            origin = try uu.origin(sa);
            var copy = uu.*;
            copy.query = null;
            copy.fragment = null;
            const no_qf = try copy.serialize(sa, true);
            const prefix_len = protocol.len + (if (uu.host != null) 2 + hostport.len else 0);
            pathname = if (no_qf.len >= prefix_len) no_qf[prefix_len..] else "";
        }
        // `href` and `hash` are accessors: assigning them navigates.
        if (try vm.objects.getOwn(loc, .{ .atom = try vm.atom("href") }) == null) {
            const g = try vm.newNativeNamed(try vm.str("get href"), 0, locationGetHref, Value.undefined_, false);
            const s = try vm.newNativeNamed(try vm.str("set href"), 1, locationSetHref, Value.undefined_, false);
            try vm.defineAccessor(loc, .{ .atom = try vm.atom("href") }, g, s, .{ .enumerable = true, .configurable = true });
            const hg = try vm.newNativeNamed(try vm.str("get hash"), 0, locationGetHash, Value.undefined_, false);
            const hs = try vm.newNativeNamed(try vm.str("set hash"), 1, locationSetHash, Value.undefined_, false);
            try vm.defineAccessor(loc, .{ .atom = try vm.atom("hash") }, hg, hs, .{ .enumerable = true, .configurable = true });
        }
        try vm.defineValue(loc, "protocol", try vm.str(protocol), .default);
        try vm.defineValue(loc, "host", try vm.str(hostport), .default);
        try vm.defineValue(loc, "hostname", try vm.str(hostname), .default);
        try vm.defineValue(loc, "port", try vm.str(port), .default);
        try vm.defineValue(loc, "pathname", try vm.str(pathname), .default);
        try vm.defineValue(loc, "search", try vm.str(search), .default);
        // A frame's origin is its own as its navigation set it (a sandbox
        // makes it opaque whatever its URL).
        try vm.defineValue(loc, "origin", try vm.str(if (di != 0) p.originOf(di) else origin), .default);
        // `ancestorOrigins` (HTML §7.10.4): the origins of the documents
        // above, parent first, as a DOMStringList (`item`, `contains`).
        {
            var list: [17]Value = undefined;
            var n: usize = 0;
            var d = di;
            while (d != 0 and n < list.len) {
                d = p.parentDoc(d);
                list[n] = try vm.str(p.originOf(d));
                n += 1;
            }
            const arr = try vm.arrayFromList(list[0..n]);
            _ = try vm.defineNative(arr, "item", 1, stringListItem);
            _ = try vm.defineNative(arr, "contains", 1, stringListContains);
            arr.extensible = false;
            try vm.defineValue(loc, "ancestorOrigins", arr.asValue(), .default);
        }
        _ = try vm.defineNative(loc, "toString", 0, locationToString);
        _ = try vm.defineNative(loc, "reload", 0, locationReload);
        _ = try vm.defineNative(loc, "assign", 1, locationAssign);
        _ = try vm.defineNative(loc, "replace", 1, locationAssign);
    }

    /// The document's URL changed under script (a hash, `pushState`):
    /// `location` follows and the host is told.
    fn urlChanged(p: *Page, abs: []const u8, how: UrlChange) Error!void {
        try p.setUrl(abs);
        p.url_change = how;
        if (p.host.changed) |f| f(p.host.ctx, .url, p.url);
    }

    /// A new entry, or the current one rewritten, at `next_url` (same
    /// document): `pushState`/`replaceState`, and a fragment, which is a
    /// new entry with no state. The host hears of every push, even to
    /// the same URL (the entry is new all the same), and of a replace
    /// that changed the URL.
    fn historyEntry(p: *Page, next_url: []const u8, state: Value, replace: bool) Error!void {
        try p.historySeed();
        const kept = try p.a.dupe(u8, next_url);
        errdefer p.a.free(kept);
        const entry: HistoryEntry = .{ .url = kept, .state = state };
        if (replace) {
            p.a.free(p.history.items[p.history_index].url);
            p.history.items[p.history_index] = entry;
            if (!std.mem.eql(u8, next_url, p.url)) try p.urlChanged(next_url, .replace);
        } else {
            // Entries after the current one go, as in every browser.
            while (p.history.items.len > p.history_index + 1) {
                const last = p.history.pop().?;
                p.a.free(last.url);
            }
            try p.history.append(p.a, entry);
            p.history_index = p.history.items.len - 1;
            try p.urlChanged(next_url, .push);
        }
    }

    /// The host's Back or Forward over this document's own entries: a
    /// step of `delta` within them fires `popstate` and loads nothing.
    /// False when no entry is there (the host's history, not ours).
    pub fn traverse(p: *Page, delta: i64) Error!bool {
        try p.historySeed();
        const target: i64 = @as(i64, @intCast(p.history_index)) + delta;
        if (delta == 0 or target < 0 or target >= @as(i64, @intCast(p.history.items.len))) return false;
        try p.historyGo(delta);
        return true;
    }

    /// A script's navigation: resolved against the document, handed to
    /// the host for when the script is done.
    fn navigateTo(p: *Page, raw: []const u8) Error!void {
        var scratch = std.heap.ArenaAllocator.init(p.a);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const base = url.parse(sa, p.url, null) catch null;
        const u = url.parse(sa, raw, if (base) |*b| b else null) catch return p.vm.throwError(.SyntaxError, "not a valid URL");
        const abs = try u.href(sa);
        // A change of fragment only is not a navigation.
        if (base) |*b| {
            const here = try b.serialize(sa, true);
            const there = try u.serialize(sa, true);
            if (std.mem.eql(u8, here, there) and u.fragment != null) {
                const old = try sa.dupe(u8, p.url);
                try p.historyEntry(abs, Value.null_, false);
                p.fragmentNavigated(old);
                return;
            }
        }
        if (p.host.navigate) |f| f(p.host.ctx, abs) else p.logf(.warn, "script: navigation to {s} has no host", .{abs});
    }

    // ------------------------------------------------------- history

    fn historySeed(p: *Page) Error!void {
        if (p.history.items.len > 0) return;
        try p.history.append(p.a, .{ .url = try p.a.dupe(u8, p.url), .state = Value.null_ });
        p.history_index = 0;
    }

    fn historyGo(p: *Page, delta: i64) Error!void {
        try p.historySeed();
        const target: i64 = @as(i64, @intCast(p.history_index)) + delta;
        if (target < 0 or target >= @as(i64, @intCast(p.history.items.len))) return; // past the page's own entries: the host's history, not ours
        p.history_index = @intCast(target);
        const e = p.history.items[p.history_index];
        try p.urlChanged(e.url, .traverse);
        const ev = try p.newEvent(I.event, "popstate", false, false, true);
        try p.setEventProp(ev, "state", e.state);
        _ = p.dispatch(p.vm.global.asValue(), ev) catch |err| p.reportError(err, "popstate");
    }

    /// HTML §12.2.4: another document of this origin changed its
    /// `localStorage`; the window hears a `storage` event (the host says
    /// so, with the other document's URL; `name` null for a `clear`).
    pub fn fireStorage(p: *Page, from: []const u8, name: ?[]const u8, old: ?[]const u8, new: ?[]const u8) void {
        p.fireStorageInner(from, name, old, new) catch |e| p.reportError(e, "storage");
        p.runJobs();
    }

    fn fireStorageInner(p: *Page, from: []const u8, name: ?[]const u8, old: ?[]const u8, new: ?[]const u8) Error!void {
        const vm = p.vm;
        const f = try vm.get(vm.global, .{ .atom = try vm.atom("__storageEvent") }, vm.global.asValue());
        if (!f.isObject()) return;
        const mark = vm.heap.tempMark();
        defer vm.heap.tempRelease(mark);
        var args: [4]Value = undefined;
        for ([_]?[]const u8{ name, old, new, from }, &args) |t, *a| {
            a.* = if (t) |x| try jsStr(vm, x) else Value.null_;
            if (a.isString()) vm.heap.tempPush(a.asCell());
        }
        _ = try vm.call(f, vm.global.asValue(), &args);
    }

    // ------------------------------------------------------ wrappers

    /// Whether the main document's node `id` is under its document node.
    fn inDocTree(p: *const Page, di: u32, id: NodeId) bool {
        const d = p.docs.items[di].doc;
        if (id >= d.nodes.len or d.get(id).flags.freed) return false;
        return d.isConnected(id);
    }

    /// A made document's tree lives while any wrapper of it is marked:
    /// then every wrapper of a node in its tree is marked too (their
    /// listeners and expandos are the document's).
    fn madeEphemerons(vm: *Vm, m: *js.heap.Marker) bool {
        const p: *Page = @ptrCast(@alignCast(vm.host_data orelse return false));
        if (p.census_rooted.items.len > 0) {
            m.section("the page's wrapper table alone");
            for (p.census_rooted.items) |o| m.markCell(o.cell());
            p.census_rooted.clearRetainingCapacity();
            return true;
        }
        const detached = p.detachedEphemerons(m);
        return p.madeDocEphemerons(m) or detached;
    }

    /// A tree out of the document (a fragment a framework is filling, a
    /// subtree removed and kept) lives while any wrapper of it is marked:
    /// a script that holds the fragment reaches every node in it, and
    /// each must come back as the wrapper it had, with its expandos and
    /// listeners. Before this, a detached node's wrapper lived only while
    /// a script held that very wrapper: Svelte sets its delegated
    /// handlers (a symbol-keyed object on each element) on a template's
    /// clone, lets go of the elements and inserts the clone; a collection
    /// between freed the elements' wrappers, the inserted nodes got
    /// fresh ones, and a double-click found no handler (TodoMVC's Svelte
    /// under TODOMVC_GC_STRESS, 2026-12-18).
    fn detachedEphemerons(p: *Page, m: *js.heap.Marker) bool {
        if (p.gc_detached.items.len == 0) return false;
        var live: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer live.deinit(p.a);
        for (p.gc_detached.items) |k| {
            const o = p.wrappers.get(k) orelse continue;
            if (!o.header.marked) continue;
            live.put(p.a, p.detachedRootKey(k) orelse continue, {}) catch return false;
        }
        if (live.count() == 0) return false;
        var changed = false;
        for (p.gc_detached.items) |k| {
            const o = p.wrappers.get(k) orelse continue;
            if (o.header.marked) continue;
            const rk = p.detachedRootKey(k) orelse continue;
            if (!live.contains(rk)) continue;
            m.markCell(o.cell());
            changed = true;
        }
        return changed;
    }

    /// The (document, root) of the tree a wrapper's node is in, through
    /// shadow roots to their hosts; null for a node that is gone.
    fn detachedRootKey(p: *const Page, k: u64) ?u64 {
        const di: u32 = @truncate(k >> 32);
        if (di >= p.docs.items.len) return null;
        const d = if (di == 0) p.main_doc else p.docs.items[di].doc;
        var cur: NodeId = @truncate(k);
        if (cur >= d.nodes.len or d.get(cur).flags.freed) return null;
        var steps: usize = 0;
        while (steps < 1 << 20) : (steps += 1) {
            const n = d.get(cur);
            if (n.parent) |par| {
                cur = par;
                continue;
            }
            if (n.kind == .fragment) if (n.shadow) |host| {
                cur = host;
                continue;
            };
            break;
        }
        return (@as(u64, di) << 32) | cur;
    }

    fn madeDocEphemerons(p: *Page, m: *js.heap.Marker) bool {
        const n = p.docs.items.len;
        if (n <= 1) return false;
        var live = p.a.alloc(u8, n / 8 + 1) catch return false;
        defer p.a.free(live);
        @memset(live, 0);
        var any = false;
        var it = p.wrappers.iterator();
        while (it.next()) |e| {
            const di: usize = @intCast(e.key_ptr.* >> 32);
            if (di == 0 or di >= n or p.docs.items[di].owner != null) continue;
            if (e.value_ptr.*.header.marked) {
                live[di / 8] |= @as(u8, 1) << @intCast(di % 8);
                any = true;
            }
        }
        if (!any) return false;
        var changed = false;
        it = p.wrappers.iterator();
        while (it.next()) |e| {
            const di: u32 = @truncate(e.key_ptr.* >> 32);
            if (di == 0 or di >= n or p.docs.items[di].owner != null) continue;
            if (live[di / 8] & (@as(u8, 1) << @intCast(di % 8)) == 0) continue;
            const o = e.value_ptr.*;
            if (o.header.marked) continue;
            if (!p.inDocTree(di, @truncate(e.key_ptr.*))) continue;
            m.markCell(o.cell());
            changed = true;
        }
        return changed;
    }

    fn inMainTree(p: *const Page, id: NodeId) bool {
        const d = p.main_doc;
        if (id >= d.nodes.len) return false;
        // A shadow tree is in the tree its host is in.
        return d.isConnected(id);
    }

    /// A `.dom` object the collector freed: its wrapper entry goes, so a
    /// reclaim can free the node and `wrap` makes a fresh one if the
    /// node is ever touched again.
    fn domFinalizer(vm: *Vm, o: *Object) void {
        const p: *Page = @ptrCast(@alignCast(vm.host_data orelse return));
        const s = o.internal(Slot);
        if (s.kind == slot_range) {
            // A range nothing holds: out of the live list.
            for (p.ranges.items, 0..) |rv, i| if (rv.isObject() and Vm.asObject(rv) == o) {
                _ = p.ranges.swapRemove(i);
                break;
            };
            return;
        }
        if (s.kind != slot_node) return;
        const k = (@as(u64, s.doc) << 32) | s.id;
        if (p.wrappers.get(k)) |w| if (w == o) {
            _ = p.wrappers.remove(k);
            p.wrappers_gone += 1;
        };
    }

    /// Keep the tree `id` is in (a detached subtree, from its top) through
    /// the reclaim in progress.
    pub fn markRoot(p: *Page, id: NodeId) void {
        const bits = p.reclaim_bits orelse return;
        const d = p.reclaim_doc orelse p.main_doc;
        if (id >= d.nodes.len or d.get(id).flags.freed) return;
        var top: NodeId = id;
        while (d.get(top).parent) |par| top = par;
        if (top == dom.document_id) return; // the tree walk has it
        if (bits[top / 8] & (@as(u8, 1) << @intCast(top % 8)) != 0) return;
        d.markTree(top, bits);
    }

    /// Reclaim the detached nodes of every document of the page — its
    /// own, its frames', the ones its scripts made: everything under a
    /// document node stays, everything a live DOM-backed object names
    /// (a wrapper, a style, a class list, a sheet, a traversal — with
    /// the whole detached tree it is in), the page's own references
    /// (the current script, a pending form), an observer's target, a
    /// frame's element, and whatever the host holds; the rest goes back
    /// (`dom.sweep`). A collection runs first so a wrapper nothing holds
    /// is gone. Called between tasks, never from a native. Until
    /// 2026-12-18 only the page's own document was swept: a frame whose
    /// script rebuilt its tree for every one of two hundred ranges (WPT's
    /// Range-deleteContents) kept every copy, 64 MB of a 64 MB heap.
    pub fn reclaim(p: *Page) usize {
        if (p.cur != 0) return 0;
        p.vm.heap.collect();
        // A focused element taken out of the document lost the focus
        // (HTML's focus fixup); its slot may be swept and reused.
        if (p.focused) |f| if (!p.inMainTree(f)) {
            p.focused = null;
        };
        var freed: usize = 0;
        for (p.docs.items, 0..) |e, di| {
            if (!e.released) freed += p.reclaimDoc(@intCast(di));
        }
        p.releaseDocuments();
        return freed;
    }

    /// The documents a script made and no longer names go back whole:
    /// a made document (`createHTMLDocument`, `DOMParser`, …: no frame
    /// holds it, it has no realm) none of whose nodes, ranges or
    /// traversals any live object stands for, with nothing of it waiting
    /// to run. Its arena is freed; its index stays, released. WPT's
    /// Range-deleteContents makes six for each of its ranges in two
    /// frames, 1,364 in all, and kept every one: 64,029 KB of a 64 MB
    /// heap (2026-12-18). A node adopted from one was copied, strings and
    /// all (`adopt`), so nothing elsewhere points into it.
    fn releaseDocuments(p: *Page) void {
        const n = p.docs.items.len;
        if (n <= 1) return;
        const live = p.a.alloc(u8, n / 8 + 1) catch return;
        defer p.a.free(live);
        @memset(live, 0);
        const mark = struct {
            fn f(bits: []u8, di: usize) void {
                if (di / 8 < bits.len) bits[di / 8] |= @as(u8, 1) << @intCast(di % 8);
            }
        }.f;
        var w = p.vm.heap.walk();
        while (w.next()) |c| {
            if (c.kind != .object) continue;
            const o = c.as(Object);
            if (o.class != .dom) continue;
            mark(live, o.internal(Slot).doc);
        }
        mark(live, p.cur);
        if (p.current_script != null) mark(live, p.current_script_doc);
        for (p.pending_scripts.items) |ps| mark(live, ps.doc);
        for (p.pending_loads.items) |pl| mark(live, pl.doc);
        for (p.observers.items) |ob| mark(live, ob.doc);
        for (p.docs.items, 0..) |*e, di| {
            if (di == 0 or e.released or e.open) continue;
            if (!e.gone and (e.owner != null or e.realm != null or e.view.isObject())) continue;
            if (live[di / 8] & (@as(u8, 1) << @intCast(di % 8)) != 0) continue;
            const ar = e.arena orelse continue;
            ar.deinit();
            p.a.destroy(ar);
            e.write_buf.deinit(p.a);
            e.write_buf = .empty;
            e.arena = null;
            e.doc = p.main_doc;
            e.url = "";
            e.released = true;
            p.released_docs += 1;
        }
    }

    fn reclaimDoc(p: *Page, di: u32) usize {
        const d = p.docs.items[di].doc;
        const n = d.nodes.len;
        const bits = p.a.alloc(u8, n / 8 + 1) catch return 0;
        defer p.a.free(bits);
        @memset(bits, 0);
        p.reclaim_bits = bits;
        p.reclaim_doc = d;
        defer p.reclaim_bits = null;
        defer p.reclaim_doc = null;
        d.markTree(dom.document_id, bits);
        var w = p.vm.heap.walk();
        while (w.next()) |c| {
            if (c.kind != .object) continue;
            const o = c.as(Object);
            if (o.class != .dom) continue;
            const s = o.internal(Slot);
            if (s.doc != di) continue;
            switch (s.kind) {
                slot_node, slot_tokens, slot_style, slot_sheet, slot_traversal => p.markRoot(s.id),
                else => {},
            }
        }
        if (p.current_script) |id| if (p.current_script_doc == di) p.markRoot(id);
        // A script prepared and waiting for its turn runs even when it
        // was removed and nothing else holds it (HTML §4.12.1.1), and a
        // frame or picture waiting for its load hears it: their nodes
        // stay. Swept, the id went to the next node made, and the queue
        // skipped the script or ran another element (WPT
        // execution-timing/077, found under GC stress).
        for (p.pending_scripts.items) |ps| if (ps.doc == di) p.markRoot(ps.id);
        for (p.pending_loads.items) |pl| if (pl.doc == di) p.markRoot(pl.id);
        for (p.observers.items) |ob| if (ob.doc == di) p.markRoot(ob.target);
        // The element that holds a frame's document.
        for (p.docs.items) |e| if (e.owner) |ow| if (ow.doc == di) p.markRoot(ow.id);
        // The host's references are to the page's own document.
        if (di == 0) if (p.host.roots) |f| f(p.host.ctx, p);
        // A frame's node reclaimed is the host's to forget by its
        // document too (`swept_frame`): its picture is the frame's.
        const freed = if (di != 0 and p.host.swept_frame != null) blk: {
            p.sweep_di = di;
            break :blk d.sweep(bits, @ptrCast(p), sweptInFrame);
        } else d.sweep(bits, p.host.ctx, if (di == 0) p.host.swept else null);
        if (di == 0) {
            p.reclaimed = freed;
            if (freed > 0) p.touchAt(.reclaim, dom.document_id, "");
        }
        return freed;
    }

    fn sweptInFrame(ctx: *anyopaque, id: NodeId) void {
        const p: *Page = @ptrCast(@alignCast(ctx));
        if (p.host.swept_frame) |f| f(p.host.ctx, p.sweep_di, id);
    }

    /// The node's wrapper, made on first touch.
    pub fn wrap(p: *Page, id: NodeId) Error!*Object {
        if (p.wrappers.get(p.key(id))) |o| {
            o.internal(Slot).flags |= wrapper_touched;
            return o;
        }
        const n = p.doc.get(id);
        const k: usize = switch (n.kind) {
            .document => I.document,
            .fragment => if (n.shadow != null) I.shadow_root else I.fragment,
            .doctype => I.doctype,
            .text => if (isCdata(n)) I.cdata else I.text,
            .comment => if (isPi(n)) I.pi else I.comment,
            .element => if (n.namespace == .svg) svgInterfaceFor(n.name) else if (n.namespace != .html or !p.isHtmlDoc()) I.element else htmlInterfaceFor(n.name),
        };
        const o = try p.vm.objects.create(p.protosOf()[k].asValue(), .dom, @sizeOf(Slot));
        // `flags`: the interface the wrapper was made with, plus one
        // (`isBare` compares its prototype with it).
        o.internal(Slot).* = .{ .kind = slot_node, .id = id, .doc = p.cur, .flags = @intCast(k + 1) };
        if (p.wrappers_gone >= 1024 and p.wrappers_gone >= p.wrappers.count() / 4) {
            p.wrappers.rehash(std.hash_map.AutoContext(u64){});
            p.wrappers_gone = 0;
        }
        try p.wrappers.put(p.a, p.key(id), o);
        return o;
    }

    fn htmlInterfaceFor(name: []const u8) usize {
        const eq = std.mem.eql;
        if (eq(u8, name, "input") or eq(u8, name, "textarea") or eq(u8, name, "select") or eq(u8, name, "button")) return I.input;
        if (eq(u8, name, "a") or eq(u8, name, "area")) return I.anchor;
        if (eq(u8, name, "form")) return I.form;
        if (eq(u8, name, "table")) return I.table;
        if (eq(u8, name, "thead") or eq(u8, name, "tbody") or eq(u8, name, "tfoot")) return I.table_section;
        if (eq(u8, name, "tr")) return I.table_row;
        if (eq(u8, name, "td") or eq(u8, name, "th")) return I.table_cell;
        if (eq(u8, name, "option")) return I.option;
        if (eq(u8, name, "img")) return I.image;
        if (eq(u8, name, "script")) return I.script_el;
        if (eq(u8, name, "link")) return I.link;
        if (eq(u8, name, "template")) return I.template;
        if (eq(u8, name, "slot")) return I.slot;
        if (eq(u8, name, "meta")) return I.meta;
        if (eq(u8, name, "video")) return comptime ifaceIndex("HTMLVideoElement");
        if (eq(u8, name, "canvas")) return comptime ifaceIndex("HTMLCanvasElement");
        if (eq(u8, name, "audio")) return comptime ifaceIndex("HTMLAudioElement");
        return I.html_element;
    }

    fn svgInterfaceFor(name: []const u8) usize {
        const eq = std.mem.eql;
        if (eq(u8, name, "rect")) return I.svg_rect;
        if (eq(u8, name, "text") or eq(u8, name, "tspan") or eq(u8, name, "textPath")) return I.svg_text;
        return I.svg_element;
    }

    fn wrapValue(p: *Page, id: ?NodeId) Error!Value {
        const i = id orelse return Value.null_;
        return (try p.wrap(i)).asValue();
    }

    // ------------------------------------------------------- scripts

    /// Run the document's `<script>` elements in document order (the
    /// classic, parser-inserted ones: inline text or a fetched `src`),
    /// then fire `DOMContentLoaded` and `load`.
    pub fn runScripts(p: *Page) void {
        p.beginScripts();
        while (p.runLoadTask()) {}
    }

    /// The page's own document's parser-blocking scripts — a classic
    /// script with no `src`, or with one and neither `defer` nor
    /// `async` (HTML §4.12.1.1 "prepare the script element" steps
    /// 31-32) — in document order, as the parser meets them; the rest
    /// of the document's load waits as tasks (`runLoadTask`). The
    /// document is `interactive` after them, as the parser's "the end"
    /// sets it before the deferred scripts run.
    pub fn beginScripts(p: *Page) void {
        const task_was = p.task;
        defer p.task = task_was;
        p.task = .script;
        const vm = p.vm;
        const saved_realm = vm.realm;
        defer {
            vm.switchRealm(saved_realm);
            p.switchTo(0);
        }
        p.switchTo(0);
        p.load_list.clearRetainingCapacity();
        p.load_pos = 0;
        p.load_stage = .done;
        if (p.docs.items[0].scripts_off) return;
        if (p.docs.items[0].realm) |r| vm.switchRealm(r);
        // Handler attributes in the markup count as handlers set.
        {
            var w = p.doc.walk(dom.document_id);
            while (w.next()) |id| {
                const n = p.doc.get(id);
                if (n.kind != .element) continue;
                for (n.attrs.items) |at| {
                    if (at.name.len < 7 or at.name[0] != 'o' or at.name[1] != 'n') continue;
                    p.noteHandler(at.name, p.doc.isHtml(id, "html") or p.doc.isHtml(id, "body"));
                }
            }
        }
        var list: std.ArrayList(NodeId) = .empty;
        defer list.deinit(p.a);
        p.collectParserScripts(&list) catch return;
        for (list.items) |id| {
            p.switchTo(0);
            if (p.parserBlocking(id)) {
                p.last_task_name = "a parser-blocking script";
                p.runScriptElement(id);
            } else p.load_list.append(p.a, id) catch {};
        }
        p.switchTo(0);
        p.ready_state = .interactive;
        p.load_stage = .scripts;
    }

    /// The next task of the document's load (`beginScripts`): one
    /// deferred, async or module script, or `DOMContentLoaded`, or
    /// `load` — each its own task with a microtask checkpoint after it,
    /// so the embedder looks for input and renders between them (HTML
    /// §8.1.7.3's processing model: one task a turn). False when the
    /// load has no task left (nothing was run).
    pub fn runLoadTask(p: *Page) bool {
        if (p.load_stage == .done) return false;
        const task_was = p.task;
        defer p.task = task_was;
        p.task = .script;
        const vm = p.vm;
        const saved_realm = vm.realm;
        defer {
            vm.switchRealm(saved_realm);
            p.switchTo(0);
        }
        p.switchTo(0);
        if (p.docs.items[0].realm) |r| vm.switchRealm(r);
        switch (p.load_stage) {
            .scripts => {
                if (p.load_pos < p.load_list.items.len) {
                    const id = p.load_list.items[p.load_pos];
                    p.load_pos += 1;
                    p.last_task_name = if (isModuleScript(p, id)) "a module script" else if (p.doc.getAttr(id, "async") != null) "an async script" else "a deferred script";
                    if (id < p.doc.nodes.len and p.doc.get(id).kind == .element) p.runScriptElement(id);
                    return true;
                }
                p.load_stage = .dom_content_loaded;
                return p.runLoadTask();
            },
            .dom_content_loaded => {
                // A microtask checkpoint after each: an async listener's
                // continuation runs now, not at the next timer (a page
                // with no timer would wait for ever — a site's entry page
                // that awaits, then submits a form).
                p.last_task_name = "DOMContentLoaded";
                _ = p.fireSimple(p.document_obj.asValue(), "DOMContentLoaded", true, false);
                p.runJobs();
                p.load_stage = .load;
                return true;
            },
            .load => {
                // The window's load waits for its frames (HTML §7.4.6.5
                // "the iframe load event steps" delay the parent's load):
                // the ones the parser made, and those inserted since.
                p.loadParserFrames();
                while (p.pending_loads.items.len > 0) p.runPendingLoad(p.pending_loads.orderedRemove(0));
                p.switchTo(0);
                if (p.docs.items[0].realm) |r| vm.switchRealm(r);
                p.last_task_name = "the load event";
                p.ready_state = .complete;
                _ = p.fireSimple(p.vm.global.asValue(), "load", false, false);
                p.runJobs();
                p.load_stage = .done;
                return true;
            },
            .done => return false,
        }
    }

    /// A frame, picture or link inserted: a frame's document loaded, then
    /// the element's `load`.
    fn runPendingLoad(p: *Page, item: PendingLoad) void {
        if (item.doc >= p.docs.items.len or (item.doc != 0 and p.docs.items[item.doc].gone)) return;
        p.switchTo(item.doc);
        if (item.id >= p.doc.nodes.len or p.doc.get(item.id).kind != .element) return;
        if (p.doc.isHtml(item.id, "iframe") or p.doc.isHtml(item.id, "object") or p.doc.isHtml(item.id, "frame")) {
            if (!isConnected(p.doc, item.id)) return;
            // A lazy frame waits for its host to see it near the view:
            // nothing loads, and its `load` comes when it does.
            if (p.lazyFrame(item.id)) {
                if (!takeDocNode(&p.lazy_released, item.doc, item.id)) {
                    for (p.lazy_frames.items) |e| if (e.doc == item.doc and e.id == item.id) return;
                    p.lazy_frames.append(p.a, .{ .doc = item.doc, .id = item.id }) catch {};
                    return;
                }
            }
            _ = p.frameDocument(item.id) catch {};
            p.switchTo(item.doc);
        }
        const target = p.wrapValue(item.id) catch return;
        p.task = .load_event;
        _ = p.fireSimple(target, "load", false, false);
        p.runJobs();
        p.resetDoc();
    }

    /// Whether frame element `id` of the current document loads lazily:
    /// an `<iframe loading=lazy>` with something to load, in a page whose
    /// host lays frames out (and so can say when it is near the view).
    fn lazyFrame(p: *Page, id: NodeId) bool {
        if (!p.host.frames or !p.doc.isHtml(id, "iframe")) return false;
        const l = p.doc.getAttr(id, "loading") orelse return false;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, l, " \t\r\n"), "lazy")) return false;
        const src: []const u8 = p.doc.getAttr(id, "src") orelse "";
        return src.len > 0 or p.doc.getAttr(id, "srcdoc") != null;
    }

    /// The host saw lazy frame element `id` of document `di` near its
    /// view: it loads at the next turn, then its element hears `load`.
    pub fn releaseLazyFrame(p: *Page, di: u32, id: NodeId) void {
        if (!takeDocNode(&p.lazy_frames, di, id)) return;
        p.lazy_released.append(p.a, .{ .doc = di, .id = id }) catch return;
        p.pending_loads.append(p.a, .{ .doc = di, .id = id }) catch {};
    }

    /// The page's own document's frames the parser made (an `<iframe>`
    /// in the markup), loaded and told `load`, in document order.
    fn loadParserFrames(p: *Page) void {
        p.loadParserFramesIn(0);
    }

    /// Document `di`'s frames the parser made, loaded and told `load` in
    /// document order (a frame's before its own `load`, as the page's
    /// are: HTML's iframe load event steps delay the parent's). Not past
    /// `max_frame_depth`, nor a frame whose URL is an ancestor's (HTML
    /// §7.4.2.1's recursion check, as browsers bound it).
    fn loadParserFramesIn(p: *Page, di: u32) void {
        if (di >= p.docs.items.len or p.docs.items[di].gone) return;
        p.switchTo(di);
        var ids: std.ArrayList(NodeId) = .empty;
        defer ids.deinit(p.a);
        var w = p.doc.walk(dom.document_id);
        while (w.next()) |id| {
            if (!(p.doc.isHtml(id, "iframe") or p.doc.isHtml(id, "frame"))) continue;
            var loaded = false;
            for (p.docs.items) |d| if (d.owner) |o| if (o.doc == di and o.id == id) {
                loaded = true;
            };
            var queued = false;
            for (p.pending_loads.items) |pl| if (pl.doc == di and pl.id == id) {
                queued = true;
            };
            if (!loaded and !queued) ids.append(p.a, id) catch return;
        }
        if (ids.items.len > 0 and p.frameDepth(di) + 1 > max_frame_depth) {
            p.logf(.warn, "frame: {d} frames nested deeper than {d} not loaded", .{ ids.items.len, max_frame_depth });
            return;
        }
        for (ids.items) |id| p.runPendingLoad(.{ .doc = di, .id = id });
    }

    /// Whether `abs` (without its fragment) is the URL of document `di`
    /// or of a document above it.
    fn ancestorHasUrl(p: *const Page, di: u32, abs: []const u8) bool {
        const want = if (std.mem.indexOfScalar(u8, abs, '#')) |i| abs[0..i] else abs;
        var cur = di;
        var guard: u32 = 0;
        while (guard <= max_frame_depth + 1) : (guard += 1) {
            const u = p.docUrlOf(cur);
            const have = if (std.mem.indexOfScalar(u8, u, '#')) |i| u[0..i] else u;
            if (std.mem.eql(u8, have, want)) return true;
            if (cur == 0) return false;
            cur = p.parentDoc(cur);
        }
        return false;
    }

    /// How deep document `di` is: the page's 0, its frames 1, theirs 2.
    fn frameDepth(p: *const Page, di: u32) u32 {
        var d: u32 = 0;
        var cur = di;
        while (cur != 0 and d <= max_frame_depth + 1) : (d += 1) cur = p.parentDoc(cur);
        return d;
    }

    /// Whether the document's load still has tasks (`runLoadTask`).
    pub fn loadTasksLeft(p: *const Page) bool {
        return p.load_stage != .done;
    }

    /// A handler (an attribute or a property) for `name` (`onwheel`, …)
    /// was set, on one of the document's roots or not: counted for the
    /// window's asynchronous scroll (`wheel_cancelable`, `key_listeners`).
    pub fn noteHandler(p: *Page, name: []const u8, on_root: bool) void {
        const eq = std.mem.eql;
        if ((eq(u8, name, "onwheel") or eq(u8, name, "onmousewheel")) and !on_root) {
            p.wheel_listeners +|= 1;
            p.wheel_cancelable +|= 1;
        } else if (eq(u8, name, "onkeydown") or eq(u8, name, "onkeypress")) p.key_listeners +|= 1;
    }

    /// The window's own key handlers (`window.onkeydown = f` is a plain
    /// property of the global): whether one is set now.
    pub fn windowKeyHandler(p: *Page) bool {
        const vm = p.vm;
        for ([_][]const u8{ "onkeydown", "onkeypress" }) |n| {
            const v = vm.get(vm.global, .{ .atom = vm.atom(n) catch continue }, vm.global.asValue()) catch continue;
            if (v.isObject()) return true;
        }
        return false;
    }

    /// The document's parser-inserted script elements, in document
    /// order, each marked started (so moving one never runs it again).
    fn collectParserScripts(p: *Page, list: *std.ArrayList(NodeId)) !void {
        var w = p.doc.walk(dom.document_id);
        while (w.next()) |id| if (p.doc.isHtml(id, "script")) {
            p.doc.node(id).flags.script_started = true;
            try list.append(p.a, id);
        };
    }

    /// A parser-blocking script: classic, and inline or with neither
    /// `defer` nor `async` (both apply only to a classic script with a
    /// `src`; a module script is deferred unless `async`).
    fn parserBlocking(p: *Page, id: NodeId) bool {
        if (isModuleScript(p, id)) return false;
        if (p.doc.getAttr(id, "src") == null) return true;
        return p.doc.getAttr(id, "defer") == null and p.doc.getAttr(id, "async") == null;
    }

    /// Document `di`'s scripts, in its realm when it has one.
    fn runScriptsIn(p: *Page, di: u32) void {
        const vm = p.vm;
        const saved_doc = p.cur;
        const saved_realm = vm.realm;
        defer {
            vm.switchRealm(saved_realm);
            p.switchTo(saved_doc);
        }
        p.switchTo(di);
        if (p.docs.items[di].scripts_off) return;
        if (p.docs.items[di].realm) |r| vm.switchRealm(r);
        var list: std.ArrayList(NodeId) = .empty;
        defer list.deinit(p.a);
        p.collectParserScripts(&list) catch return;
        // A frame's load runs whole, inside the call that made it: the
        // parser-blocking scripts as the parser meets them, then the
        // deferred, async and module ones in document order (the page's
        // own document takes these as tasks: `beginScripts`).
        for (list.items) |id| {
            p.switchTo(di);
            if (p.parserBlocking(id)) p.runScriptElement(id);
        }
        for (list.items) |id| {
            p.switchTo(di);
            if (!p.parserBlocking(id)) p.runScriptElement(id);
        }
        p.switchTo(di);
        p.docs.items[di].ready = .interactive;
        // A microtask checkpoint after each: an async listener's
        // continuation runs now, not at the next timer (a page with no
        // timer would wait for ever — a site's entry page that awaits,
        // then submits a form). The frame's own document hears
        // DOMContentLoaded (it went to the page's until 2026-12-19).
        const fdoc = p.wrapValue(dom.document_id) catch return;
        _ = p.fireSimple(fdoc, "DOMContentLoaded", true, false);
        p.runJobs();
        if (p.docs.items[di].gone) return;
        // Its own frames, before its `load`.
        p.loadParserFramesIn(di);
        if (p.docs.items[di].gone) return;
        if (p.docs.items[di].realm) |r| vm.switchRealm(r);
        p.switchTo(di);
        p.docs.items[di].ready = .complete;
        _ = p.fireSimple(p.vm.global.asValue(), "load", false, false);
        p.runJobs();
    }

    fn isModuleScript(p: *Page, id: NodeId) bool {
        const t = p.doc.getAttr(id, "type") orelse return false;
        return std.ascii.eqlIgnoreCase(std.mem.trim(u8, t, " \t\r\n\x0c"), "module");
    }

    /// What running a script element came to: run (or tried: its own
    /// errors are reported), not a script this engine runs, or its
    /// `src` could not be fetched (an `error` event for an inserted one).
    const ScriptOutcome = enum { ran, skipped, failed };

    /// Whether a script element's type is one that runs (HTML §4.12.1.1
    /// "prepare the script element" steps 8-10: classic or module); a
    /// classic one with `nomodule` never does here (modules run).
    fn runnableScript(p: *Page, id: NodeId) bool {
        if (isModuleScript(p, id)) return true;
        if (p.doc.getAttr(id, "nomodule") != null) return false;
        return classicScriptType(p.doc.getAttr(id, "type"), p.doc.getAttr(id, "language"));
    }

    /// Whether a script's `type` and `language` make it a classic
    /// script: no type and no or an empty language, an empty type, or a
    /// type (else `text/` + the language), stripped of ASCII whitespace,
    /// that is a JavaScript MIME type essence — whole, any case, no
    /// parameters (MIME Sniffing §4.6). `type=" "` is not empty.
    /// (The `language` is not stripped; see below.)
    fn classicScriptType(type_attr: ?[]const u8, language: ?[]const u8) bool {
        // Only a `type` is stripped: `language="javascript "` does not
        // run (every engine, and WPT's script-type-and-language-js).
        var buf: [64]u8 = undefined;
        const t = if (type_attr) |ty| blk: {
            if (ty.len == 0) return true;
            break :blk std.mem.trim(u8, ty, " \t\n\r\x0c");
        } else if (language) |l| blk: {
            if (l.len == 0) return true;
            break :blk std.fmt.bufPrint(&buf, "text/{s}", .{l}) catch return false;
        } else return true;
        const essences = [_][]const u8{ "application/ecmascript", "application/javascript", "application/x-ecmascript", "application/x-javascript", "text/ecmascript", "text/javascript", "text/javascript1.0", "text/javascript1.1", "text/javascript1.2", "text/javascript1.3", "text/javascript1.4", "text/javascript1.5", "text/jscript", "text/livescript", "text/x-ecmascript", "text/x-javascript" };
        for (essences) |e| if (std.ascii.eqlIgnoreCase(t, e)) return true;
        return false;
    }

    fn runScriptElement(p: *Page, id: NodeId) void {
        _ = p.runScriptElementOutcome(id);
    }

    fn runScriptElementOutcome(p: *Page, id: NodeId) ScriptOutcome {
        // In the current document and realm: the caller set them (a
        // frame's scripts run in the frame's).
        const doc = p.doc;
        const module = isModuleScript(p, id);
        // A module script is not `currentScript` (HTML §3.1.5).
        // The script it interrupts (one inserted and run at once) is
        // current again after it.
        const saved_script = p.current_script;
        const saved_script_doc = p.current_script_doc;
        p.current_script = if (module) null else id;
        p.current_script_doc = p.cur;
        defer {
            p.current_script = saved_script;
            p.current_script_doc = saved_script_doc;
        }
        if (!p.runnableScript(id)) return .skipped;
        if (doc.getAttr(id, "src")) |src| {
            const fetch = p.host.fetch orelse {
                p.logf(.warn, "script: no way to fetch {s}", .{src});
                return .failed;
            };
            var scratch = std.heap.ArenaAllocator.init(p.a);
            defer scratch.deinit();
            const sa = scratch.allocator();
            const base = url.parse(sa, p.nodeBase(), null) catch null;
            const abs = blk: {
                const u = url.parse(sa, src, if (base) |*b| b else null) catch break :blk src;
                break :blk u.href(sa) catch src;
            };
            const inline_data = url.decodeData(sa, abs) catch null;
            const blob_text = p.blobText(sa, abs) catch null;
            const t0 = p.clockMs();
            const text: []const u8 = if (inline_data) |d| d.bytes else if (blob_text) |b| b else (fetch(p.host.ctx, abs) orelse {
                p.logf(.err, "script: could not load {s}", .{abs});
                return .failed;
            });
            const fetched = p.clockMs();
            p.last_compile_ms = 0;
            // The profiler's window is this script's (`ran` reads it).
            if (p.vm.heap.prof) |pr| pr.beginWindow(p.vm);
            if (module) p.runModule(text, abs) else p.runSource(text, abs);
            p.reportRan(abs, text.len, fetched - t0, fetched);
            // The compile copied what it keeps: the body goes back.
            if (inline_data == null and blob_text == null) if (p.host.release) |rel| rel(p.host.ctx, text);
            return .ran;
        }
        var scratch = std.heap.ArenaAllocator.init(p.a);
        defer scratch.deinit();
        const text = doc.textContent(id, scratch.allocator()) catch return .failed;
        const t0 = p.clockMs();
        p.last_compile_ms = 0;
        if (p.vm.heap.prof) |pr| pr.beginWindow(p.vm);
        if (module) {
            // An inline module is named after the document, so its
            // imports resolve against it; a fragment keeps each distinct.
            p.modules_run += 1;
            const name = std.fmt.allocPrint(scratch.allocator(), "{s}#module{d}", .{ p.url, p.modules_run }) catch return .failed;
            p.runModule(text, name);
        } else p.runSource(text, "inline script");
        p.reportRan("inline script", text.len, 0, t0);
        return .ran;
    }

    /// HTML §4.12.1.1 "prepare the script element", for the script
    /// elements under `root` (shadow trees included) a script has just
    /// connected: one that has not started, has something to run and is
    /// of a type that runs, starts. An inline classic script runs when
    /// the operation that inserted it returns (as a custom element
    /// reaction would); a `src` or a module script from the loop's next
    /// turn. The parser's scripts were started by `runScriptsIn`, and
    /// those `innerHTML` made never start (`parseInto`).
    fn prepareScripts(p: *Page, root: NodeId) void {
        var it = ShadowWalk.init(p.doc, root);
        while (it.next()) |id| {
            if (!p.doc.isHtml(id, "script")) continue;
            p.prepareScript(id);
        }
    }

    fn prepareScript(p: *Page, id: NodeId) void {
        const n = p.doc.get(id);
        if (n.flags.script_started) return;
        if (p.docs.items[p.cur].scripts_off) return;
        const has_src = p.doc.getAttr(id, "src") != null;
        if (!has_src and n.first_child == null) return;
        if (!isConnected(p.doc, id)) return;
        if (!p.runnableScript(id)) return;
        p.doc.node(id).flags.script_started = true;
        if (has_src or isModuleScript(p, id)) {
            p.pending_scripts.append(p.a, .{ .doc = p.cur, .id = id }) catch {};
            // Its fetch starts now, beside the others a loader inserts
            // (HTML §4.12.1.1 "prepare the script element" step 31: the
            // fetch begins when the element is prepared; the script runs
            // when its turn and its bytes have both come).
            p.prefetchSrc(id, 2);
            return;
        }
        ceEnqueue(p, .{ .doc = p.cur, .id = id, .def = 0, .kind = .run_script });
    }

    /// A script element's `src`, resolved: null for none, or one that is
    /// not fetched (a `data:` or `blob:` URL is its own text).
    fn scriptSrcAbs(p: *Page, id: NodeId, sa: std.mem.Allocator) ?[]const u8 {
        const src = p.doc.getAttr(id, "src") orelse return null;
        const base = url.parse(sa, p.nodeBase(), null) catch null;
        const u = url.parse(sa, src, if (base) |*b| b else null) catch return null;
        const abs = u.href(sa) catch return null;
        if (std.ascii.startsWithIgnoreCase(abs, "data:") or std.ascii.startsWithIgnoreCase(abs, "blob:")) return null;
        return abs;
    }

    /// Start script `id`'s `src` fetching (`Host.prefetch`) at `prio`.
    fn prefetchSrc(p: *Page, id: NodeId, prio: u3) void {
        const pf = p.host.prefetch orelse return;
        var scratch = std.heap.ArenaAllocator.init(p.a);
        defer scratch.deinit();
        const abs = p.scriptSrcAbs(id, scratch.allocator()) orelse return;
        pf(p.host.ctx, abs, prio);
    }

    /// Whether script `id` could run now without waiting on the network.
    fn scriptReady(p: *Page, id: NodeId) bool {
        const ready = p.host.ready orelse return true;
        if (id >= p.doc.nodes.len or p.doc.get(id).kind != .element) return true;
        var scratch = std.heap.ArenaAllocator.init(p.a);
        defer scratch.deinit();
        const abs = p.scriptSrcAbs(id, scratch.allocator()) orelse return true;
        return ready(p.host.ctx, abs);
    }

    /// Whether the first inserted script waiting may run: inserted
    /// scripts run in the order they were inserted here (a loader that
    /// inserts its bundles one after another counts on it), each once
    /// its bytes are in; their fetches went out side by side.
    fn pendingScriptReady(p: *Page) bool {
        if (p.pending_scripts.items.len == 0) return false;
        const item = p.pending_scripts.items[0];
        if (item.doc >= p.docs.items.len) return true;
        const was = p.cur;
        defer p.switchTo(was);
        p.switchTo(item.doc);
        return p.scriptReady(item.id);
    }

    /// Whether the next task of the document's load could run without
    /// waiting on the network (a deferred, async or module script whose
    /// bytes are not in yet waits; input and other tasks go on).
    pub fn loadTaskReady(p: *Page) bool {
        if (p.load_stage != .scripts or p.load_pos >= p.load_list.items.len) return true;
        const was = p.cur;
        defer p.switchTo(was);
        p.switchTo(0);
        return p.scriptReady(p.load_list.items[p.load_pos]);
    }

    /// Whether an `import()` left waiting (`Vm.host_ready`) may go on.
    fn importsDue(p: *Page) bool {
        return p.vm.pending_imports.items.len > 0 and js.module.importsReady(p.vm);
    }

    /// An inserted script's turn: run, then `load` (a `src` one) or
    /// `error` (its fetch failed).
    fn runInsertedScript(p: *Page, id: NodeId) void {
        const vm = p.vm;
        const saved_realm = vm.realm;
        defer vm.switchRealm(saved_realm);
        if (p.docs.items[p.cur].realm) |r| vm.switchRealm(r);
        const doc_at = p.cur;
        const had_src = p.doc.getAttr(id, "src") != null;
        const outcome = p.runScriptElementOutcome(id);
        p.switchTo(doc_at);
        if (!had_src and outcome != .failed) return;
        const target = p.wrapValue(id) catch return;
        _ = p.fireSimple(target, if (outcome == .failed) "error" else "load", false, false);
        p.runJobs();
    }

    fn clockMs(p: *const Page) u64 {
        return if (p.host.clock) |c| c() else 0;
    }

    /// A script element ran from `since` (its fetch, if any, before):
    /// its times to the host. A module's compile is in its run.
    fn reportRan(p: *Page, name: []const u8, bytes: usize, fetch_ms: u64, since: u64) void {
        const ran = p.host.ran orelse return;
        const total = p.clockMs() -| since;
        const compile = @min(p.last_compile_ms, total);
        ran(p.host.ctx, name, .{ .fetch_ms = fetch_ms, .compile_ms = compile, .run_ms = total - compile, .bytes = bytes });
    }

    /// Run a module script: link its graph through the host loader,
    /// evaluate, and report how its promise settled.
    pub fn runModule(p: *Page, source: []const u8, name: []const u8) void {
        p.resetDoc();
        const vm = p.vm;
        p.scripts_run += 1;
        const promise = js.module.runEntry(vm, name, source) catch |e| {
            p.reportError(e, name);
            return;
        };
        p.runJobs();
        if (!promise.isObject()) return;
        const pd = Vm.asObject(promise).internal(js.vm.PromiseData);
        if (pd.state == 2) {
            vm.exception = pd.result;
            p.reportError(error.Exception, name);
        }
    }

    /// Compile and run one classic script; errors go to the log.
    pub fn runSource(p: *Page, source: []const u8, name: []const u8) void {
        p.resetDoc();
        const vm = p.vm;
        // The compile copies the source into the code (a function keeps
        // its text): no second copy here. Its scratch is the script
        // heap itself, in fixed chunks the heap gives back whole: the
        // page's layout stack held the document and the layout too, and
        // a big bundle's compile ran it out on the device (2026-09-28).
        vm.compile_scratch = null;
        const t_compile = p.clockMs();
        // The same text in this page again — its frames fetch a bundle
        // the page has — is compiled once (`compiler.CodeCache`).
        const code = js.compiler.compile(vm.meta, &vm.heap, &vm.strings, source, .{ .name = name, .cache = &vm.code_cache }) catch |e| switch (e) {
            error.OutOfMemory => {
                var rb: [200]u8 = undefined;
                p.logf(.err, "script: out of memory compiling {s} ({s})", .{ name[0..@min(name.len, 100)], vm.heap.refusal(&rb) });
                vm.heap.recover();
                return;
            },
            error.SyntaxError => {
                p.script_errors += 1;
                p.logf(.err, "script: SyntaxError: {s} ({s})", .{ js.compiler.last_error, name });
                return;
            },
        };
        p.last_compile_ms = p.clockMs() -| t_compile;
        p.scripts_run += 1;
        if (p.verbose) {
            var t: CodeTally = .{};
            t.add(code);
            p.logf(.log, "script: compiled {s}: {d} KB of source; {d} functions, {d} instructions ({d} KB), {d} positions ({d} KB), {d} property sites ({d} KB), {d} global sites ({d} KB), {d} constants ({d} KB); scratch {d} KB", .{ name[0..@min(name.len, 100)], source.len / 1024, t.functions, t.insns, t.insns * @sizeOf(js.bytecode.Insn) / 1024, t.positions, t.positions * @sizeOf(js.bytecode.Position) / 1024, t.props, t.props * @sizeOf(js.bytecode.PropSite) / 1024, t.globals, t.globals * @sizeOf(js.bytecode.GlobalSite) / 1024, t.consts, t.consts * @sizeOf(Value) / 1024, js.compiler.stats.last_scratch / 1024 });
        }
        _ = js.interp.runScript(vm, code, vm.global.asValue(), null, null, Value.undefined_) catch |e| p.reportError(e, name);
        p.runJobs();
    }

    /// What a compiled script holds, over every nested function.
    const CodeTally = struct {
        functions: usize = 0,
        insns: usize = 0,
        positions: usize = 0,
        props: usize = 0,
        globals: usize = 0,
        consts: usize = 0,
        fn add(t: *CodeTally, code: *js.bytecode.Code) void {
            t.functions += 1;
            t.insns += code.data.insns.len;
            t.positions += code.data.positions.len;
            t.props += code.data.props.len;
            t.globals += code.data.globals.len;
            t.consts += code.data.consts.len;
            for (code.data.functions) |f| t.add(f);
        }
    };

    /// A host's expression, run as a script: its completion value as
    /// text (an exception's text prefixed `error:`), or null when the
    /// source does not compile. For a headless render to ask the page
    /// what its scripts concluded.
    pub fn evalText(p: *Page, source: []const u8, a: std.mem.Allocator) ?[]const u8 {
        p.resetDoc();
        const vm = p.vm;
        const code = js.compiler.compile(vm.meta, &vm.heap, &vm.strings, source, .{ .name = "eval" }) catch return null;
        const v = js.interp.runScript(vm, code, vm.global.asValue(), null, null, Value.undefined_) catch |e| switch (e) {
            error.OutOfMemory => return null,
            error.Exception => {
                var buf: [512]u8 = undefined;
                const text = p.exceptionText(&buf);
                p.vm.exception = Value.undefined_;
                return std.fmt.allocPrint(a, "error: {s}", .{text}) catch null;
            },
        };
        p.runJobs();
        return strArg(vm, v, a) catch null;
    }

    /// A module specifier through the page's import map: the entry
    /// whose key equals it, else the longest key ending in `/` that
    /// prefixes it (the rest appended to the value); else unchanged.
    fn mapImport(p: *Page, spec: []const u8, a: std.mem.Allocator) Error![]const u8 {
        if (p.import_map == null) try p.readImportMap();
        const m = p.import_map.?;
        var best: ?usize = null;
        for (m.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.key, spec)) return e.value;
            if (e.key.len > 0 and e.key[e.key.len - 1] == '/' and std.mem.startsWith(u8, spec, e.key)) {
                if (best == null or e.key.len > m.items[best.?].key.len) best = i;
            }
        }
        if (best) |i| return try std.mem.concat(a, u8, &.{ m.items[i].value, spec[m.items[i].key.len..] });
        return spec;
    }

    /// `<script type="importmap">`'s `imports`, parsed once (every such
    /// script in the document counts; `scopes` are not read).
    fn readImportMap(p: *Page) Error!void {
        var list: std.ArrayList(ImportEntry) = .empty;
        errdefer list.deinit(p.a);
        var scratch = std.heap.ArenaAllocator.init(p.a);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const doc = p.docs.items[0].doc;
        var w = doc.walk(dom.document_id);
        while (w.next()) |id| {
            if (!doc.isHtml(id, "script")) continue;
            const t = doc.getAttr(id, "type") orelse continue;
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, t, " "), "importmap")) continue;
            const text = doc.textContent(id, sa) catch continue;
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, sa, text, .{}) catch continue;
            if (parsed != .object) continue;
            const imports = parsed.object.get("imports") orelse continue;
            if (imports != .object) continue;
            var it = imports.object.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* != .string) continue;
                try list.append(p.a, .{ .key = try p.a.dupe(u8, e.key_ptr.*), .value = try p.a.dupe(u8, e.value_ptr.string) });
            }
        }
        p.import_map = list;
    }

    /// The host's scratch for heavy transient work (a compile, a frame's
    /// cascade), else the page's own allocator.
    pub fn scratchBase(p: *Page) std.mem.Allocator {
        return if (p.host.scratch) |f| f(p.host.ctx) else p.a;
    }

    /// The text of the Blob a `blob:` URL names (`URL.createObjectURL`,
    /// kept by the prelude in `__blobs`), copied into `a`; null for any
    /// other URL and for one that names nothing (never made, or revoked).
    fn blobText(p: *Page, a: std.mem.Allocator, abs: []const u8) Error!?[]u8 {
        if (!std.ascii.startsWithIgnoreCase(abs, "blob:")) return null;
        const vm = p.vm;
        const reg = try vm.get(vm.global, .{ .atom = try vm.atom("__blobs") }, vm.global.asValue());
        if (!reg.isObject()) return null;
        // A fragment is not part of the name.
        const name = abs[0 .. std.mem.indexOfScalar(u8, abs, '#') orelse abs.len];
        const blob = try vm.get(Vm.asObject(reg), .{ .atom = try vm.atom(name) }, reg);
        if (!blob.isObject()) return null;
        const text = try vm.get(Vm.asObject(blob), .{ .atom = try vm.atom("_p") }, blob);
        if (!text.isString()) return null;
        return try vm.utf8(Vm.asString(text), a);
    }

    fn runJobs(p: *Page) void {
        p.vm.runJobs() catch |e| p.reportError(e, "a promise job");
        // A promise rejected and left so: said, as an uncaught error is
        // (a TypeError inside an async listener was silent, 2026-12-17).
        while (p.vm.takeUnhandledPromise()) |u| {
            // HTML §8.1.4.7: `unhandledrejection` at the window first; a
            // listener that cancels it has handled it (and is said).
            if (p.fireRejection(u.promise, u.reason)) continue;
            p.vm.exception = u.reason;
            p.reportError(error.Exception, "a promise nobody handled");
        }
        ceFlush(p);
        // The task is over: the interrupt's clock starts again.
        p.vm.endTask();
    }

    fn reportError(p: *Page, e: Error, where: []const u8) void {
        // A termination was said when it happened (`terminateHook`).
        if (e == error.Exception and p.vm.terminating) {
            p.vm.exception = Value.undefined_;
            return;
        }
        switch (e) {
            error.OutOfMemory => {
                var rb: [200]u8 = undefined;
                const cells_full = p.vm.heap.exhausted;
                p.logf(.err, "script: out of memory in {s} ({s})", .{ where, p.vm.heap.refusal(&rb) });
                // The first time the cell heap is full, what fills it.
                if (cells_full and !p.census_said) {
                    p.census_said = true;
                    p.logCensus(15);
                }
                // What the failed task made and dropped goes now, before
                // the next task asks: a failure leaves no flag behind
                // that keeps the next one from collecting.
                p.vm.heap.recover();
            },
            error.Exception => {
                p.script_errors += 1;
                var buf: [512]u8 = undefined;
                const text = p.exceptionText(&buf);
                const thrown = p.vm.exception;
                p.vm.exception = Value.undefined_;
                // HTML §8.1.4.6 "report an exception": an ErrorEvent at the
                // window first (`onerror`, `addEventListener('error')`);
                // one canceled is handled and not logged. A rejection
                // nobody handled is not an error event.
                if (!std.mem.eql(u8, where, "a promise nobody handled")) {
                    if (p.reportToWindow(thrown, text, where)) return;
                }
                // A refused cross-origin read says which and how (the
                // message itself is the one browsers give).
                if (p.xo_detail_len > 0 and std.mem.indexOf(u8, text, "Blocked a frame") != null) {
                    p.logf(.err, "script: uncaught {s} ({s}); {s}", .{ text, where, p.xo_detail[0..p.xo_detail_len] });
                } else p.logf(.err, "script: uncaught {s} ({s})", .{ text, where });
            },
        }
    }

    /// The error event of an uncaught exception, at the window of the
    /// realm running now; true when a handler canceled it (`onerror`
    /// returning true, `preventDefault`). Not while one is being
    /// reported: an exception in an error handler is only logged.
    fn reportToWindow(p: *Page, thrown: Value, text: []const u8, where: []const u8) bool {
        if (p.reporting != null) return false;
        const vm = p.vm;
        const mark = vm.heap.tempMark();
        defer vm.heap.tempRelease(mark);
        if (thrown.isCell()) vm.heap.tempPush(thrown.asCell());
        const ev = p.newEvent(I.event, "error", false, true, true) catch return false;
        vm.heap.tempPush(ev.cell());
        // Where it was thrown: an Error knows its site; another value
        // has only the script it came out of.
        var filename: []const u8 = where;
        var line: usize = 0;
        var col: usize = 0;
        if (thrown.isObject() and Vm.asObject(thrown).class == .error_) {
            const ed = Vm.asObject(thrown).internal(js.vm.ErrorData);
            if (ed.code) |code| if (code.data.source) |src| {
                const lc = src.lineCol(@min(ed.pos, src.len));
                line = lc[0];
                col = lc[1];
                filename = src.name;
            };
        }
        // The message an `onerror` sees: "Uncaught " and the value as a
        // string (an Error's "Name: message"; not its stack).
        var sbuf: [512]u8 = undefined;
        const as_text: []const u8 = blk: {
            const s = vm.toString(thrown) catch {
                vm.exception = Value.undefined_;
                break :blk text;
            };
            break :blk js.builtins.utf8Clip(vm, s, &sbuf);
        };
        var mbuf: [600]u8 = undefined;
        const message = std.fmt.bufPrint(&mbuf, "Uncaught {s}", .{as_text}) catch "Uncaught exception";
        p.setEventProp(ev, "message", vm.str(message) catch return false) catch return false;
        p.setEventProp(ev, "filename", vm.str(filename) catch return false) catch return false;
        p.setEventProp(ev, "lineno", Value.fromInt(@intCast(@min(line, std.math.maxInt(i32))))) catch return false;
        p.setEventProp(ev, "colno", Value.fromInt(@intCast(@min(col, std.math.maxInt(i32))))) catch return false;
        p.setEventProp(ev, "error", thrown) catch return false;
        p.reporting = ev;
        defer p.reporting = null;
        const saved_realm = vm.realm;
        defer vm.switchRealm(saved_realm);
        const go_on = p.dispatch(vm.global.asValue(), ev) catch return false;
        if (!go_on and p.log_caught) p.logf(.log, "caught: {s} (an error event the page's listener handled)", .{text});
        return !go_on;
    }

    /// The `unhandledrejection` event (HTML §8.1.4.7) for a promise
    /// rejected and left unhandled, a PromiseRejectionEvent at the window;
    /// true when a listener canceled it.
    fn fireRejection(p: *Page, promise: Value, reason: Value) bool {
        const vm = p.vm;
        if (p.reporting != null) return false;
        const mark = vm.heap.tempMark();
        defer vm.heap.tempRelease(mark);
        if (promise.isCell()) vm.heap.tempPush(promise.asCell());
        if (reason.isCell()) vm.heap.tempPush(reason.asCell());
        // The page's own PromiseRejectionEvent (the prelude's), as a
        // script would make one, cancelable, then marked trusted.
        const ctor = vm.get(vm.global, .{ .atom = vm.atom("PromiseRejectionEvent") catch return false }, vm.global.asValue()) catch Value.undefined_;
        if (!ctor.isObject()) {
            vm.exception = Value.undefined_;
            return false;
        }
        const ev_init = vm.newObject() catch return false;
        vm.heap.tempPush(ev_init.cell());
        vm.defineValue(ev_init, "cancelable", Value.true_, .default) catch return false;
        vm.defineValue(ev_init, "promise", promise, .default) catch return false;
        vm.defineValue(ev_init, "reason", reason, .default) catch return false;
        const ev_v = vm.construct(ctor, &.{ vm.str("unhandledrejection") catch return false, ev_init.asValue() }, ctor) catch {
            vm.exception = Value.undefined_;
            return false;
        };
        if (!ev_v.isObject()) return false;
        const ev = Vm.asObject(ev_v);
        vm.heap.tempPush(ev.cell());
        if (ev.class == .dom) ev.internal(Slot).flags |= ev_trusted;
        const saved_realm = vm.realm;
        defer vm.switchRealm(saved_realm);
        const go_on = p.dispatch(vm.global.asValue(), ev) catch |e| {
            p.reportError(e, "an unhandledrejection listener");
            return false;
        };
        if (!go_on and p.log_caught) {
            var buf: [512]u8 = undefined;
            vm.exception = reason;
            const text = p.exceptionText(&buf);
            vm.exception = Value.undefined_;
            p.logf(.log, "caught: {s} (a rejection the page's unhandledrejection listener handled)", .{text});
        }
        return !go_on;
    }

    /// Which value the engine supplied `text` is, if any: only these are
    /// quoted in a log line (`describeNullOrigin`).
    fn engineStringName(p: *Page, text: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, text, @import("agent.zig").user_agent)) return "the user agent";
        if (std.mem.eql(u8, text, "moss")) return "the platform";
        if (std.mem.eql(u8, text, p.url)) return "the page's URL";
        for (p.docs.items) |d| {
            if (d.url.len > 0 and std.mem.eql(u8, text, d.url)) return "a document's URL";
            if (d.referrer.len > 0 and std.mem.eql(u8, text, d.referrer)) return "a document's referrer";
        }
        return null;
    }

    /// One line in the log for an exception the engine or a binding
    /// raised, caught or not, once per distinct (kind, message, site) and
    /// at most `caught_limit` a page (then a count): what a site's loader
    /// swallows still shows.
    pub fn noteCaught(p: *Page, kind: []const u8, msg: []const u8) void {
        if (p.quiet > 0 or !p.log_caught) return;
        const vm = p.vm;
        var code: ?*js.bytecode.Code = null;
        var pos: u32 = 0;
        var i = vm.frames.items.len;
        while (i > 0) {
            i -= 1;
            const f = vm.frames.items[i];
            if (isPlatformCode(f.code)) continue;
            code = f.code;
            pos = f.code.data.posOf(f.pc);
            break;
        }
        var h = std.hash.Wyhash.init(0);
        h.update(kind);
        h.update(msg);
        h.update(std.mem.asBytes(&code));
        h.update(std.mem.asBytes(&pos));
        const seen_key = h.final();
        if (p.caught_seen.contains(seen_key)) return;
        if (p.caught_seen.count() < 4096) p.caught_seen.put(p.a, seen_key, {}) catch {};
        if (p.caught_shown >= caught_limit) {
            p.caught_hidden += 1;
            if (p.caught_hidden == 1 or p.caught_hidden % 100 == 0) p.logf(.log, "caught: {d} more distinct exceptions not shown (the first {d} were)", .{ p.caught_hidden, caught_limit });
            return;
        }
        p.caught_shown += 1;
        var sb: [400]u8 = undefined;
        const site: []const u8 = if (code) |c| (siteText(c, pos, &sb) orelse "") else "";
        // Who called it, four frames up (the function and its line and
        // column): a site deep in a library says little alone.
        var cb: [320]u8 = undefined;
        var cw = std.Io.Writer.fixed(&cb);
        var shown: usize = 0;
        while (i > 0 and shown < 4) {
            i -= 1;
            const f = vm.frames.items[i];
            if (isPlatformCode(f.code)) continue;
            const d = f.code.data;
            var nb: [48]u8 = undefined;
            const name: []const u8 = if (d.name) |n| js.builtins.utf8Clip(vm, n, &nb) else "";
            const lc = if (d.source) |src| src.lineCol(d.posOf(f.pc)) else [2]usize{ 0, 0 };
            cw.print(" ← {s}:{d}:{d}", .{ if (name.len > 0) name else "(anonymous)", lc[0], lc[1] }) catch break;
            shown += 1;
        }
        p.logf(.log, "caught: {s}: {s}{s}{s}", .{ kind, msg[0..@min(msg.len, 300)], site, cw.buffered() });
    }

    fn exceptionText(p: *Page, buf: []u8) []const u8 {
        const vm = p.vm;
        p.quiet += 1;
        defer p.quiet -= 1;
        const ex = vm.exception;
        // Describing the value runs code (a getter, toString): past the
        // embedder's budget that would throw again and the message be
        // lost, so the budget is off for the description.
        const budget = vm.step_limit;
        vm.step_limit = std.math.maxInt(u64);
        defer vm.step_limit = budget;
        // An Error: "Name: message" and its stack line if present, then
        // the throw site — script:line:col and the source around it —
        // which is what names the missing member on a real site.
        var text: []const u8 = undefined;
        if (ex.isObject()) {
            const o = Vm.asObject(ex);
            // An Error's `stack` is many lines; the line names its site
            // instead. Another object's own `stack` is what it says.
            const stack = if (o.class == .error_) Value.undefined_ else vm.get(o, .{ .atom = vm.atom("stack") catch return "exception" }, ex) catch Value.undefined_;
            if (stack.isString()) {
                text = js.builtins.utf8Buf(vm, Vm.asString(stack), buf) catch return "exception";
            } else {
                const s = vm.toString(ex) catch return "exception";
                text = js.builtins.utf8Buf(vm, s, buf) catch return "exception";
            }
            // A text longer than the buffer came back in the bookkeeping
            // heap: cut it into the buffer, leaving room for the site.
            if (text.len > 0 and text.ptr != buf.ptr) {
                const keep = @min(text.len, buf.len -| 200);
                @memcpy(buf[0..keep], text[0..keep]);
                vm.meta.free(text);
                text = buf[0..keep];
            }
            if (o.class == .error_) if (throwSite(o, buf[text.len..])) |site| return buf[0 .. text.len + site.len];
            return text;
        }
        const s = vm.toString(ex) catch return "exception";
        return js.builtins.utf8Buf(vm, s, buf) catch "exception";
    }

    /// The budget ran out: the frames, innermost first, so the log says
    /// which function was looping (a native loop shows as its caller).
    /// The interrupt stopped the running task (`Vm.poll`): said once,
    /// with the task and the frames standing, the profiler's view of
    /// where it was.
    fn terminateHook(vm: *Vm) void {
        const p: *Page = @ptrCast(@alignCast(vm.host_data orelse return));
        p.script_errors += 1;
        p.logf(.err, "script: {s} ran past {d} s and was stopped; the page goes on (frames:)", .{ if (p.last_task_name.len > 0) p.last_task_name else @tagName(p.task), @as(u32, @intFromFloat(task_limit_ms / 1000)) });
        p.logFrames(8);
    }

    fn logFrames(p: *Page, max: usize) void {
        const vm = p.vm;
        var shown: usize = 0;
        var i: usize = vm.frames.items.len;
        while (i > 0 and shown < max) : (shown += 1) {
            i -= 1;
            const f = vm.frames.items[i];
            const d = f.code.data;
            var nb: [96]u8 = undefined;
            const fname: []const u8 = if (d.name) |n| js.builtins.utf8Clip(vm, n, &nb) else "(anonymous)";
            if (d.source) |src| {
                const lc = src.lineCol(d.posOf(f.pc));
                const sname = if (src.name.len > 0) src.name[0..@min(src.name.len, 96)] else "script";
                p.logf(.err, "script:   at {s} ({s}:{d}:{d})", .{ fname, sname, lc[0], lc[1] });
            } else p.logf(.err, "script:   at {s}", .{fname});
        }
    }

    /// A timer callback the interrupt stopped: counted, and at the
    /// limit its timers cancelled and the function not scheduled again.
    fn noteOffender(p: *Page, func: Value) void {
        for (p.offenders[0..p.n_offenders]) |*o| if (o.func.bits == func.bits) {
            o.n +|= 1;
            if (o.n == offender_limit) {
                var k: usize = 0;
                while (k < p.timers.items.len) {
                    if (p.timers.items[k].func.bits == func.bits) {
                        _ = p.timers.orderedRemove(k);
                    } else k += 1;
                }
                p.logf(.err, "script: a timer stopped {d} times is cancelled", .{offender_limit});
            }
            return;
        };
        if (p.n_offenders == p.offenders.len) return;
        p.offenders[p.n_offenders] = .{ .func = func, .n = 1 };
        p.n_offenders += 1;
    }

    fn bannedTimer(p: *Page, func: Value) bool {
        for (p.offenders[0..p.n_offenders]) |o| if (o.func.bits == func.bits and o.n >= offender_limit) return true;
        return false;
    }

    fn budgetHook(vm: *Vm) void {
        const p: *Page = @ptrCast(@alignCast(vm.host_data orelse return));
        p.logf(.err, "script: execution budget exceeded after {d} steps; frames:", .{vm.steps});
        var shown: usize = 0;
        var i: usize = vm.frames.items.len;
        while (i > 0 and shown < 16) : (shown += 1) {
            i -= 1;
            const f = vm.frames.items[i];
            const d = f.code.data;
            var nb: [96]u8 = undefined;
            const fname: []const u8 = if (d.name) |n| js.builtins.utf8Clip(vm, n, &nb) else "(anonymous)";
            if (d.source) |src| {
                const lc = src.lineCol(d.posOf(f.pc));
                var sn: [96]u8 = undefined;
                const sname = if (src.name.len > 0) src.name[0..@min(src.name.len, sn.len)] else "script";
                @memcpy(sn[0..sname.len], sname);
                p.logf(.err, "script:   at {s} ({s}:{d}:{d})", .{ fname, sn[0..sname.len], lc[0], lc[1] });
            } else p.logf(.err, "script:   at {s}", .{fname});
        }
    }

    fn lineCol(text: []const u8, pos_in: usize) [2]usize {
        const pos = @min(pos_in, text.len);
        var line: usize = 1;
        var col: usize = 1;
        for (text[0..pos]) |ch| {
            if (ch == '\n') {
                line += 1;
                col = 1;
            } else col += 1;
        }
        return .{ line, col };
    }

    /// " at NAME:LINE:COL «source»" for an Error made while code ran.
    fn throwSite(o: *Object, buf: []u8) ?[]const u8 {
        const ed = o.internal(js.vm.ErrorData);
        var code = ed.code orelse return null;
        var at = ed.pos;
        // Thrown inside the platform's own JavaScript (the prelude, a
        // chunk): the page's frame that called it is the site to name.
        if (isPlatformCode(code)) for (ed.callers[0..ed.ncallers]) |f| if (f.code) |c| if (!isPlatformCode(c)) {
            code = c;
            at = f.pos;
            break;
        };
        return siteText(code, at, buf);
    }

    fn isPlatformCode(code: *js.bytecode.Code) bool {
        const src = code.data.source orelse return false;
        if (std.mem.eql(u8, src.name, "the web APIs prelude")) return true;
        inline for (@typeInfo(lazy.Chunk).@"enum".fields) |fl| if (std.mem.eql(u8, src.name, fl.name)) return true;
        return false;
    }

    /// " at NAME:LINE:COL «source»" for a position in a code's source.
    fn siteText(code: *js.bytecode.Code, at: u32, buf: []u8) ?[]const u8 {
        const src = code.data.source orelse return null;
        const pos: usize = @min(at, src.len);
        const lc = src.lineCol(pos);
        const from = pos -| 60;
        const to = @min(src.len, pos + 60);
        var raw: [128]u8 = undefined;
        const got = src.read(from, to, &raw);
        var snippet_buf: [128]u8 = undefined;
        var n: usize = 0;
        for (got) |ch| {
            if (n >= snippet_buf.len) break;
            snippet_buf[n] = if (ch == '\n' or ch == '\r' or ch == '\t') ' ' else ch;
            n += 1;
        }
        return std.fmt.bufPrint(buf, " at {s}:{d}:{d} «{s}»", .{ src.name[0..@min(src.name.len, 80)], lc[0], lc[1], snippet_buf[0..n] }) catch null;
    }

    pub fn log(p: *Page, level: Level, text: []const u8) void {
        p.host.log(p.host.ctx, level, text);
    }

    pub fn logf(p: *Page, level: Level, comptime fmt: []const u8, args: anytype) void {
        // A line too long is cut, not replaced by its format string.
        var buf: [1536]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        w.print(fmt, args) catch {};
        p.log(level, w.buffered());
    }

    // -------------------------------------------------------- events

    /// A new event object of `iface` with `type`.
    fn newEvent(p: *Page, iface: usize, type_name: []const u8, bubbles: bool, cancelable: bool, trusted: bool) Error!*Object {
        const vm = p.vm;
        const o = try vm.objects.create(p.protosOf()[iface].asValue(), .dom, @sizeOf(Slot));
        var flags: u32 = 0;
        if (bubbles) flags |= ev_bubbles;
        if (cancelable) flags |= ev_cancelable;
        if (trusted) flags |= ev_trusted;
        o.internal(Slot).* = .{ .kind = slot_event, .id = 0, .flags = flags };
        try p.setEventProp(o, "type", try vm.str(type_name));
        try p.setEventProp(o, "target", Value.null_);
        try p.setEventProp(o, "currentTarget", Value.null_);
        try p.setEventProp(o, "eventPhase", Value.fromInt(0));
        try p.setEventProp(o, "timeStamp", Value.fromF64(p.now()));
        return o;
    }

    fn setEventProp(p: *Page, o: *Object, name: []const u8, v: Value) Error!void {
        _ = try p.vm.objects.defineOwnForce(o, .{ .atom = try p.vm.atom(name) }, v, .{ .writable = false, .enumerable = true, .configurable = true });
    }

    /// Fire a plain event at a target; true when its default was not
    /// prevented.
    pub fn fireSimple(p: *Page, target: Value, type_name: []const u8, bubbles: bool, cancelable: bool) bool {
        const ev = p.newEvent(I.event, type_name, bubbles, cancelable, true) catch return true;
        return p.dispatch(target, ev) catch |e| {
            p.reportError(e, type_name);
            return true;
        };
    }

    /// A user's click on `id` (the page's pointer landed): the `click`
    /// event through the tree; false when a listener prevented the
    /// default (the link should not be followed). A checkbox or radio
    /// is the page's to toggle (`clickActivating`): the host does not.
    pub fn click(p: *Page, id: NodeId) bool {
        return p.clickCounted(id, 1);
    }

    /// The `count`th click of a quick succession on the same element
    /// (its `detail`, UI Events §3.5): a double click's second click is
    /// 2, and the host fires `dblclick` after it.
    pub fn clickCounted(p: *Page, id: NodeId, count: u32) bool {
        p.toInput();
        const ok = p.clickActivating(id, @intCast(@min(count, 1000)));
        p.runJobs();
        return ok;
    }

    /// A click at a checkbox or radio as HTML §4.10.5.1.15–16 orders it:
    /// the box toggles (a radio checks) before the listeners hear the
    /// click — so a listener reads the new `checked` — and goes back if
    /// one prevented it; otherwise `input` and `change`. Any other
    /// element: the click alone.
    fn clickActivating(p: *Page, id: NodeId, detail: i32) bool {
        const kind = boxKind(p.doc, id) orelse return p.clickHere(id, detail);
        const was = p.doc.isChecked(id);
        var prev_radio: ?NodeId = null;
        if (kind == .radio) prev_radio = checkedInGroup(p, id);
        const w = p.wrapValue(id) catch return true;
        _ = setChecked(p.vm, w, &.{Value.fromBool(if (kind == .checkbox) !was else true)}, Value.undefined_) catch {};
        const ok = p.clickHere(id, detail);
        if (!ok) {
            // The legacy-canceled-activation behaviour: as it was.
            if (kind == .checkbox) {
                _ = setChecked(p.vm, w, &.{Value.fromBool(was)}, Value.undefined_) catch {};
            } else if (prev_radio) |r| {
                _ = setChecked(p.vm, p.wrapValue(r) catch return ok, &.{Value.true_}, Value.undefined_) catch {};
            } else _ = setChecked(p.vm, w, &.{Value.false_}, Value.undefined_) catch {};
            return ok;
        }
        if (p.doc.isConnected(id)) if (kind == .checkbox or !was) p.changeHere(id);
        return ok;
    }

    /// A user's double click on `id`: its second click was `click`;
    /// this is the `dblclick` after it (UI Events §3.5: a MouseEvent
    /// that bubbles, is cancelable and composed, `detail` 2). False
    /// when a listener prevented it.
    pub fn dblclick(p: *Page, id: NodeId) bool {
        p.toInput();
        const target = p.wrapValue(id) catch return true;
        const ev = p.newEvent(I.mouse_event, "dblclick", true, true, true) catch return true;
        ev.internal(Slot).flags |= ev_composed;
        p.setEventProp(ev, "button", Value.fromInt(0)) catch {};
        p.setEventProp(ev, "buttons", Value.fromInt(0)) catch {};
        p.setEventProp(ev, "detail", Value.fromInt(2)) catch {};
        const ok = p.dispatch(target, ev) catch |e| {
            p.reportError(e, "dblclick");
            return true;
        };
        p.runJobs();
        return ok;
    }

    /// The wheel turned over `id` (null: the document) by `dy` CSS pixels
    /// (UI Events §5.1.2: a WheelEvent that bubbles and is composed,
    /// `deltaMode` 0); false when a listener cancelled it, which only a
    /// `cancelable` one can — the window shows a scroll it did not wait
    /// for (an asynchronous scroll), and a listener hears it then as one
    /// it cannot stop.
    pub fn wheel(p: *Page, id: ?NodeId, x: u64, y: u64, dy: f64, cancelable: bool) bool {
        p.toInput();
        const target = if (id) |n| (p.wrapValue(n) catch return true) else if (p.cur == 0) p.document_obj.asValue() else (p.wrapValue(dom.document_id) catch return true);
        const ev = p.newEvent(I.mouse_event, "wheel", true, cancelable, true) catch return true;
        ev.internal(Slot).flags |= ev_composed;
        p.setEventProp(ev, "deltaX", Value.fromInt(0)) catch {};
        p.setEventProp(ev, "deltaY", Value.fromF64(dy)) catch {};
        p.setEventProp(ev, "deltaZ", Value.fromInt(0)) catch {};
        p.setEventProp(ev, "deltaMode", Value.fromInt(0)) catch {};
        p.setEventProp(ev, "clientX", Value.fromInt(@intCast(@min(x, 1 << 30)))) catch {};
        p.setEventProp(ev, "clientY", Value.fromInt(@intCast(@min(y, 1 << 30)))) catch {};
        const ok = p.dispatch(target, ev) catch |e| {
            p.reportError(e, "wheel");
            return true;
        };
        p.runJobs();
        return ok or !cancelable;
    }

    /// The host moved the focus (a click, Tab; null: to the viewport):
    /// the focus events, as HTML §6.6.4's focus update steps fire them.
    pub fn moveFocus(p: *Page, id: ?NodeId) void {
        p.toInput();
        p.focusUpdate(id);
        p.runJobs();
    }

    /// The user committed a text control's value (Enter in a field):
    /// `change`, when it differs from the value it had when it took the
    /// focus or last committed (HTML §4.10.5.5: "when the user commits
    /// the change"). The host calls it before the implicit submission.
    pub fn commitField(p: *Page, id: NodeId) void {
        p.toInput();
        p.commitHere(id);
        p.runJobs();
    }

    fn commitHere(p: *Page, id: NodeId) void {
        const focused = if (p.cur == 0) p.focused else p.doc.focused;
        if (focused != id or !isTextControl(p.doc, id)) return;
        var now_value: std.ArrayList(u8) = .empty;
        defer now_value.deinit(p.a);
        p.fieldText(id, &now_value) catch return;
        if (std.mem.eql(u8, now_value.items, p.focus_value.items)) return;
        std.mem.swap(std.ArrayList(u8), &now_value, &p.focus_value);
        const target = p.wrapValue(id) catch return;
        _ = p.fireSimple(target, "change", true, false);
    }

    /// A text control's value as the user sees it.
    fn fieldText(p: *Page, id: NodeId, out: *std.ArrayList(u8)) Error!void {
        out.clearRetainingCapacity();
        if (p.doc.isHtml(id, "textarea") and p.doc.values.get(id) == null) {
            // textContent's slice is a list's items: an arena takes it back.
            var ar = std.heap.ArenaAllocator.init(p.a);
            defer ar.deinit();
            try out.appendSlice(p.a, try p.doc.textContent(id, ar.allocator()));
        } else try out.appendSlice(p.a, p.doc.controlValue(id) orelse "");
    }

    /// The focus update steps for a move from the focused element to
    /// `new` (main document only): a text control whose value the user
    /// changed commits it (`change`), then `blur` and `focusout` at the
    /// old with the new as `relatedTarget`, `focus` and `focusin` at
    /// the new with the old. `activeElement` is the body while the old
    /// one hears its blur. A listener may move the focus again; the
    /// steps it starts run inside these.
    fn focusUpdate(p: *Page, new: ?NodeId) void {
        // A frame's document keeps its own focus (its `doc.focused`):
        // the host moves the page's to the frame's element, then the
        // frame's within it (`inputTo`).
        if (p.cur != 0) return p.frameFocusUpdate(new);
        var old = p.focused;
        if (old) |o| if (!p.inMainTree(o)) {
            old = null;
        };
        if (old == new) return;
        p.pend_child = new orelse 0;
        p.touchAt(.focus, dom.document_id, ""); // `:focus` and `:focus-within` match elsewhere now
        if (old) |o| {
            p.commitHere(o);
            p.focused = null;
            p.doc.focused = null;
            const t = p.wrapValue(o) catch return;
            const rel = p.wrapValue(new) catch return;
            p.fireFocusEvent(t, "blur", false, rel);
            p.fireFocusEvent(t, "focusout", true, rel);
            // A blur listener took the focus somewhere: that move is the
            // one that happened.
            if (p.focused != null) return;
        }
        p.focused = new;
        p.doc.focused = new;
        const n = new orelse return;
        p.fieldText(n, &p.focus_value) catch {};
        const t = p.wrapValue(n) catch return;
        const rel = p.wrapValue(old) catch return;
        p.fireFocusEvent(t, "focus", false, rel);
        p.fireFocusEvent(t, "focusin", true, rel);
    }

    /// `focusUpdate` in a frame's document (the current one): the same
    /// steps over its own focused element. `focus_value` is shared: one
    /// element has the user's focus at a time.
    fn frameFocusUpdate(p: *Page, new: ?NodeId) void {
        const e = &p.docs.items[p.cur];
        if (e.gone or e.owner == null) return;
        var old = p.doc.focused;
        if (old) |o| if (o >= p.doc.nodes.len or !p.doc.isConnected(o)) {
            old = null;
        };
        if (old == new) return;
        e.changed = true;
        p.frames_dirty = true;
        if (old) |o| {
            p.commitHere(o);
            p.doc.focused = null;
            const t = p.wrapValue(o) catch return;
            const rel = p.wrapValue(new) catch return;
            p.fireFocusEvent(t, "blur", false, rel);
            p.fireFocusEvent(t, "focusout", true, rel);
            if (p.doc.focused != null) return;
        }
        p.doc.focused = new;
        const n = new orelse return;
        p.fieldText(n, &p.focus_value) catch {};
        const t = p.wrapValue(n) catch return;
        const rel = p.wrapValue(old) catch return;
        p.fireFocusEvent(t, "focus", false, rel);
        p.fireFocusEvent(t, "focusin", true, rel);
    }

    fn fireFocusEvent(p: *Page, target: Value, name: []const u8, bubbles: bool, related: Value) void {
        const ev = p.newEvent(I.focus_event, name, bubbles, false, true) catch return;
        ev.internal(Slot).flags |= ev_composed;
        p.setEventProp(ev, "relatedTarget", related) catch return;
        p.setEventProp(ev, "detail", Value.fromInt(0)) catch return;
        _ = p.dispatch(target, ev) catch |e| p.reportError(e, name);
    }

    /// The user followed a link to `href`: when it differs from the
    /// document's URL only in its fragment, that is HTML's "navigate to
    /// a fragment" (§7.4.2.3.3) — a new history entry, the URL
    /// changed, `popstate` and `hashchange` — and true; anything else
    /// is a load, the host's, and false.
    pub fn followFragment(p: *Page, href: []const u8) bool {
        p.resetDoc();
        var scratch = std.heap.ArenaAllocator.init(p.a);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const base = url.parse(sa, p.url, null) catch return false;
        const u = url.parse(sa, href, &base) catch return false;
        if (u.fragment == null) return false;
        const here = base.serialize(sa, true) catch return false;
        const there = u.serialize(sa, true) catch return false;
        if (!std.mem.eql(u8, here, there)) return false;
        const abs = u.href(sa) catch return false;
        if (std.mem.eql(u8, abs, p.url)) return true; // the same fragment: no entry, no event
        const old = sa.dupe(u8, p.url) catch return true;
        p.historyEntry(abs, Value.null_, false) catch |e| {
            p.reportError(e, "a fragment navigation");
            return true;
        };
        p.fragmentNavigated(old);
        p.runJobs();
        return true;
    }

    /// After a fragment navigation moved the URL from `old`: `popstate`
    /// (state null) and then `hashchange` with `oldURL` and `newURL`,
    /// in the order every browser fires them (HTML §7.4.6.2's "update
    /// document for history step application", §7.4.2.3.3). A router
    /// may hear either: React Router's hears only `popstate`.
    fn fragmentNavigated(p: *Page, old: []const u8) void {
        const vm = p.vm;
        const g = vm.global.asValue();
        if (p.newEvent(I.event, "popstate", false, false, true)) |ev| {
            p.setEventProp(ev, "state", Value.null_) catch {};
            _ = p.dispatch(g, ev) catch |e| p.reportError(e, "popstate");
        } else |_| {}
        const ev = p.newEvent(I.event, "hashchange", false, false, true) catch return;
        p.setEventProp(ev, "oldURL", vm.str(old) catch return) catch return;
        p.setEventProp(ev, "newURL", vm.str(p.url) catch return) catch return;
        _ = p.dispatch(g, ev) catch |e| p.reportError(e, "hashchange");
    }

    /// `click` on a node of the current document (a script's `el.click()`).
    fn clickHere(p: *Page, id: NodeId, detail: i32) bool {
        const target = p.wrapValue(id) catch return true;
        const ev = p.newEvent(I.mouse_event, "click", true, true, true) catch return true;
        ev.internal(Slot).flags |= ev_composed;
        p.setEventProp(ev, "button", Value.fromInt(0)) catch {};
        p.setEventProp(ev, "buttons", Value.fromInt(0)) catch {};
        p.setEventProp(ev, "detail", Value.fromInt(detail)) catch {};
        const ok = p.dispatch(target, ev) catch |e| {
            p.reportError(e, "click");
            return true;
        };
        p.runJobs();
        return ok;
    }

    /// The user submitted a form (a button, Enter in a field): the
    /// `submit` event; false when a listener prevented it.
    pub fn fireSubmit(p: *Page, form: NodeId) bool {
        p.toInput();
        return p.submitHere(form);
    }

    fn submitHere(p: *Page, form: NodeId) bool {
        const target = p.wrapValue(form) catch return true;
        return p.fireSimple(target, "submit", true, true);
    }

    /// The user typed into a control, or toggled one.
    pub fn fireInput(p: *Page, id: NodeId) void {
        p.toInput();
        const target = p.wrapValue(id) catch return;
        _ = p.fireSimple(target, "input", true, false);
        p.runJobs();
    }

    pub fn fireChange(p: *Page, id: NodeId) void {
        p.toInput();
        p.changeHere(id);
        p.runJobs();
    }

    /// `input` then `change` at a control in the current document (a
    /// script's click() on a box or radio; no reset, no job run).
    fn changeHere(p: *Page, id: NodeId) void {
        const target = p.wrapValue(id) catch return;
        _ = p.fireSimple(target, "input", true, false);
        _ = p.fireSimple(target, "change", true, false);
    }

    /// A key went down (or repeats): `keydown` at the focused element
    /// (else the body), then `keypress` when it types a character and
    /// `keydown` was not prevented (UI Events: a keypress only for a
    /// key that produces a character value). False when either was
    /// prevented: the page then neither types, moves focus nor scrolls
    /// for it. Its `keyup` is `fireKeyUp`, when the key comes up.
    pub fn fireKeyDown(p: *Page, focus: ?NodeId, k: KeyInfo) bool {
        p.toInput();
        const target_id: NodeId = focus orelse bodyOrDocument(p);
        const target = p.wrapValue(target_id) catch return true;
        var ok = p.fireKeyEvent(target, "keydown", k, true);
        if (ok and k.printable) ok = p.fireKeyEvent(target, "keypress", k, true);
        p.runJobs();
        return ok;
    }

    /// A key came up: `keyup`, which cancels nothing.
    pub fn fireKeyUp(p: *Page, focus: ?NodeId, k: KeyInfo) void {
        p.toInput();
        const target_id: NodeId = focus orelse bodyOrDocument(p);
        const target = p.wrapValue(target_id) catch return;
        _ = p.fireKeyEvent(target, "keyup", k, false);
        p.runJobs();
    }

    /// Text is about to go into a field: `beforeinput` (an InputEvent,
    /// cancelable, with the text as `data` and its `inputType`). False
    /// when it was prevented: the text is not put in.
    pub fn fireBeforeInput(p: *Page, id: NodeId, data: ?[]const u8, input_type: []const u8) bool {
        p.toInput();
        const target = p.wrapValue(id) catch return true;
        const ok = p.fireInputEvent(target, "beforeinput", data, input_type, true);
        p.runJobs();
        return ok;
    }

    /// The user's edit changed a field's value: `input` as an InputEvent
    /// (its `data`, the text put in or null, and its `inputType`), after
    /// the value changed.
    pub fn fireTextInput(p: *Page, id: NodeId, data: ?[]const u8, input_type: []const u8) void {
        p.toInput();
        const target = p.wrapValue(id) catch return;
        _ = p.fireInputEvent(target, "input", data, input_type, false);
        p.runJobs();
    }

    fn fireInputEvent(p: *Page, target: Value, name: []const u8, data: ?[]const u8, input_type: []const u8, cancelable: bool) bool {
        const vm = p.vm;
        const ev = p.newEvent(I.input_event, name, true, cancelable, true) catch return true;
        const d: Value = if (data) |t| (vm.str(t) catch return true) else Value.null_;
        p.setEventProp(ev, "data", d) catch return true;
        p.setEventProp(ev, "inputType", vm.str(input_type) catch return true) catch return true;
        p.setEventProp(ev, "isComposing", Value.false_) catch return true;
        return p.dispatch(target, ev) catch |e| {
            p.reportError(e, name);
            return true;
        };
    }

    /// The user pressed a key: `keydown` at the focused element (else
    /// the body), `keypress` for a character, `keyup`. False when a
    /// listener prevented the default — the page should then neither
    /// type, move focus nor scroll for it. `keyFromByte` names a plain
    /// byte; the page names its own codes with `keyNamed`.
    pub fn fireKey(p: *Page, focus: ?NodeId, k: KeyInfo) bool {
        p.toInput();
        const target_id: NodeId = focus orelse bodyOrDocument(p);
        const target = p.wrapValue(target_id) catch return true;
        var ok = p.fireKeyEvent(target, "keydown", k, true);
        if (ok and k.printable) ok = p.fireKeyEvent(target, "keypress", k, true);
        _ = p.fireKeyEvent(target, "keyup", k, false);
        p.runJobs();
        return ok;
    }

    fn fireKeyEvent(p: *Page, target: Value, name: []const u8, k: KeyInfo, cancelable: bool) bool {
        const vm = p.vm;
        const ev = p.newEvent(I.keyboard_event, name, true, cancelable, true) catch return true;
        ev.internal(Slot).flags |= ev_composed;
        const props = [_]struct { n: []const u8, v: Value }{
            .{ .n = "key", .v = vm.str(k.key) catch return true },
            .{ .n = "code", .v = vm.str(k.code) catch return true },
            .{ .n = "keyCode", .v = Value.fromInt(k.key_code) },
            .{ .n = "which", .v = Value.fromInt(k.key_code) },
            .{ .n = "charCode", .v = Value.fromInt(if (std.mem.eql(u8, name, "keypress")) k.char_code else 0) },
            .{ .n = "altKey", .v = Value.fromBool(k.alt) },
            .{ .n = "ctrlKey", .v = Value.fromBool(k.ctrl) },
            .{ .n = "metaKey", .v = Value.fromBool(k.meta) },
            .{ .n = "shiftKey", .v = Value.fromBool(k.shift) },
            .{ .n = "repeat", .v = Value.fromBool(k.repeat) },
            .{ .n = "isComposing", .v = Value.false_ },
            .{ .n = "location", .v = Value.fromInt(k.location) },
        };
        // What `getModifierState` answers, kept in the event's slot.
        ev.internal(Slot).id = k.mods | (if (k.shift) keys.lock_shift else 0);
        for (props) |pr| p.setEventProp(ev, pr.n, pr.v) catch return true;
        return p.dispatch(target, ev) catch |e| {
            p.reportError(e, name);
            return true;
        };
    }

    /// Whether any listener anywhere could care about a click: the
    /// embedder may skip the dispatch when none does.
    pub fn hasListeners(p: *Page) bool {
        // (A wrapper with nothing on it dies when nothing holds it: the
        // window's own listeners are asked after too.)
        if (p.wrappers.count() > 1) return true;
        const g = p.vm.objects.getOwn(p.vm.global, .{ .symbol = p.sym_listeners }) catch return true;
        const d = p.vm.objects.getOwn(p.document_obj, .{ .symbol = p.sym_listeners }) catch return true;
        return g != null or d != null;
    }

    /// DOM Events dispatch: capture down the path, the target, bubble
    /// up. Returns !defaultPrevented.
    pub fn dispatch(p: *Page, target: Value, ev: *Object) Error!bool {
        const vm = p.vm;
        if (docOfValue(target)) |d| p.switchTo(d);
        const slot = ev.internal(Slot);
        if (slot.flags & ev_dispatching != 0) return vm.throwTypeError("the event is already being dispatched");
        slot.flags |= ev_dispatching;
        // DOM §2.9 step 25: the stop flags are cleared when a dispatch
        // ends, not when it begins (cancelBubble set before dispatching
        // stops it at once).
        defer {
            slot.flags &= ~(ev_dispatching | ev_stop | ev_stop_immediate);
            p.setEventProp(ev, "eventPhase", Value.fromInt(0)) catch {};
            p.setEventProp(ev, "currentTarget", Value.null_) catch {};
        }
        const mark = vm.heap.tempMark();
        defer vm.heap.tempRelease(mark);
        vm.heap.tempPush(ev.cell());
        try p.setEventProp(ev, "target", target);
        // The path (DOM §2.9): the target, then each node's parent as an
        // event sees it — a slotted node's slot, a shadow root's host
        // (for a composed event, or one that did not start in that
        // shadow tree) — then the window. Each entry carries the target
        // its listeners see, retargeted out of the shadow trees they
        // are not in.
        const Entry = struct { v: Value, target: Value, at_target: bool };
        var path: std.ArrayList(Entry) = .empty;
        defer path.deinit(p.a);
        var clear_target = false;
        if (p.nodeOfValue(target)) |tid| {
            const composed = slot.flags & ev_composed != 0;
            const doc = p.doc;
            const tree_root = doc.treeRoot(tid);
            var cur: NodeId = tid;
            var reached_document = tid == dom.document_id;
            var first = true;
            while (true) {
                const is_target = first;
                first = false;
                {
                    // Every node is on the path (`composedPath()` lists
                    // them), wrapped: an ancestor's wrapper costs little
                    // and lives with its node.
                    const seen = retargetNode(doc, tid, cur);
                    const sv = if (seen == tid) target else try p.wrapValue(seen);
                    try path.append(p.a, .{ .v = if (is_target) target else (try p.wrap(cur)).asValue(), .target = sv, .at_target = seen == cur });
                }
                const next: ?NodeId = blk: {
                    if (doc.assignedSlot(cur)) |sl| break :blk sl;
                    const n = doc.get(cur);
                    if (n.parent) |par| break :blk par;
                    if (n.kind == .fragment) if (n.shadow) |host| {
                        if (!composed and cur == tree_root) break :blk null;
                        break :blk host;
                    };
                    break :blk null;
                };
                cur = next orelse break;
                if (cur == dom.document_id) reached_document = true;
            }
            // The document's own window last: the page's, or a frame's
            // (its realm's global — never the page's, whatever realm runs:
            // a frame's events stay in the frame).
            const window: ?Value = if (p.cur == 0) vm.globalOf(vm.realms.items[0]).asValue() else if (p.docs.items[p.cur].owner != null and !p.docs.items[p.cur].gone) (if (p.docs.items[p.cur].realm) |r| vm.globalOf(r).asValue() else null) else null;
            if (reached_document) if (window) |wv| {
                const seen = retargetNode(doc, tid, dom.document_id);
                try path.append(p.a, .{ .v = wv, .target = if (seen == tid) target else try p.wrapValue(seen), .at_target = false });
            };
            clear_target = doc.isShadowRoot(tree_root);
        } else try path.append(p.a, .{ .v = target, .target = target, .at_target = true });
        // composedPath() reads the path while the event is dispatched.
        {
            const arr = try vm.newArray(0);
            vm.heap.tempPush(arr.cell());
            for (path.items) |e| try vm.arrayPush(arr, e.v);
            _ = try vm.objects.defineOwn(ev, .{ .symbol = p.sym_slot }, arr.asValue(), .hidden);
        }
        defer _ = vm.objects.defineOwn(ev, .{ .symbol = p.sym_slot }, Value.undefined_, .hidden) catch {};
        const bubbles = slot.flags & ev_bubbles != 0;
        // Capture: from the window down to the target's parent.
        var i: usize = path.items.len;
        while (i > 1) : (i -= 1) {
            if (slot.flags & ev_stop != 0) break;
            const e = path.items[i - 1];
            try p.setEventProp(ev, "target", e.target);
            try p.setEventProp(ev, "eventPhase", Value.fromInt(if (e.at_target) 2 else 1));
            try p.invokeListeners(e.v, ev, true);
        }
        if (slot.flags & ev_stop == 0) {
            try p.setEventProp(ev, "target", path.items[0].target);
            try p.setEventProp(ev, "eventPhase", Value.fromInt(2));
            try p.invokeListeners(path.items[0].v, ev, true);
            if (slot.flags & ev_stop == 0) try p.invokeListeners(path.items[0].v, ev, false);
        }
        // Bubble; a host the event was retargeted to hears it at its
        // target phase even when it does not bubble.
        i = 1;
        while (i < path.items.len) : (i += 1) {
            if (slot.flags & ev_stop != 0) break;
            const e = path.items[i];
            if (!bubbles and !e.at_target) continue;
            try p.setEventProp(ev, "target", e.target);
            try p.setEventProp(ev, "eventPhase", Value.fromInt(if (e.at_target) 2 else 3));
            try p.invokeListeners(e.v, ev, false);
        }
        // An event that started in a shadow tree does not show its
        // target once dispatched (DOM §2.9 step 24's clearTargets).
        try p.setEventProp(ev, "target", if (clear_target) Value.null_ else target);
        return slot.flags & ev_canceled == 0;
    }

    /// The listener list of an object: a flat array of (type, callback,
    /// flags) triples under a symbol, made on first use.
    fn listenerList(p: *Page, o: *Object, create: bool) Error!?*Object {
        const vm = p.vm;
        if (try vm.objects.getOwn(o, .{ .symbol = p.sym_listeners })) |own| {
            if (own.val.isObject()) return Vm.asObject(own.val);
        }
        if (!create) return null;
        const arr = try vm.newArray(0);
        _ = try vm.objects.defineOwn(o, .{ .symbol = p.sym_listeners }, arr.asValue(), .hidden);
        return arr;
    }

    const flag_capture: i32 = 1;
    const flag_once: i32 = 2;
    const flag_passive: i32 = 4;

    /// The `on<type>` handler of a target: a function a script set on
    /// the object (`el.onclick = f`), else the element's `on<type>`
    /// attribute compiled once into a function of `event` (cached on
    /// the wrapper under the attribute's text); the body's `onload`
    /// answers for the window's `load`. A handler returning false
    /// prevents the default.
    fn invokeHandlerAttribute(p: *Page, target: Value, ev: *Object, type_name: []const u8) Error!void {
        const vm = p.vm;
        if (!target.isObject()) return;
        var o = Vm.asObject(target);
        var node_id: ?NodeId = p.nodeOfValue(target);
        if (o == vm.global) {
            // The window's handlers live on the body element in markup.
            if (node_id == null and (std.mem.eql(u8, type_name, "load") or std.mem.eql(u8, type_name, "unload") or std.mem.eql(u8, type_name, "error"))) {
                const b = bodyOrDocument(p);
                if (b != dom.document_id) node_id = b;
            }
        }
        var name_buf: [64]u8 = undefined;
        const prop = std.fmt.bufPrint(&name_buf, "on{s}", .{type_name}) catch return;
        var handler = Value.undefined_;
        if (try vm.objects.getOwn(o, .{ .atom = try vm.atom(prop) })) |own| handler = own.val;
        if (!vm.isCallable(handler)) if (node_id) |id| {
            if (p.doc.get(id).kind == .element) if (p.doc.getAttr(id, prop)) |text| {
                // Compiled once per attribute text, on the element's wrapper.
                const w = try p.wrap(id);
                o = w;
                const cache_key = try std.fmt.allocPrint(vm.meta, "__h_{s}", .{prop});
                defer vm.meta.free(cache_key);
                var cached = Value.undefined_;
                if (try vm.objects.getOwn(w, .{ .atom = try vm.atom(cache_key) })) |own| cached = own.val;
                var stale = true;
                if (cached.isObject()) {
                    const src = try vm.get(Vm.asObject(cached), .{ .atom = try vm.atom("src") }, cached);
                    if (src.isString()) {
                        var buf: [4096]u8 = undefined;
                        const t = js.builtins.utf8Buf(vm, Vm.asString(src), &buf) catch "";
                        defer if (t.len > 0 and t.ptr != &buf) vm.meta.free(t);
                        stale = !std.mem.eql(u8, t, text);
                    }
                    if (!stale) handler = try vm.get(Vm.asObject(cached), .{ .atom = try vm.atom("fn") }, cached);
                }
                if (stale) {
                    const source = try std.fmt.allocPrint(vm.meta, "(function (event) {{\n{s}\n}})", .{text});
                    defer vm.meta.free(source);
                    handler = p.evalSource(source) catch Value.undefined_;
                    if (vm.isCallable(handler)) {
                        const rec = try vm.newObject();
                        try vm.defineValue(rec, "src", try vm.str(text), .default);
                        try vm.defineValue(rec, "fn", handler, .default);
                        _ = try vm.objects.defineOwn(w, .{ .atom = try vm.atom(cache_key) }, rec.asValue(), .hidden);
                    }
                }
            };
        };
        if (!vm.isCallable(handler)) return;
        const this_v = if (node_id) |id| try p.wrapValue(id) else target;
        if (p.reporting == ev and Vm.asObject(target) == vm.global) {
            // HTML §8.1.8.1: the window's `onerror` is called with the
            // message, source, line, column and error, and returning true
            // cancels the event.
            var args: [5]Value = undefined;
            for ([_][]const u8{ "message", "filename", "lineno", "colno", "error" }, 0..) |k, i| args[i] = try vm.get(ev, .{ .atom = try vm.atom(k) }, ev.asValue());
            const r = vm.call(handler, this_v, &args) catch |e| switch (e) {
                error.OutOfMemory => return e,
                error.Exception => {
                    var buf: [512]u8 = undefined;
                    const t = p.exceptionText(&buf);
                    vm.exception = Value.undefined_;
                    p.logf(.err, "script: uncaught {s} (in onerror)", .{t});
                    return;
                },
            };
            if (r.isBool() and r.asBool()) ev.internal(Slot).flags |= ev_canceled;
            return;
        }
        const r = vm.call(handler, this_v, &.{ev.asValue()}) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.Exception => {
                p.reportError(error.Exception, prop);
                return;
            },
        };
        if (r.isBool() and !r.asBool()) {
            const s = ev.internal(Slot);
            if (s.flags & ev_cancelable != 0) s.flags |= ev_canceled;
        }
    }

    /// Compile and run an expression source, for a handler attribute;
    /// the value of the script (its last expression).
    fn evalSource(p: *Page, source: []const u8) Error!Value {
        const vm = p.vm;
        const code = js.compiler.compile(vm.meta, &vm.heap, &vm.strings, source, .{ .name = "an event handler attribute" }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => {
                p.script_errors += 1;
                p.logf(.err, "script: SyntaxError: {s} (in an event handler attribute)", .{js.compiler.last_error});
                return Value.undefined_;
            },
        };
        return js.interp.runScript(vm, code, vm.global.asValue(), null, null, Value.undefined_);
    }

    fn invokeListeners(p: *Page, target: Value, ev: *Object, capture: bool) Error!void {
        const vm = p.vm;
        if (!target.isObject()) return;
        const o = Vm.asObject(target);
        if (!capture) {
            const slot = ev.internal(Slot);
            if (slot.flags & ev_stop_immediate == 0) {
                var tbuf: [64]u8 = undefined;
                const tv = try vm.get(ev, .{ .atom = try vm.atom("type") }, ev.asValue());
                if (tv.isString()) {
                    const tn = js.builtins.utf8Clip(vm, Vm.asString(tv), &tbuf);
                    try p.setEventProp(ev, "currentTarget", target);
                    try p.invokeHandlerAttribute(target, ev, tn);
                }
            }
        }
        const list = (try p.listenerList(o, false)) orelse return;
        // A snapshot: listeners added during dispatch do not run now.
        var snap: std.ArrayList(Value) = .empty;
        defer snap.deinit(p.a);
        try vm.listFromArrayLike(list.asValue(), &snap);
        // The snapshot's cells are rooted for the calls (a listener may
        // remove another, and the collector may run inside a listener).
        const snap_mark = vm.heap.tempMark();
        defer vm.heap.tempRelease(snap_mark);
        for (snap.items) |v| if (v.isCell()) vm.heap.tempPush(v.asCell());
        const type_v = try vm.get(ev, .{ .atom = try vm.atom("type") }, ev.asValue());
        const slot = ev.internal(Slot);
        var k: usize = 0;
        while (k + 2 < snap.items.len) : (k += 3) {
            if (slot.flags & ev_stop_immediate != 0) break;
            const flags: i32 = if (snap.items[k + 2].isNumber()) @intFromFloat(snap.items[k + 2].asNumber()) else 0;
            if (((flags & flag_capture) != 0) != capture) continue;
            if (!vm.isStrictlyEqual(snap.items[k], type_v)) continue;
            const cb = snap.items[k + 1];
            // Still registered? (removed during this dispatch = skipped)
            if (!try p.hasListener(list, snap.items[k], cb, flags)) continue;
            if (flags & flag_once != 0) try p.removeListener(list, snap.items[k], cb, flags);
            try p.setEventProp(ev, "currentTarget", target);
            // A passive listener's preventDefault does nothing (DOM §2.10).
            if (flags & flag_passive != 0) slot.flags |= ev_in_passive;
            defer slot.flags &= ~ev_in_passive;
            const r: Error!Value = if (vm.isCallable(cb)) vm.callRooted(cb, target, &.{ev.asValue()}) else blk: {
                if (!cb.isObject()) break :blk Value.undefined_;
                const h = try vm.get(Vm.asObject(cb), .{ .atom = try vm.atom("handleEvent") }, cb);
                if (!vm.isCallable(h)) break :blk Value.undefined_;
                if (h.isCell()) vm.heap.tempPush(h.asCell());
                break :blk vm.callRooted(h, cb, &.{ev.asValue()});
            };
            _ = r catch |e| switch (e) {
                error.OutOfMemory => return e,
                // Reported (an error event at the window), and the
                // dispatch goes on to the next listener.
                error.Exception => p.reportError(error.Exception, "in a listener"),
            };
        }
    }

    fn hasListener(p: *Page, list: *Object, type_v: Value, cb: Value, flags: i32) Error!bool {
        const vm = p.vm;
        const n = Vm.arrayLength(list);
        var k: u32 = 0;
        while (k + 2 < n) : (k += 3) {
            const t = try vm.get(list, .{ .index = k }, list.asValue());
            const c = try vm.get(list, .{ .index = k + 1 }, list.asValue());
            const f = try vm.get(list, .{ .index = k + 2 }, list.asValue());
            const ff: i32 = if (f.isNumber()) @intFromFloat(f.asNumber()) else 0;
            if (vm.isStrictlyEqual(t, type_v) and vm.isStrictlyEqual(c, cb) and (ff & flag_capture) == (flags & flag_capture)) return true;
        }
        return false;
    }

    fn removeListener(p: *Page, list: *Object, type_v: Value, cb: Value, flags: i32) Error!void {
        const vm = p.vm;
        var items: std.ArrayList(Value) = .empty;
        defer items.deinit(p.a);
        try vm.listFromArrayLike(list.asValue(), &items);
        var out: std.ArrayList(Value) = .empty;
        defer out.deinit(p.a);
        var k: usize = 0;
        while (k + 2 < items.items.len) : (k += 3) {
            const ff: i32 = if (items.items[k + 2].isNumber()) @intFromFloat(items.items[k + 2].asNumber()) else 0;
            const same = vm.isStrictlyEqual(items.items[k], type_v) and vm.isStrictlyEqual(items.items[k + 1], cb) and (ff & flag_capture) == (flags & flag_capture);
            if (same) continue;
            try out.appendSlice(p.a, items.items[k .. k + 3]);
        }
        // Rewrite in place.
        _ = try vm.set(list, .{ .atom = vm.atoms.length }, Value.fromInt(0), list.asValue());
        for (out.items) |v| try vm.arrayPush(list, v);
    }

    // -------------------------------------------------------- timers

    /// Run every timer and animation frame due at `now_ms`, in order;
    /// true when any ran. Microtasks run after each.
    pub fn runDue(p: *Page, now_ms: f64) bool {
        return p.runDueUntil(now_ms, null);
    }

    /// `runDue` within a budget: no further task starts once the page's
    /// clock (`now`) reaches `deadline` — what is left is due at once
    /// (`nextDue`), for the embedder's next turn, after it has looked
    /// for input and rendered. A task is never cut: a script runs to its
    /// end; the budget bounds how many follow it (a storm of zero-delay
    /// timers, a queue of inserted scripts) before the loop turns.
    pub fn runDueUntil(p: *Page, now_ms: f64, deadline: ?f64) bool {
        return p.runDueWith(now_ms, deadline, true);
    }

    /// The tasks due now within the budget, and no animation frame: those
    /// run at the rendering opportunity (`runFrames`), the embedder's.
    pub fn runTasksUntil(p: *Page, now_ms: f64, deadline: ?f64) bool {
        return p.runDueWith(now_ms, deadline, false);
    }

    /// HTML §8.1.7.3 "update the rendering" step 13, "run the animation
    /// frame callbacks": every callback asked for before this frame, in
    /// order, with the frame's time; one asked for in one is the next
    /// frame's. The embedder runs them first in its rendering, before
    /// style, layout and paint. True when any ran.
    pub fn runFrames(p: *Page, now_ms: f64) bool {
        p.resetDoc();
        const task_was = p.task;
        defer p.task = task_was;
        const limit_id = p.next_timer;
        var ran = false;
        while (true) {
            var best: ?usize = null;
            for (p.timers.items, 0..) |t, k| {
                if (!t.raf or t.id >= limit_id) continue;
                if (best == null or t.id < p.timers.items[best.?].id) best = k;
            }
            const k = best orelse break;
            var t = p.timers.orderedRemove(k);
            ran = true;
            const vm = p.vm;
            const mark = vm.heap.tempMark();
            defer vm.heap.tempRelease(mark);
            if (t.func.isCell()) vm.heap.tempPush(t.func.asCell());
            t.args[0] = Value.fromF64(now_ms);
            p.resetDoc();
            p.task = .animation_frame;
            p.last_task_name = "an animation frame";
            _ = vm.callRooted(t.func, vm.global.asValue(), t.args[0..1]) catch |e| p.reportError(e, "an animation frame");
            p.runJobs();
        }
        return ran;
    }

    /// Animation frame callbacks wait for a rendering opportunity.
    pub fn framesWanted(p: *const Page) bool {
        for (p.timers.items) |t| if (t.raf) return true;
        return false;
    }

    /// When the next task is due (a timer, a message, an inserted script;
    /// not an animation frame), or null.
    pub fn nextTaskDue(p: *Page) ?f64 {
        if (p.pending_loads.items.len > 0 or p.pendingScriptReady() or p.importsDue() or p.posted.items.len > 0 or p.frame_navs.items.len > 0) return p.now();
        if (p.scroll_owed or p.resize_owed or p.frame_steps_owed or p.scrolled_elements.items.len > 0) return p.now();
        var best: ?f64 = p.scrollend_at;
        for (p.timers.items) |t| if (!t.raf and (best == null or t.when < best.?)) {
            best = t.when;
        };
        return best;
    }

    fn runDueWith(p: *Page, now_ms: f64, deadline: ?f64, frames: bool) bool {
        p.resetDoc();
        const task_was = p.task;
        defer p.task = task_was;
        p.task = .script;
        var ran = p.runResizeSteps();
        ran = p.runScrollSteps(now_ms) or ran;
        if (p.frame_steps_owed) {
            p.frame_steps_owed = false;
            p.frameViewportSteps();
            p.runJobs();
            p.hostElementEvents();
            ran = true;
        }
        // Scripts a script inserted, in order, each once its bytes are in.
        while (p.pending_scripts.items.len > 0) {
            if (ran and p.pastDeadline(deadline)) return ran;
            if (!p.pendingScriptReady()) break;
            const item = p.pending_scripts.orderedRemove(0);
            ran = true;
            p.last_task_name = "an inserted script";
            if (item.doc >= p.docs.items.len) continue;
            p.switchTo(item.doc);
            if (item.id >= p.doc.nodes.len or p.doc.get(item.id).kind != .element) continue;
            p.runInsertedScript(item.id);
            p.resetDoc();
        }
        // The `import()`s whose modules are in, each a task.
        if (p.importsDue() and !(ran and p.pastDeadline(deadline))) {
            ran = true;
            p.last_task_name = "an import";
            p.resetDoc();
            js.module.retryImports(p.vm) catch {};
            p.runJobs();
        }
        p.sweepFrames();
        // A frame torn down: its realm and its document's arena go back
        // now, between tasks (no code of it on the stack).
        if (p.torn_pending) {
            p.torn_pending = false;
            p.vm.heap.collect();
            p.releaseDocuments();
        }
        // Frames navigated (`location` set in or of one): each a task.
        while (p.frame_navs.items.len > 0) {
            if (ran and p.pastDeadline(deadline)) return ran;
            const nav = p.frame_navs.orderedRemove(0);
            ran = true;
            p.last_task_name = "a frame's navigation";
            p.runFrameNav(nav);
        }
        // Frames and pictures inserted since: loaded, then their `load`.
        while (p.pending_loads.items.len > 0) {
            if (ran and p.pastDeadline(deadline)) return ran;
            const item = p.pending_loads.orderedRemove(0);
            ran = true;
            p.last_task_name = "a load event";
            p.runPendingLoad(item);
        }
        // Messages posted before this turn, each its own task; one a
        // handler posts is the next turn's (a scheduler that loops by
        // posting to itself gives the loop back between slices).
        const n_posted = p.posted.items.len;
        for (0..n_posted) |_| {
            if (p.posted.items.len == 0) break;
            if (ran and p.pastDeadline(deadline)) return ran;
            const f = p.posted.orderedRemove(0);
            ran = true;
            p.last_task_name = "a posted message";
            const vm = p.vm;
            const mark = vm.heap.tempMark();
            defer vm.heap.tempRelease(mark);
            if (f.isCell()) vm.heap.tempPush(f.asCell());
            p.resetDoc();
            p.task = .message;
            _ = vm.callRooted(f, vm.global.asValue(), &.{}) catch |e| p.reportError(e, "a posted message");
            p.runJobs();
        }
        // The timers that exist now: one a callback sets runs on a later
        // turn even when it is due at once (an animation frame asked for
        // in an animation frame is the next frame's; a page that polls
        // with a zero timeout gives the loop back between polls).
        const limit_id = p.next_timer;
        while (true) {
            // The earliest due timer, by (when, id).
            var best: ?usize = null;
            for (p.timers.items, 0..) |t, k| {
                if (t.when > now_ms or t.id >= limit_id or (t.raf and !frames)) continue;
                if (best == null or t.when < p.timers.items[best.?].when or (t.when == p.timers.items[best.?].when and t.id < p.timers.items[best.?].id)) best = k;
            }
            const k = best orelse break;
            if (ran and p.pastDeadline(deadline)) return ran;
            var t = p.timers.items[k];
            p.last_task_name = if (t.raf) "an animation frame" else "a timer";
            if (t.interval) |iv| {
                p.timers.items[k].when = now_ms + iv;
            } else {
                _ = p.timers.orderedRemove(k);
            }
            ran = true;
            const vm = p.vm;
            const mark = vm.heap.tempMark();
            defer vm.heap.tempRelease(mark);
            if (t.func.isCell()) vm.heap.tempPush(t.func.asCell());
            if (t.raf) {
                t.args[0] = Value.fromF64(now_ms);
                t.argc = 1;
            }
            p.resetDoc();
            p.timer_nesting = t.nesting;
            p.task = if (t.raf) .animation_frame else .timer;
            _ = vm.callRooted(t.func, vm.global.asValue(), t.args[0..t.argc]) catch |e| p.reportError(e, if (t.raf) "an animation frame" else "a timer");
            if (vm.terminating) p.noteOffender(t.func);
            p.timer_nesting = 0;
            p.runJobs();
        }
        return ran;
    }

    /// An idle period (requestIdleCallback §5 "start an idle period"):
    /// the callbacks asked for before it run until the page's clock
    /// reaches `deadline` (the embedder's: no input waiting, no task due
    /// before it, at most 50 ms on), each seeing the time left. A
    /// callback asked for inside it waits for the next one.
    /// What came of a script's request started without waiting
    /// (`Host.start`): the prelude's `__netDeliver` hears it and moves
    /// the request on — a `fetch` resolves with the head (Fetch §5.6
    /// step 12's "process response"), its body's stream takes each chunk
    /// (Fetch §4.6 "process response body" chunk by chunk), an
    /// XMLHttpRequest's states and progress events fire (XHR §3.6.6).
    /// A task of its own (HTML §8.1.7.2's networking task source), with
    /// its microtask checkpoint, unless `nested`: a synchronous request's
    /// arrivals, inside the script that waits for them.
    pub fn netDeliver(p: *Page, id: u32, d: NetDelivery, nested: bool) void {
        const vm = p.vm;
        const task_was = p.task;
        defer p.task = task_was;
        // The realm that started it: its own `__netDeliver` holds the
        // request's sink (each realm's prelude has its own). Delivered in
        // whatever realm the loop was in, a frame's answer was lost in
        // the page's, and the page's in a frame's (2026-12-19).
        const owner: u32 = p.net_realms.get(id) orelse 0;
        if (std.meta.activeTag(d) == .end) _ = p.net_realms.remove(id);
        if (owner >= p.docs.items.len or (owner != 0 and (p.docs.items[owner].gone or p.docs.items[owner].realm == null))) return;
        const saved_realm = vm.realm;
        const saved_doc = p.cur;
        defer {
            vm.switchRealm(saved_realm);
            p.switchTo(saved_doc);
        }
        if (owner == 0) vm.switchRealm(vm.realms.items[0]) else vm.switchRealm(p.docs.items[owner].realm.?);
        p.switchTo(owner);
        if (!nested) p.task = .network;
        const f = vm.get(vm.global, .{ .atom = vm.atom("__netDeliver") catch return }, vm.global.asValue()) catch return;
        if (!vm.isCallable(f)) return;
        const mark = vm.heap.tempMark();
        defer vm.heap.tempRelease(mark);
        var args: [5]Value = @splat(Value.undefined_);
        args[0] = Value.fromInt(@intCast(id));
        switch (d) {
            .head => |h| {
                args[1] = Value.fromInt(0);
                args[2] = Value.fromInt(h.status);
                args[3] = vm.str(h.url) catch return;
                vm.heap.tempPush(args[3].asCell());
                args[4] = Value.fromBool(h.redirected);
                const ct = vm.str(h.ct) catch return;
                vm.heap.tempPush(ct.asCell());
                const hs = vm.str(h.headers) catch return;
                vm.heap.tempPush(hs.asCell());
                var all: [8]Value = undefined;
                @memcpy(all[0..5], &args);
                all[5] = ct;
                all[6] = hs;
                all[7] = Value.fromBool(h.@"opaque");
                _ = vm.callRooted(f, vm.global.asValue(), &all) catch |e| p.reportError(e, "a network answer");
            },
            .chunk => |bytes| {
                args[1] = Value.fromInt(1);
                const s = vm.strings.fromLatin1(bytes) catch return;
                args[2] = Value.fromCell(s.cell());
                vm.heap.tempPush(args[2].asCell());
                _ = vm.callRooted(f, vm.global.asValue(), args[0..3]) catch |e| p.reportError(e, "a network answer");
            },
            .end => |why| {
                args[1] = Value.fromInt(2);
                if (why) |w| {
                    args[2] = vm.str(w) catch return;
                    vm.heap.tempPush(args[2].asCell());
                } else args[2] = Value.null_;
                _ = vm.callRooted(f, vm.global.asValue(), args[0..3]) catch |e| p.reportError(e, "a network answer");
            },
        }
        if (!nested) p.runJobs();
    }

    pub fn runIdle(p: *Page, deadline: f64) void {
        if (!p.idle_wanted) return;
        p.idle_wanted = false;
        const vm = p.vm;
        const saved_realm = vm.realm;
        defer {
            vm.switchRealm(saved_realm);
            p.resetDoc();
        }
        p.switchTo(0);
        const task_was = p.task;
        defer p.task = task_was;
        p.task = .idle_callback;
        p.last_task_name = "an idle callback";
        const f = vm.get(vm.global, .{ .atom = vm.atom("__idleRun") catch return }, vm.global.asValue()) catch return;
        if (!vm.isCallable(f)) return;
        const mark = vm.heap.tempMark();
        defer vm.heap.tempRelease(mark);
        const left = vm.callRooted(f, vm.global.asValue(), &.{Value.fromF64(deadline)}) catch |e| {
            p.reportError(e, "an idle callback");
            p.runJobs();
            return;
        };
        p.runJobs();
        if (left.isNumber() and left.asNumber() > 0) p.idle_wanted = true;
    }

    fn pastDeadline(p: *Page, deadline: ?f64) bool {
        const d = deadline orelse return false;
        return p.now() >= d;
    }

    /// When the next timer is due, or null with none pending.
    pub fn nextDue(p: *Page) ?f64 {
        if (p.pending_loads.items.len > 0 or p.pendingScriptReady() or p.importsDue() or p.posted.items.len > 0 or p.frame_navs.items.len > 0) return p.now();
        if (p.scroll_owed or p.resize_owed or p.frame_steps_owed or p.scrolled_elements.items.len > 0) return p.now();
        var best: ?f64 = p.scrollend_at;
        for (p.timers.items) |t| if (best == null or t.when < best.?) {
            best = t.when;
        };
        return best;
    }

    pub fn pendingTimers(p: *Page) usize {
        return p.timers.items.len;
    }

    fn addTimer(p: *Page, func: Value, args: []const Value, delay_in: f64, interval: bool, raf: bool) Error!Value {
        // HTML §8.6 "timer initialization steps": nested more than five
        // deep, a timeout of under 4 ms is 4 ms (a page polling with
        // setTimeout(f, 0) from f moves the clock along).
        const level = p.timer_nesting;
        // A function stopped `offender_limit` times is not run again.
        if (p.n_offenders > 0 and p.bannedTimer(func)) {
            p.next_timer += 1;
            return Value.fromInt(@intCast(p.next_timer - 1));
        }
        const delay = if (!raf and level > 5 and delay_in < 4) 4 else delay_in;
        var t: Timer = .{ .id = p.next_timer, .when = p.now() + @max(0, delay), .interval = if (interval) @max(4, delay) else null, .func = func, .args = @splat(Value.undefined_), .argc = 0, .raf = raf, .nesting = level +| 1 };
        p.next_timer += 1;
        for (args, 0..) |a, k| if (k < 4) {
            t.args[k] = a;
            t.argc += 1;
        };
        try p.timers.append(p.a, t);
        return Value.fromInt(@intCast(t.id));
    }

    fn removeTimer(p: *Page, id: u32) void {
        for (p.timers.items, 0..) |t, k| if (t.id == id) {
            _ = p.timers.orderedRemove(k);
            return;
        };
    }

    // ----------------------------------------------------- utilities

    /// The node a wrapper value stands for, or null for anything else.
    /// The node a wrapper stands for, in the current document: a node of
    /// another of the page's documents is adopted — copied over, as the
    /// DOM adopts across documents (identity does not survive the copy).
    fn nodeOfValue(p: *Page, v: Value) ?NodeId {
        if (!v.isObject()) return null;
        const o = Vm.asObject(v);
        if (o.class != .dom) return null;
        const s = o.internal(Slot);
        if (s.kind != slot_node) return null;
        if (s.doc != p.cur) return null;
        return s.id;
    }

    /// A node argument that is going to be inserted: one of another of
    /// the page's documents is adopted — copied over, as the DOM adopts
    /// across documents (identity does not survive the copy).
    fn adoptArg(p: *Page, v: Value) ?NodeId {
        if (!v.isObject()) return null;
        const o = Vm.asObject(v);
        if (o.class != .dom) return null;
        const s = o.internal(Slot);
        if (s.kind != slot_node) return null;
        if (s.doc != p.cur) {
            if (s.doc >= p.docs.items.len) return null;
            const from = p.docs.items[s.doc].doc;
            // Detached from where it was, copied here; the wrapper follows
            // the copy, so the script's reference is the adopted node.
            if (from.get(s.id).parent != null) from.detach(s.id);
            const copy = adopt(p, from, s.id) catch return null;
            const old_key = (@as(u64, s.doc) << 32) | s.id;
            _ = p.wrappers.remove(old_key);
            s.doc = p.cur;
            s.id = copy;
            p.wrappers.put(p.a, p.key(copy), o) catch {};
            return copy;
        }
        return s.id;
    }

    /// A node argument the operation belongs to (a range's point, a
    /// traversal's root): the current document becomes the node's.
    fn nodeSwitching(p: *Page, v: Value) ?NodeId {
        if (!v.isObject()) return null;
        const o = Vm.asObject(v);
        if (o.class != .dom) return null;
        const s = o.internal(Slot);
        if (s.kind != slot_node) return null;
        p.switchTo(s.doc);
        return s.id;
    }

    /// The document index of a node wrapper, or null.
    fn docOfValue(v: Value) ?u32 {
        if (!v.isObject()) return null;
        const o = Vm.asObject(v);
        if (o.class != .dom) return null;
        return o.internal(Slot).doc;
    }

    /// Mark the DOM changed (the page's own document: the others are
    /// not laid out).
    fn touch(p: *Page) void {
        p.touchAt(.document, dom.document_id, "");
    }

    /// A change of `kind` at `node` (for a removal, the parent it left):
    /// none at all when the node is outside the document, which nothing
    /// laid out can see — Reddit's components fill templates and build
    /// fragments before inserting them, and every such change asked for
    /// a relayout (2026-12-17).
    fn touchAt(p: *Page, kind: Change.Kind, node: NodeId, name: []const u8) void {
        const child = p.pend_child;
        const next = p.pend_next;
        p.pend_next = null;
        const pkeys = p.pend_keys;
        p.pend_child = 0;
        p.pend_keys = null;
        if (p.cur != 0) {
            // A frame's document: its host lays it out again whole
            // (`web.frameview`), so the change is only that it changed.
            const e = &p.docs.items[p.cur];
            if (e.owner != null and !e.gone and (node == dom.document_id or node >= p.doc.nodes.len or p.doc.isConnected(node))) {
                e.changed = true;
                p.frames_dirty = true;
            }
            return;
        }
        if (node != dom.document_id and node < p.doc.nodes.len and !p.doc.isConnected(node)) return;
        // The record a host's restyle reads (`web.invalidate`).
        var rec: invalidate.Change = .{
            .node = node,
            .child = child,
            .next = if (next) |nx| nx else 0,
            .next_known = next != null,
            .kind = switch (kind) {
                .attribute, .attribute_removed => .attribute,
                .inserted => .inserted,
                .removed => .removed,
                .text => .text,
                .focus => .focus,
                .shadow_root => .shadow_root,
                .defined => .defined,
                .value => .value,
                .checked => .checked,
                // A sheet's change is read through the sheets (the host's
                // list changes, and everything restyles); a document's title
                // shows nowhere in it; reclaimed nodes were not in it.
                .sheet, .title, .reclaim => .title,
                .none, .form_reset, .document => .other,
            },
        };
        if (kind == .attribute or kind == .attribute_removed) {
            rec.setName(name);
            rec.keys = pkeys;
        }
        if (kind == .focus) rec.node = if (p.doc.focused) |f| f else 0;
        p.record(rec);
        p.changes +|= 1;
        if (!p.unseen and paintsUnseen(p.doc, kind, node, name)) p.unseen = true;
        if (!p.dirty) {
            p.change = .{ .kind = kind, .node = node, .task = p.task };
            const n = @min(name.len, p.change.name_buf.len);
            @memcpy(p.change.name_buf[0..n], name[0..n]);
            p.change.name_len = @intCast(n);
        }
        p.dirty = true;
        switch (kind) {
            .attribute => p.noteKeys(node),
            .document => p.key_roots_all = true,
            else => {},
        }
    }

    /// Whether a change can alter what is painted without any box, any
    /// box's painted style or any run of text changing: a picture's
    /// source, a control's value or state, an inline `<svg>`'s inside
    /// (drawn from its markup), the focus ring — what a host's damage
    /// comparison of two layouts (`web.damage`) cannot see.
    fn paintsUnseen(doc: *const dom.Document, kind: Change.Kind, node: NodeId, name: []const u8) bool {
        switch (kind) {
            .attribute, .attribute_removed, .text, .inserted, .removed => {},
            .sheet, .defined, .title, .shadow_root => return false,
            else => return true,
        }
        // Only an element's own presentation is read without a box:
        // `class`, `style` and the rest reach the screen through styles.
        if (kind == .attribute or kind == .attribute_removed) {
            const plain = [_][]const u8{ "class", "style", "id", "hidden", "dir", "lang", "title" };
            for (plain) |n| if (std.ascii.eqlIgnoreCase(name, n)) {
                // Still: inside an svg, a class changes the drawing.
                if (doc.get(node).namespace != .svg) return false;
            };
        }
        var cur: ?NodeId = node;
        while (cur) |c| : (cur = doc.get(c).parent) {
            const n = doc.get(c);
            if (n.kind != .element) continue;
            if (n.namespace == .svg or n.namespace == .mathml) return true;
            const replaced = [_][]const u8{ "img", "input", "textarea", "select", "option", "optgroup", "canvas", "video", "iframe", "object", "embed", "picture", "source", "progress", "meter", "datalist" };
            for (replaced) |r| if (doc.isHtml(c, r)) return true;
            // Only the node itself and its ancestors up to the first
            // ordinary element matter for an attribute.
            if (kind == .attribute or kind == .attribute_removed) if (c != node) return false;
        }
        return false;
    }

    /// A subtree of the document that may hold keys it did not have.
    fn noteKeys(p: *Page, node: NodeId) void {
        if (p.cur != 0 or p.key_roots_all) return;
        for (p.key_roots[0..p.n_key_roots]) |r| if (r == node) return;
        if (p.n_key_roots == p.key_roots.len) {
            p.key_roots_all = true;
            return;
        }
        p.key_roots[p.n_key_roots] = node;
        p.n_key_roots += 1;
    }

    /// The subtrees changes put keys into since the last call (null:
    /// the whole document, too many to list), and forget them. Valid
    /// until the next change.
    pub fn takeKeyRoots(p: *Page) ?[]const NodeId {
        const all = p.key_roots_all;
        const n = p.n_key_roots;
        p.key_roots_all = false;
        p.n_key_roots = 0;
        return if (all) null else p.key_roots[0..n];
    }

    fn markSheets(p: *Page) void {
        if (p.cur == 0) p.sheets_dirty = true;
    }

    // ---------------------------------------------- mutation records

    /// A mutation at `node`: every observer watching it (or, with
    /// `subtree`, an ancestor) for this kind gets a record, and the
    /// delivery microtask is queued once.
    fn notify(p: *Page, kind: MutationKind, node: NodeId, attr: ?[]const u8, added: []const NodeId, removed: []const NodeId) void {
        p.notifyWith(kind, node, attr, added, removed, .{});
    }

    /// What a record says beyond its kind and nodes: the value before
    /// (an attribute's, a text's) and the siblings around a child-list
    /// change.
    const MutationExtra = struct { old: ?[]const u8 = null, prev: ?NodeId = null, next: ?NodeId = null };

    fn notifyWith(p: *Page, kind: MutationKind, node: NodeId, attr: ?[]const u8, added: []const NodeId, removed: []const NodeId, extra: MutationExtra) void {
        if (p.observers.items.len == 0) return;
        p.notifyInner(kind, node, attr, added, removed, extra) catch {};
    }

    /// DOM §4.3.2 "queue a mutation record": the interested observers —
    /// a registration on the node or, with `subtree`, on an ancestor,
    /// for this kind (an attribute in its `attributeFilter`) — each get
    /// one record, with the old value if any of its registrations asks.
    fn notifyInner(p: *Page, kind: MutationKind, node: NodeId, attr: ?[]const u8, added: []const NodeId, removed: []const NodeId, extra: MutationExtra) Error!void {
        const vm = p.vm;
        var interested: std.ArrayList(struct { observer: Value, old: bool }) = .empty;
        defer interested.deinit(p.a);
        for (p.observers.items) |ob| {
            const wants = switch (kind) {
                .child_list => ob.child_list,
                .attributes => ob.attributes,
                .character_data => ob.character_data,
            };
            if (!wants) continue;
            if (ob.doc != p.cur) continue;
            if (ob.target != node and !(ob.subtree and isAncestor(p.doc, ob.target, node))) continue;
            if (kind == .attributes) if (ob.filter) |f| {
                const name = attr orelse continue;
                var listed = false;
                for (f) |n| if (std.mem.eql(u8, n, name)) {
                    listed = true;
                };
                if (!listed) continue;
            };
            const old = switch (kind) {
                .attributes => ob.attribute_old_value,
                .character_data => ob.character_data_old_value,
                .child_list => false,
            };
            var found = false;
            for (interested.items) |*it| if (vm.isStrictlyEqual(it.observer, ob.observer)) {
                it.old = it.old or old;
                found = true;
            };
            if (!found) try interested.append(p.a, .{ .observer = ob.observer, .old = old });
        }
        for (interested.items) |it| {
            const rec = try vm.newObject();
            const mark = vm.heap.tempMark();
            defer vm.heap.tempRelease(mark);
            vm.heap.tempPush(rec.cell());
            try vm.defineValue(rec, "type", try vm.str(switch (kind) {
                .child_list => "childList",
                .attributes => "attributes",
                .character_data => "characterData",
            }), .default);
            try vm.defineValue(rec, "target", try p.wrapValue(node), .default);
            try vm.defineValue(rec, "addedNodes", try nodeList(vm, added), .default);
            try vm.defineValue(rec, "removedNodes", try nodeList(vm, removed), .default);
            try vm.defineValue(rec, "attributeName", if (attr) |a| try vm.str(a) else Value.null_, .default);
            try vm.defineValue(rec, "attributeNamespace", Value.null_, .default);
            try vm.defineValue(rec, "oldValue", if (it.old and extra.old != null) try vm.str(extra.old.?) else Value.null_, .default);
            try vm.defineValue(rec, "previousSibling", try p.wrapValue(extra.prev), .default);
            try vm.defineValue(rec, "nextSibling", try p.wrapValue(extra.next), .default);
            try p.mutation_records.append(p.a, .{ .observer = it.observer, .record = rec.asValue() });
        }
        if (p.mutation_records.items.len > 0 and !p.delivery_queued and p.deliver_fn.isObject()) {
            p.delivery_queued = true;
            try vm.jobs.append(vm.meta, .{ .func = p.deliver_fn, .args = .{ Value.undefined_, Value.undefined_, Value.undefined_ }, .argc = 0 });
        }
    }

    /// The records queued for `observer` (all of them with null), as an
    /// array, and gone from the queue.
    fn takeRecordsFor(p: *Page, observer: ?Value) Error!Value {
        const vm = p.vm;
        const arr = try vm.newArray(0);
        const mark = vm.heap.tempMark();
        defer vm.heap.tempRelease(mark);
        vm.heap.tempPush(arr.cell());
        var i: usize = 0;
        while (i < p.mutation_records.items.len) {
            const r = p.mutation_records.items[i];
            if (observer == null or vm.isStrictlyEqual(r.observer, observer.?)) {
                try vm.arrayPush(arr, r.record);
                _ = p.mutation_records.orderedRemove(i);
            } else i += 1;
        }
        return arr.asValue();
    }

    // ------------------------------------------- live ranges, iterators

    /// The live ranges rooted while a mutation walks them (they are weak
    /// otherwise, and the walk allocates); the mark to release.
    fn rootRanges(p: *Page) usize {
        const mark = p.vm.heap.tempMark();
        for (p.ranges.items) |rv| if (rv.isCell()) p.vm.heap.tempPush(rv.asCell());
        return mark;
    }

    /// `count` children inserted into `parent` at `index`: boundary
    /// points in the parent past the index move by count.
    fn rangesOnInsert(p: *Page, parent: NodeId, index: usize, count: usize) void {
        const vm = p.vm;
        const ranges_mark = p.rootRanges();
        defer p.vm.heap.tempRelease(ranges_mark);
        for (p.ranges.items) |rv| {
            const o = Vm.asObject(rv);
            if (o.internal(Slot).doc != p.cur) continue;
            var st = rangeState(vm, rv) catch continue;
            var changed = false;
            if (st.sc == parent and st.so > index) {
                st.so += count;
                changed = true;
            }
            if (st.ec == parent and st.eo > index) {
                st.eo += count;
                changed = true;
            }
            if (changed) setRangeState(vm, rv, st) catch {};
        }
    }

    /// `id` about to leave `parent`: points inside it go to its place;
    /// points in the parent past it move back by one. Iterators whose
    /// reference is inside it move as the DOM says.
    fn rangesOnRemove(p: *Page, id: NodeId, parent: NodeId) void {
        const vm = p.vm;
        const index = childIndex(p.doc, id);
        const ranges_mark = p.rootRanges();
        defer p.vm.heap.tempRelease(ranges_mark);
        for (p.ranges.items) |rv| {
            const o = Vm.asObject(rv);
            if (o.internal(Slot).doc != p.cur) continue;
            var st = rangeState(vm, rv) catch continue;
            var changed = false;
            if (st.sc == id or isAncestor(p.doc, id, st.sc)) {
                st.sc = parent;
                st.so = index;
                changed = true;
            }
            if (st.ec == id or isAncestor(p.doc, id, st.ec)) {
                st.ec = parent;
                st.eo = index;
                changed = true;
            }
            if (st.sc == parent and st.so > index) {
                st.so -= 1;
                changed = true;
            }
            if (st.ec == parent and st.eo > index) {
                st.eo -= 1;
                changed = true;
            }
            if (changed) setRangeState(vm, rv, st) catch {};
        }
        for (p.iterators.items) |iv| {
            const o = Vm.asObject(iv);
            if (o.internal(Slot).doc != p.cur) continue;
            const ref_v = slotGet(vm, o, "__ref") catch continue;
            const ref = p.nodeOfValue(ref_v) orelse continue;
            if (!(ref == id or isAncestor(p.doc, id, ref))) continue;
            const root = o.internal(Slot).id;
            const before = vm.toBoolean(slotGet(vm, o, "__before") catch Value.false_);
            if (before) {
                // The next node after the removed subtree, if any.
                var next: ?NodeId = p.doc.get(id).next;
                var up = id;
                while (next == null) {
                    up = p.doc.get(up).parent orelse break;
                    if (up == root) break;
                    next = p.doc.get(up).next;
                }
                if (next) |n| {
                    slotSet(vm, o, "__ref", p.wrapValue(n) catch continue) catch {};
                    continue;
                }
                slotSet(vm, o, "__before", Value.false_) catch {};
            }
            const target: NodeId = if (p.doc.get(id).prev) |s| lastDescendant(p.doc, s) else parent;
            slotSet(vm, o, "__ref", p.wrapValue(target) catch continue) catch {};
        }
    }

    /// Data replaced in a node: points after the replaced run move.
    fn rangesOnReplaceData(p: *Page, id: NodeId, offset: usize, count: usize, new_len: usize) void {
        const vm = p.vm;
        const ranges_mark = p.rootRanges();
        defer p.vm.heap.tempRelease(ranges_mark);
        for (p.ranges.items) |rv| {
            const o = Vm.asObject(rv);
            if (o.internal(Slot).doc != p.cur) continue;
            var st = rangeState(vm, rv) catch continue;
            var changed = false;
            if (st.sc == id) {
                if (st.so > offset and st.so <= offset + count) {
                    st.so = offset;
                    changed = true;
                } else if (st.so > offset + count) {
                    st.so = st.so - count + new_len;
                    changed = true;
                }
            }
            if (st.ec == id) {
                if (st.eo > offset and st.eo <= offset + count) {
                    st.eo = offset;
                    changed = true;
                } else if (st.eo > offset + count) {
                    st.eo = st.eo - count + new_len;
                    changed = true;
                }
            }
            if (changed) setRangeState(vm, rv, st) catch {};
        }
    }

    /// A change that may move slotted nodes: the slots are compared
    /// with what they last had at the next microtask.
    fn slotsChanged(p: *Page) void {
        if (p.cur != 0 or p.doc.shadow_roots == 0 or p.slots_queued or !p.slot_fn.isObject()) return;
        p.slots_queued = true;
        p.vm.jobs.append(p.vm.meta, .{ .func = p.slot_fn, .args = .{ Value.undefined_, Value.undefined_, Value.undefined_ }, .argc = 0 }) catch {
            p.slots_queued = false;
        };
    }

    /// Whether a change at `id` (its children or its attribute) can
    /// change a slot's assigned nodes: a host's child list or a child's
    /// `slot`, a slot in a shadow tree, anything in a shadow tree.
    fn touchesSlots(p: *Page, id: NodeId) bool {
        if (p.doc.shadow_roots == 0) return false;
        const n = p.doc.get(id);
        if (n.kind == .element and n.shadow != null) return true;
        if (n.parent) |par| if (p.doc.get(par).shadow != null and p.doc.get(par).kind == .element) return true;
        return p.doc.isShadowRoot(p.doc.treeRoot(id));
    }

    /// The DOM primitives, with the observers told.
    fn setAttr(p: *Page, id: NodeId, name: []const u8, value: []const u8) Error!void {
        // The same value again changes nothing laid out (a component that
        // sets its attributes on every render); the observers still hear.
        const same = if (p.doc.getAttr(id, name)) |o| std.mem.eql(u8, o, value) else false;
        if (!same and (p.doc.isHtml(id, "link") or p.doc.isHtml(id, "style")) and p.doc.isConnected(id)) p.markSheets();
        // The old value, for a custom element's attributeChangedCallback
        // (the node may free it when it takes the new one).
        var old: ?[]u8 = null;
        defer if (old) |o| p.a.free(o);
        const watched = ceObserves(p, id, name);
        if (watched or p.observers.items.len > 0) if (p.doc.getAttr(id, name)) |o| {
            old = try p.a.dupe(u8, o);
        };
        const tok = tokenKeys(p.doc.getAttr(id, name) orelse "", value, name);
        try p.doc.takeStrings(id);
        try p.doc.setAttr(id, name, value);
        if (!same) {
            p.pend_keys = tok;
            p.touchAt(.attribute, id, name);
        }
        p.notifyWith(.attributes, id, name, &.{}, &.{}, .{ .old = old });
        if (watched) ceEnqueueCallback(p, id, .attribute_changed, name, old, value, false);
        if ((std.mem.eql(u8, name, "slot") or std.mem.eql(u8, name, "name")) and p.touchesSlots(id)) p.slotsChanged();
    }

    fn removeAttr(p: *Page, id: NodeId, name: []const u8) void {
        if (!p.doc.hasAttr(id, name)) return;
        if ((p.doc.isHtml(id, "link") or p.doc.isHtml(id, "style")) and p.doc.isConnected(id)) p.markSheets();
        var old: ?[]u8 = null;
        defer if (old) |o| p.a.free(o);
        const watched = ceObserves(p, id, name);
        if (watched or p.observers.items.len > 0) old = p.a.dupe(u8, p.doc.getAttr(id, name).?) catch null;
        const tok = tokenKeys(p.doc.getAttr(id, name) orelse "", "", name);
        p.doc.removeAttr(id, name);
        p.pend_keys = tok;
        p.touchAt(.attribute_removed, id, name);
        p.notifyWith(.attributes, id, name, &.{}, &.{}, .{ .old = old });
        if (watched) ceEnqueueCallback(p, id, .attribute_changed, name, old, null, false);
        if ((std.mem.eql(u8, name, "slot") or std.mem.eql(u8, name, "name")) and p.touchesSlots(id)) p.slotsChanged();
    }

    fn detachNode(p: *Page, id: NodeId) void {
        const parent = p.doc.get(id).parent orelse return;
        if (p.doc.isConnected(parent) and p.touchesSheets(id)) p.markSheets();
        const was_connected = isConnected(p.doc, id);
        if (p.touchesSlots(parent)) p.slotsChanged();
        p.rangesOnRemove(id, parent);
        const prev = p.doc.get(id).prev;
        const next = p.doc.get(id).next;
        p.doc.detach(id);
        p.pend_child = id;
        p.pend_next = next orelse 0;
        p.touchAt(.removed, parent, if (p.doc.get(id).kind == .element) p.doc.get(id).name else "");
        p.notifyWith(.child_list, parent, null, &.{}, &.{id}, .{ .prev = prev, .next = next });
        if (was_connected) ceDisconnected(p, id);
        if (was_connected) p.sweepFrames();
    }

    fn setText(p: *Page, id: NodeId, text: []const u8) Error!void {
        const n = p.doc.node(id);
        if (n.parent) |par| if (p.doc.isHtml(par, "style") and p.doc.isConnected(par)) {
            p.markSheets();
        };
        var old: ?[]u8 = null;
        defer if (old) |o| p.a.free(o);
        if (p.observers.items.len > 0) old = try p.a.dupe(u8, n.text.items);
        n.text.clearRetainingCapacity();
        try n.text.appendSlice(p.doc.a, text);
        p.touchAt(.text, id, "");
        p.notifyWith(.character_data, id, null, &.{}, &.{}, .{ .old = old });
    }
};

/// The delivery microtask: every observer with records gets its callback
/// called once with them.
fn deliverMutations(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    p.delivery_queued = false;
    while (p.mutation_records.items.len > 0) {
        const observer = p.mutation_records.items[0].observer;
        const records = try p.takeRecordsFor(observer);
        const mark = vm.heap.tempMark();
        defer vm.heap.tempRelease(mark);
        if (records.isCell()) vm.heap.tempPush(records.asCell());
        const cb = try vm.get(Vm.asObject(observer), .{ .atom = try vm.atom("__callback") }, observer);
        if (cb.isCell()) vm.heap.tempPush(cb.asCell());
        if (vm.isCallable(cb)) _ = vm.callRooted(cb, observer, &.{ records, observer }) catch |e| p.reportError(e, "a MutationObserver callback");
    }
    return Value.undefined_;
}

/// The slot-change microtask: every slot in a shadow tree whose assigned
/// nodes differ from what it last had hears `slotchange` (it bubbles,
/// and stays in its shadow tree).
fn signalSlotChanges(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    p.slots_queued = false;
    p.switchTo(0);
    const doc = p.doc;
    var changed: std.ArrayList(NodeId) = .empty;
    defer changed.deinit(p.a);
    var w = doc.shadowWalk(dom.document_id);
    while (w.next()) |id| {
        if (!doc.isHtml(id, "slot")) continue;
        const root = doc.treeRoot(id);
        if (!doc.isShadowRoot(root)) continue;
        const host = doc.get(root).shadow.?;
        var h = std.hash.Wyhash.init(0);
        var c = doc.get(host).first_child;
        while (c) |cid| : (c = doc.get(cid).next) if (doc.assignedSlot(cid) == id) h.update(std.mem.asBytes(&cid));
        const sig = h.final();
        const e = try p.slot_seen.getOrPut(p.a, id);
        var empty = std.hash.Wyhash.init(0);
        const before: u64 = if (e.found_existing) e.value_ptr.* else empty.final();
        e.value_ptr.* = sig;
        if (sig != before) try changed.append(p.a, id);
    }
    for (changed.items) |id| {
        const target = try p.wrapValue(id);
        _ = p.fireSimple(target, "slotchange", true, false);
    }
    return Value.undefined_;
}

fn thisObserver(vm: *Vm, this: Value) Error!*Object {
    if (this.isObject()) {
        const o = Vm.asObject(this);
        if ((try vm.objects.getOwn(o, .{ .atom = try vm.atom("__callback") })) != null) return o;
    }
    return vm.throwTypeError("Illegal invocation (wrong receiver for thisObserver)");
}

fn moObserve(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisObserver(vm, this);
    const target = p.nodeSwitching(arg(args, 0)) orelse return vm.throwTypeError("observe needs a node");
    var ob: Observation = .{ .observer = o.asValue(), .doc = p.cur, .target = target, .child_list = false, .attributes = false, .character_data = false, .subtree = false };
    const opts = arg(args, 1);
    var filter_v = Value.undefined_;
    if (opts.isObject()) {
        // DOM §4.3.3 observe(): an option given implies its kind; a kind
        // turned off with its option on is a TypeError.
        const oo = Vm.asObject(opts);
        ob.child_list = vm.toBoolean(try vm.get(oo, .{ .atom = try vm.atom("childList") }, opts));
        const attrs_v = try vm.get(oo, .{ .atom = try vm.atom("attributes") }, opts);
        const cd_v = try vm.get(oo, .{ .atom = try vm.atom("characterData") }, opts);
        ob.subtree = vm.toBoolean(try vm.get(oo, .{ .atom = try vm.atom("subtree") }, opts));
        const aov_v = try vm.get(oo, .{ .atom = try vm.atom("attributeOldValue") }, opts);
        const cdov_v = try vm.get(oo, .{ .atom = try vm.atom("characterDataOldValue") }, opts);
        filter_v = try vm.get(oo, .{ .atom = try vm.atom("attributeFilter") }, opts);
        ob.attributes = if (attrs_v.isUndefined()) !aov_v.isUndefined() or !filter_v.isUndefined() else vm.toBoolean(attrs_v);
        ob.character_data = if (cd_v.isUndefined()) !cdov_v.isUndefined() else vm.toBoolean(cd_v);
        ob.attribute_old_value = vm.toBoolean(aov_v);
        ob.character_data_old_value = vm.toBoolean(cdov_v);
        if (ob.attribute_old_value and !ob.attributes) return vm.throwTypeError("attributeOldValue needs attributes");
        if (!filter_v.isUndefined() and !ob.attributes) return vm.throwTypeError("attributeFilter needs attributes");
        if (ob.character_data_old_value and !ob.character_data) return vm.throwTypeError("characterDataOldValue needs characterData");
    }
    if (!ob.child_list and !ob.attributes and !ob.character_data) return vm.throwTypeError("observe needs childList, attributes or characterData");
    if (!filter_v.isUndefined()) {
        // A sequence of names: iterated as an array-like, each a string.
        if (!filter_v.isObject()) return vm.throwTypeError("attributeFilter must be a sequence");
        const fo = Vm.asObject(filter_v);
        const n_v = try vm.get(fo, .{ .atom = vm.atoms.length }, filter_v);
        const n: usize = @intFromFloat(@max(0, @min(1 << 16, try vm.toNumber(n_v))));
        var sc = Scratch.init(vm);
        defer sc.deinit();
        var names: std.ArrayList([]u8) = .empty;
        errdefer {
            for (names.items) |x| p.a.free(x);
            names.deinit(p.a);
        }
        for (0..n) |i| {
            const v = try vm.get(fo, .{ .index = @intCast(i) }, filter_v);
            try names.append(p.a, try p.a.dupe(u8, try strArg(vm, v, sc.a())));
        }
        ob.filter = try names.toOwnedSlice(p.a);
    }
    // One observation per (observer, target): the newer options win.
    for (p.observers.items) |*x| if (vm.isStrictlyEqual(x.observer, ob.observer) and x.target == target and x.doc == ob.doc) {
        x.free(p.a);
        x.* = ob;
        return Value.undefined_;
    };
    try p.observers.append(p.a, ob);
    return Value.undefined_;
}

fn moDisconnect(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisObserver(vm, this);
    var i: usize = 0;
    while (i < p.observers.items.len) {
        if (vm.isStrictlyEqual(p.observers.items[i].observer, o.asValue())) {
            p.observers.items[i].free(p.a);
            // In order: records go to observers in registration order.
            _ = p.observers.orderedRemove(i);
        } else i += 1;
    }
    _ = try p.takeRecordsFor(o.asValue());
    return Value.undefined_;
}

fn moTakeRecords(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisObserver(vm, this);
    return p.takeRecordsFor(o.asValue());
}

// ------------------------------------------------------------ helpers

/// What a key press is to the DOM: its `key`, `code`, `keyCode`, the
/// modifiers, `repeat`, `location` and `getModifierState`'s answers
/// (`keys.zig`, which makes one from a key event word).
pub const KeyInfo = keys.KeyInfo;
const keys = @import("keys.zig");

/// A named key (an arrow, Home): `key` and `code` the DOM's names,
/// `key_code` the legacy number.
pub fn keyNamed(name: []const u8, key_code: i32, shift: bool) KeyInfo {
    return .{ .key = name, .code = name, .key_code = key_code, .shift = shift };
}

/// A plain byte as the DOM sees it (Enter, Tab, Backspace, Escape,
/// the printable ASCII; anything else is unidentified).
pub fn keyFromByte(ch: u8) KeyInfo {
    return switch (ch) {
        '\n', '\r' => .{ .key = "Enter", .code = "Enter", .key_code = 13, .char_code = 13, .printable = true },
        '\t' => .{ .key = "Tab", .code = "Tab", .key_code = 9 },
        8, 127 => .{ .key = "Backspace", .code = "Backspace", .key_code = 8 },
        27 => .{ .key = "Escape", .code = "Escape", .key_code = 27 },
        ' ' => .{ .key = " ", .code = "Space", .key_code = 32, .char_code = 32, .printable = true },
        else => if (ch >= 0x20 and ch < 0x7f) printableKey(ch) else .{ .key = "Unidentified", .code = "Unidentified", .key_code = 0 },
    };
}

/// The printable ASCII keys, with the usual `code` names.
fn printableKey(ch: u8) KeyInfo {
    const upper = std.ascii.toUpper(ch);
    if (std.ascii.isAlphabetic(ch)) {
        const i = upper - 'A';
        return .{ .key = key_names[ch], .code = letter_codes[i], .key_code = upper, .char_code = ch, .printable = true, .shift = std.ascii.isUpper(ch) };
    }
    if (std.ascii.isDigit(ch)) {
        const i = ch - '0';
        return .{ .key = key_names[ch], .code = digit_codes[i], .key_code = ch, .char_code = ch, .printable = true };
    }
    return .{ .key = key_names[ch], .code = "Unidentified", .key_code = ch, .char_code = ch, .printable = true };
}

/// One-character strings for every printable byte, so `key` needs no
/// allocation.
const key_names: [128][]const u8 = blk: {
    var names: [128][]const u8 = undefined;
    for (0..128) |i| {
        const s: [1]u8 = .{@intCast(i)};
        const final = s;
        names[i] = &final;
    }
    break :blk names;
};
const letter_codes = [_][]const u8{ "KeyA", "KeyB", "KeyC", "KeyD", "KeyE", "KeyF", "KeyG", "KeyH", "KeyI", "KeyJ", "KeyK", "KeyL", "KeyM", "KeyN", "KeyO", "KeyP", "KeyQ", "KeyR", "KeyS", "KeyT", "KeyU", "KeyV", "KeyW", "KeyX", "KeyY", "KeyZ" };
const digit_codes = [_][]const u8{ "Digit0", "Digit1", "Digit2", "Digit3", "Digit4", "Digit5", "Digit6", "Digit7", "Digit8", "Digit9" };

fn bodyOrDocument(p: *Page) NodeId {
    var c = p.doc.get(dom.document_id).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.isHtml(cid, "html")) {
        if (childElementNamed(p, cid, "body")) |b| return b;
    };
    return dom.document_id;
}

/// Whether markup is XHTML by its opening: an XML declaration, or an
/// `html` root carrying an `xmlns` attribute.
fn looksXml(markup: []const u8) bool {
    const t = std.mem.trimStart(u8, markup, " \t\r\n");
    if (std.mem.startsWith(u8, t, "<?xml")) return true;
    if (!std.mem.startsWith(u8, t, "<html")) return false;
    const end = std.mem.indexOfScalar(u8, t, '>') orelse return false;
    return std.mem.indexOf(u8, t[0..end], "xmlns=") != null;
}

/// The value of `xmlns` on the first start tag, if any.
fn xmlRootNamespace(markup: []const u8) ?[]const u8 {
    const lt = std.mem.indexOf(u8, markup, "<html") orelse return null;
    const end = std.mem.indexOfScalarPos(u8, markup, lt, '>') orelse return null;
    const tag = markup[lt..end];
    const at = std.mem.indexOf(u8, tag, "xmlns=") orelse return null;
    const rest = tag[at + 6 ..];
    if (rest.len < 2) return null;
    const q = rest[0];
    if (q != '"' and q != '\'') return null;
    const close = std.mem.indexOfScalar(u8, rest[1..], q) orelse return null;
    return rest[1 .. 1 + close];
}

fn xmlNameByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == ':' or c == '-' or c == '_' or c == '.' or c >= 0x80;
}

/// XML well-formedness, the parts a frame test can tell: tags balance
/// and nest, attributes are quoted, entities are named or numeric,
/// comments, processing instructions and CDATA sections close. Not a
/// parser: the HTML tree builder still builds the document.
fn xmlWellFormed(a: std.mem.Allocator, m: []const u8) bool {
    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(a);
    var i: usize = 0;
    while (i < m.len) {
        const c = m[i];
        if (c == '<') {
            if (std.mem.startsWith(u8, m[i..], "<!--")) {
                i = (std.mem.indexOfPos(u8, m, i + 4, "-->") orelse return false) + 3;
            } else if (std.mem.startsWith(u8, m[i..], "<?")) {
                i = (std.mem.indexOfPos(u8, m, i + 2, "?>") orelse return false) + 2;
            } else if (std.mem.startsWith(u8, m[i..], "<![CDATA[")) {
                i = (std.mem.indexOfPos(u8, m, i + 9, "]]>") orelse return false) + 3;
            } else if (std.mem.startsWith(u8, m[i..], "<!")) {
                i = (std.mem.indexOfScalarPos(u8, m, i + 2, '>') orelse return false) + 1;
            } else if (i + 1 < m.len and m[i + 1] == '/') {
                var j = i + 2;
                const ns = j;
                while (j < m.len and xmlNameByte(m[j])) j += 1;
                if (j == ns) return false;
                const name = m[ns..j];
                while (j < m.len and std.ascii.isWhitespace(m[j])) j += 1;
                if (j >= m.len or m[j] != '>') return false;
                const open = stack.pop() orelse return false;
                if (!std.mem.eql(u8, open, name)) return false;
                i = j + 1;
            } else {
                var j = i + 1;
                const ns = j;
                while (j < m.len and xmlNameByte(m[j])) j += 1;
                if (j == ns) return false;
                const name = m[ns..j];
                var closed = false;
                while (true) {
                    while (j < m.len and std.ascii.isWhitespace(m[j])) j += 1;
                    if (j >= m.len) return false;
                    if (m[j] == '/') {
                        if (j + 1 >= m.len or m[j + 1] != '>') return false;
                        closed = true;
                        j += 2;
                        break;
                    }
                    if (m[j] == '>') {
                        j += 1;
                        break;
                    }
                    const an = j;
                    while (j < m.len and xmlNameByte(m[j])) j += 1;
                    if (j == an) return false;
                    while (j < m.len and std.ascii.isWhitespace(m[j])) j += 1;
                    if (j >= m.len or m[j] != '=') return false;
                    j += 1;
                    while (j < m.len and std.ascii.isWhitespace(m[j])) j += 1;
                    if (j >= m.len or (m[j] != '"' and m[j] != '\'')) return false;
                    const q = m[j];
                    const close = std.mem.indexOfScalarPos(u8, m, j + 1, q) orelse return false;
                    if (std.mem.indexOfScalar(u8, m[j + 1 .. close], '<') != null) return false;
                    j = close + 1;
                }
                if (!closed) stack.append(a, name) catch return false;
                i = j;
            }
        } else if (c == '&') {
            const semi = std.mem.indexOfScalarPos(u8, m, i + 1, ';') orelse return false;
            const ent = m[i + 1 .. semi];
            if (ent.len == 0 or ent.len > 12) return false;
            if (ent[0] == '#') {
                const digits = if (ent.len > 1 and (ent[1] == 'x' or ent[1] == 'X')) ent[2..] else ent[1..];
                if (digits.len == 0) return false;
                for (digits) |d| if (!std.ascii.isHex(d)) return false;
            } else for (ent) |d| if (!std.ascii.isAlphanumeric(d)) return false;
            i = semi + 1;
        } else i += 1;
    }
    return stack.items.len == 0;
}

test "script: the XML well-formedness check tells Acid3's frames apart" {
    const a = std.testing.allocator;
    const good = "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>T</title></head><body><p> <strong> X </strong> </p><br/><!-- c --><script type=\"text/javascript\">parent.notify(\"x\")</script></body></html>";
    try std.testing.expect(looksXml(good));
    try std.testing.expect(xmlWellFormed(a, good));
    try std.testing.expectEqualStrings("http://www.w3.org/1999/xhtml", xmlRootNamespace(good).?);
    const bad = "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body><p> <strong/> Parsing Test </strong> </p></body></html>";
    try std.testing.expect(!xmlWellFormed(a, bad));
    try std.testing.expect(!xmlWellFormed(a, "<a b=c></a>"));
    try std.testing.expect(!xmlWellFormed(a, "<a>&nbsp</a>"));
    try std.testing.expect(xmlWellFormed(a, "<?xml version=\"1.0\"?><a x='1'>&amp;&#160;&#xA0;<![CDATA[<>]]></a>"));
    try std.testing.expect(!looksXml("<!DOCTYPE html><html><body></body></html>"));
    try std.testing.expectEqualStrings("http://www.w3.org/1999/xhtml#", xmlRootNamespace("<html xmlns=\"http://www.w3.org/1999/xhtml#\"></html>").?);
}

inline fn pageOf(vm: *Vm) *Page {
    return @ptrCast(@alignCast(vm.host_data.?));
}

fn arg(args: []const Value, i: usize) Value {
    return if (i < args.len) args[i] else Value.undefined_;
}

/// The element of the page's own document a wrapper stands for (an
/// observer's target), else null.
pub fn mainElement(p: *const Page, v: Value) ?NodeId {
    if (!v.isObject()) return null;
    const o = Vm.asObject(v);
    if (o.class != .dom) return null;
    const s = o.internal(Slot);
    if (s.kind != slot_node or s.doc != 0) return null;
    if (s.id >= p.main_doc.nodes.len or p.main_doc.get(s.id).kind != .element) return null;
    return s.id;
}

/// `this` as a node, or a TypeError.
fn thisNode(vm: *Vm, this: Value) Error!NodeId {
    const p = pageOf(vm);
    if (this.isObject()) {
        const o = Vm.asObject(this);
        if (o.class == .dom and o.internal(Slot).kind == slot_node) {
            p.switchTo(o.internal(Slot).doc);
            return o.internal(Slot).id;
        }
    }
    return vm.throwTypeError("Illegal invocation (not a Node)");
}

/// `this` as its node record (the document switched first: a receiver
/// read before the call would be the old document's).
fn thisNodeRec(vm: *Vm, this: Value) Error!*const dom.Node {
    const id = try thisNode(vm, this);
    return pageOf(vm).doc.get(id);
}

fn thisElement(vm: *Vm, this: Value) Error!NodeId {
    const id = try thisNode(vm, this);
    if (pageOf(vm).doc.get(id).kind != .element) return vm.throwTypeError("Illegal invocation (wrong receiver for thisElement)");
    return id;
}

/// An event object, or a TypeError.
fn thisEvent(vm: *Vm, this: Value) Error!*Object {
    if (this.isObject()) {
        const o = Vm.asObject(this);
        if (o.class == .dom and o.internal(Slot).kind == slot_event) return o;
    }
    return vm.throwTypeError("Illegal invocation (wrong receiver for thisEvent)");
}

/// A string argument as UTF-8 in `a` (the caller's scratch).
fn strArg(vm: *Vm, v: Value, a: std.mem.Allocator) Error![]u8 {
    const s = try vm.toString(v);
    return vm.utf8(s, a);
}

/// A string argument copied into the document's arena (it will be
/// kept by a node).
fn docStr(vm: *Vm, v: Value) Error![]u8 {
    return strArg(vm, v, pageOf(vm).doc.a);
}

fn jsStr(vm: *Vm, text: []const u8) Error!Value {
    return vm.str(text);
}

fn attrKey(vm: *Vm, v: Value, a: std.mem.Allocator) Error![]u8 {
    const s = try strArg(vm, v, a);
    // HTML attribute names are case-insensitive: lowercased, as the
    // parser stores them.
    for (s) |*c| c.* = std.ascii.toLower(c.*);
    return s;
}

/// An attribute name for an element's `*Attribute` methods: lowercased
/// only on an HTML element (DOM §4.9): an SVG element's `viewBox` set by
/// a framework keeps its case, or the icon loses its viewBox.
fn elemAttrKey(vm: *Vm, id: NodeId, v: Value, a: std.mem.Allocator) Error![]u8 {
    if (pageOf(vm).doc.get(id).namespace == .html) return attrKey(vm, v, a);
    return strArg(vm, v, a);
}

const Scratch = struct {
    arena: std.heap.ArenaAllocator,
    fn init(vm: *Vm) Scratch {
        return .{ .arena = std.heap.ArenaAllocator.init(pageOf(vm).a) };
    }
    fn a(s: *Scratch) std.mem.Allocator {
        return s.arena.allocator();
    }
    fn deinit(s: *Scratch) void {
        s.arena.deinit();
    }
};

fn nodeList(vm: *Vm, ids: []const NodeId) Error!Value {
    const p = pageOf(vm);
    const arr = try vm.newArray(0);
    const mark = vm.heap.tempMark();
    defer vm.heap.tempRelease(mark);
    vm.heap.tempPush(arr.cell());
    for (ids) |id| try vm.arrayPush(arr, (try p.wrap(id)).asValue());
    return arr.asValue();
}

/// A collection that answers to names too (`document.forms.login`,
/// `form.elements.q`): the array with each element's `id` and `name`
/// as a property — a name shared by several (a radio group) gives the
/// first, as `HTMLCollection` does.
fn namedCollection(vm: *Vm, ids: []const NodeId) Error!Value {
    const p = pageOf(vm);
    const v = try nodeList(vm, ids);
    const arr = Vm.asObject(v);
    for (ids) |id| {
        const el = try p.wrapValue(id);
        for ([_][]const u8{ "id", "name" }) |attr| if (p.doc.getAttr(id, attr)) |nm| {
            if (nm.len == 0 or std.ascii.isDigit(nm[0])) continue;
            const k: Key = .{ .atom = try vm.atom(nm) };
            if ((try vm.objects.getOwn(arr, k)) == null) _ = try vm.objects.defineOwn(arr, k, el, .hidden);
        };
    }
    return v;
}

/// Element children of `id`, in order.
fn elementChildren(p: *Page, id: NodeId, a: std.mem.Allocator, out: *std.ArrayList(NodeId)) Error!void {
    var c = p.doc.get(id).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.get(cid).kind == .element) try out.append(a, cid);
}

fn isAncestor(doc: *const dom.Document, anc: NodeId, id: NodeId) bool {
    var cur: ?NodeId = id;
    while (cur) |c| : (cur = doc.get(c).parent) if (c == anc) return true;
    return false;
}

/// Insert `child` (a node; a fragment's children) before `before` under `parent`.
fn insertNode(p: *Page, parent: NodeId, child: NodeId, before_in: ?NodeId) Error!void {
    const vm = p.vm;
    const doc = p.doc;
    // DOM §4.2.3 pre-insert step 3: a node inserted before itself goes
    // before its next sibling (inserted before itself, it made a cycle).
    const before = if (before_in != null and before_in.? == child) doc.get(child).next else before_in;
    if (child == parent or isAncestor(doc, child, parent)) return throwDom(vm, .HierarchyRequestError, "the new child is an ancestor of the parent");
    const pk = doc.get(parent).kind;
    if (pk != .element and pk != .document and pk != .fragment) return throwDom(vm, .HierarchyRequestError, "this node cannot have children");
    if (doc.get(child).kind == .document) return throwDom(vm, .HierarchyRequestError, "a document cannot be a child");
    if (pk == .document) {
        // A document holds one element, one doctype, no text.
        const ck = doc.get(child).kind;
        if (ck == .text) return throwDom(vm, .HierarchyRequestError, "a document cannot hold text");
        var elements: usize = 0;
        var c = doc.get(parent).first_child;
        while (c) |cid| : (c = doc.get(cid).next) if (cid != child) {
            if (doc.get(cid).kind == .element) elements += 1;
            if (ck == .doctype and doc.get(cid).kind == .doctype) return throwDom(vm, .HierarchyRequestError, "a document holds one doctype");
        };
        if (ck == .element and elements > 0) return throwDom(vm, .HierarchyRequestError, "a document holds one element");
        if (ck == .fragment) {
            var fe: usize = 0;
            var fc = doc.get(child).first_child;
            while (fc) |fid| : (fc = doc.get(fid).next) {
                if (doc.get(fid).kind == .text) return throwDom(vm, .HierarchyRequestError, "a document cannot hold text");
                if (doc.get(fid).kind == .element) fe += 1;
            }
            if (fe > 1 or (fe == 1 and elements > 0)) return throwDom(vm, .HierarchyRequestError, "a document holds one element");
        }
    }
    if (before) |b| if (doc.get(b).parent != parent) return throwDom(vm, .NotFoundError, "the reference node is not a child");
    // The live ranges and iterators move with the insertion.
    const at_index: usize = if (before) |b| childIndex(doc, b) else doc.childCount(parent);
    const count: usize = if (doc.get(child).kind == .fragment) doc.childCount(child) else 1;
    p.rangesOnInsert(parent, at_index, count);
    if (p.touchesSlots(parent)) p.slotsChanged();
    if (doc.isConnected(parent) and (doc.isHtml(parent, "style") or p.touchesSheets(child))) p.markSheets();
    p.scheduleLoads(child);
    if (doc.get(child).kind == .fragment) {
        var added: std.ArrayList(NodeId) = .empty;
        defer added.deinit(p.a);
        var c = doc.get(child).first_child;
        while (c) |cid| {
            const next = doc.get(cid).next;
            doc.detach(cid);
            doc.insertBefore(parent, cid, before);
            try added.append(p.a, cid);
            c = next;
        }
        if (added.items.len == 0) p.touchAt(.inserted, parent, "");
        for (added.items) |n| {
            p.pend_child = n;
            p.touchAt(.inserted, parent, "");
        }
        if (isConnected(doc, parent)) for (added.items) |n| p.noteKeys(n);
        if (added.items.len > 0) p.notifyWith(.child_list, parent, null, added.items, &.{}, .{ .prev = doc.get(added.items[0]).prev, .next = before });
        if (isConnected(doc, parent)) for (added.items) |n| {
            ceConnected(p, n);
            p.prepareScripts(n);
        };
    } else {
        p.detachNode(child);
        doc.insertBefore(parent, child, before);
        p.pend_child = child;
        p.touchAt(.inserted, parent, if (doc.get(child).kind == .element) doc.get(child).name else "");
        if (isConnected(doc, parent)) p.noteKeys(child);
        p.notifyWith(.child_list, parent, null, &.{child}, &.{}, .{ .prev = doc.get(child).prev, .next = before });
        if (isConnected(doc, parent)) {
            ceConnected(p, child);
            p.prepareScripts(child);
        }
        // Text put into a connected script that had none (§4.12.1.1).
        if (doc.isHtml(parent, "script") and doc.get(child).kind == .text) p.prepareScript(parent);
    }
}

/// A node argument for `append`-style methods: a node, or a string
/// that becomes a text node.
fn nodeOrText(vm: *Vm, v: Value) Error!NodeId {
    const p = pageOf(vm);
    if (p.adoptArg(v)) |id| return id;
    const text = try docStr(vm, v);
    defer p.doc.a.free(text); // the node copies it
    return p.doc.createText(text);
}

/// Deep copy of the subtree at `id` into the same document.
fn cloneSubtree(p: *Page, id: NodeId, deep: bool) Error!NodeId {
    const doc = p.doc;
    const n = doc.get(id);
    const copy: NodeId = switch (n.kind) {
        .element => blk: {
            // Its own copies of the strings: the original may be swept
            // while the clone lives, or the other way round.
            const e = try doc.createElement(n.namespace, try doc.a.dupe(u8, n.name));
            for (n.attrs.items) |at| try doc.setAttr(e, try doc.a.dupe(u8, at.name), try doc.a.dupe(u8, at.value));
            if (n.ns_uri) |u| doc.node(e).ns_uri = try doc.a.dupe(u8, u);
            doc.node(e).flags.owns_strings = true;
            // A defined custom element's clone upgrades (HTML's "create
            // an element", not synchronous: a reaction).
            ceTryUpgrade(p, e);
            break :blk e;
        },
        .text, .comment => try copyCharacterData(doc, n),
        .fragment => try doc.createFragment(),
        .doctype => blk: {
            const dt = try doc.createDoctype(try doc.a.dupe(u8, n.name), if (n.public_id) |x| try doc.a.dupe(u8, x) else null, if (n.system_id) |x| try doc.a.dupe(u8, x) else null);
            doc.node(dt).flags.owns_strings = true;
            break :blk dt;
        },
        .document => try doc.createFragment(),
    };
    if (deep) {
        var c = doc.get(id).first_child;
        while (c) |cid| : (c = doc.get(cid).next) {
            const cc = try cloneSubtree(p, cid, true);
            doc.appendChild(copy, cc);
        }
    }
    // HTML §4.12.3's cloning steps: a template's copy has contents of
    // its own, holding copies of the original's when deep (a clone had
    // none: `template.cloneNode(true).content` was empty).
    if (doc.get(id).template_contents) |tc| {
        const contents = try doc.createFragment();
        doc.node(copy).template_contents = contents;
        if (deep) {
            var c = doc.get(tc).first_child;
            while (c) |cid| : (c = doc.get(cid).next) doc.appendChild(contents, try cloneSubtree(p, cid, true));
        }
    }
    // DOM §4.5 "clone a node" step 7: a clonable shadow root comes with
    // its host, its whole tree, deep or not.
    if (doc.get(id).kind == .element) if (doc.get(id).shadow) |sr| if (doc.get(sr).shadow_init.clonable) {
        const root = try doc.attachShadow(copy, doc.get(sr).flags.shadow_closed);
        doc.node(root).shadow_init = doc.get(sr).shadow_init;
        doc.node(root).shadow_init.declarative = false;
        var c = doc.get(sr).first_child;
        while (c) |cid| : (c = doc.get(cid).next) doc.appendChild(root, try cloneSubtree(p, cid, true));
    };
    return copy;
}

/// Parse markup as a fragment in the context of `ctx` and adopt its
/// nodes into the page's document; returns a fragment node.
fn parseInto(p: *Page, markup: []const u8, ctx: NodeId) Error!NodeId {
    return parseIntoWith(p, markup, ctx, false);
}

fn parseIntoWith(p: *Page, markup: []const u8, ctx: NodeId, declarative_shadow: bool) Error!NodeId {
    const t0: u64 = if (p.host.ns_clock) |c| c() else 0;
    defer if (p.host.ns_clock) |c| {
        p.parse_ns += c() -| t0;
    };
    const doc = p.doc;
    const cn = doc.get(ctx);
    const name: []const u8 = if (cn.kind == .element) cn.name else "body";
    const ns: dom.Namespace = if (cn.kind == .element) cn.namespace else .html;
    // Parsed in scratch that goes with the call (a parse costs a node
    // store and a tokenizer beyond the nodes; a page that sets innerHTML
    // a thousand times must not keep a thousand of them), then adopted
    // by copy into the document's arena.
    var scratch = std.heap.ArenaAllocator.init(p.a);
    defer scratch.deinit();
    const frag_doc = try html.parseFragment(scratch.allocator(), markup, name, ns, .{ .scripting = true, .declarative_shadow = declarative_shadow });
    const frag = try doc.createFragment();
    // The fragment parser's output: the children of its root (the
    // synthetic `html` element's context child), adopted by copy.
    var root: NodeId = dom.document_id;
    var w = frag_doc.walk(dom.document_id);
    while (w.next()) |id| {
        const n = frag_doc.get(id);
        if (n.kind == .element and std.mem.eql(u8, n.name, "html")) {
            root = id;
            break;
        }
    }
    var c = frag_doc.get(root).first_child;
    while (c) |cid| : (c = frag_doc.get(cid).next) {
        const copy = try adopt(p, frag_doc, cid);
        doc.appendChild(frag, copy);
    }
    // HTML §8.5's fragment parsing: its scripts are marked already
    // started, so inserting them never runs them.
    var sw = ShadowWalk.init(doc, frag);
    while (sw.next()) |id| if (doc.isHtml(id, "script")) {
        doc.node(id).flags.script_started = true;
    };
    return frag;
}

fn adopt(p: *Page, from: *const dom.Document, id: NodeId) Error!NodeId {
    const doc = p.doc;
    const n = from.get(id);
    const copy: NodeId = switch (n.kind) {
        .element => blk: {
            // The names and values are the source's: copied, since it may go.
            const e = try doc.createElement(n.namespace, try doc.a.dupe(u8, n.name));
            for (n.attrs.items) |at| try doc.setAttr(e, try doc.a.dupe(u8, at.name), try doc.a.dupe(u8, at.value));
            if (n.ns_uri) |u| doc.node(e).ns_uri = try doc.a.dupe(u8, u);
            doc.node(e).flags = n.flags;
            doc.node(e).flags.owns_strings = true; // every string above is this node's
            break :blk e;
        },
        .text, .comment => try copyCharacterData(doc, n),
        .doctype => try doc.createDoctype(try doc.a.dupe(u8, n.name), if (n.public_id) |x| try doc.a.dupe(u8, x) else null, if (n.system_id) |x| try doc.a.dupe(u8, x) else null),
        else => try doc.createFragment(),
    };
    var c = n.first_child;
    while (c) |cid| : (c = from.get(cid).next) {
        const cc = try adopt(p, from, cid);
        doc.appendChild(copy, cc);
    }
    if (n.template_contents) |tc| {
        const tcopy = try adopt(p, from, tc);
        doc.node(copy).template_contents = tcopy;
    }
    // A host's shadow tree comes with it (a declarative one a parse made).
    if (n.kind == .element) if (n.shadow) |sr| {
        const rn = from.get(sr);
        const root = try doc.attachShadow(copy, rn.flags.shadow_closed);
        doc.node(root).shadow_init = rn.shadow_init;
        var sc = rn.first_child;
        while (sc) |cid| : (sc = from.get(cid).next) doc.appendChild(root, try adopt(p, from, cid));
    };
    return copy;
}

fn serializeInner(p: *Page, id: NodeId, a: std.mem.Allocator) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try html.serialize(a, p.doc, id, &out);
    return out.items;
}

fn upperName(name: []const u8, a: std.mem.Allocator) Error![]u8 {
    const s = try a.dupe(u8, name);
    for (s) |*c| c.* = std.ascii.toUpper(c.*);
    return s;
}

// --------------------------------------------------------- constructors

fn construct(vm: *Vm, this: Value, args: []const Value, new_target: Value) Error!Value {
    _ = this;
    const p = pageOf(vm);
    const fo = vm.current_native orelse return vm.throwTypeError("Illegal constructor");
    const idx: usize = @intFromFloat(Vm.functionData(fo).data.asNumber());
    if (new_target.isUndefined()) return vm.throwTypeError("a constructor needs new");
    // HTMLElement and its kin, from a custom element's `super()`.
    if (!interfaces[idx].constructible and isHtmlElementIface(idx)) return htmlElementConstruct(p, new_target, idx);
    if (!interfaces[idx].constructible) return vm.throwTypeError("Illegal constructor");
    // A subclass's instance gets the subclass's prototype (WebIDL's
    // "internally create a new object implementing the interface" with
    // NewTarget): `class Router extends EventTarget` reached its own
    // methods through it (Reddit's navigation controller, 2026-12-17).
    const proto = try protoFromNewTarget(p, new_target, idx);
    if (idx == I.event_target) {
        const o = try vm.objects.create(proto, .ordinary, 0);
        return o.asValue();
    }
    if (idx == I.range) return newRange(vm);
    if (idx == I.text or idx == I.comment or idx == I.fragment or idx == I.document) {
        // DOM §4.7, §4.11, §4.14: `new Text(data)`, `new Comment(data)`,
        // `new DocumentFragment()` make a node of the current global's
        // document; `new Document()` a new XML document, empty.
        const di: u32 = if (idx == I.document) try p.newDocument(null, false, null, "about:blank") else p.realmDocument();
        p.switchTo(di);
        const id: NodeId = if (idx == I.document) dom.document_id else if (idx == I.fragment) try p.doc.createFragment() else blk: {
            const data = arg(args, 0);
            const text = if (data.isUndefined()) "" else try docStr(vm, data);
            defer if (text.len > 0) p.doc.a.free(text);
            break :blk if (idx == I.text) try p.doc.createText(text) else try p.doc.createComment(text);
        };
        const o = try p.wrap(id);
        if (!proto.eqlBits(p.protosOf()[idx].asValue())) _ = try vm.setPrototypeOf(o, proto);
        return o.asValue();
    }
    if (idx == I.sheet) {
        // A constructed stylesheet (CSSOM §6.1.2): empty until
        // `replace`d, styling the trees that adopt it.
        try p.doc.constructed.append(p.doc.a, null);
        const o = try vm.objects.create(proto, .dom, @sizeOf(Slot));
        o.internal(Slot).* = .{ .kind = slot_sheet, .id = @intCast(p.doc.constructed.items.len - 1), .flags = sheet_constructed, .doc = p.cur };
        return o.asValue();
    }
    if (idx == I.mutation_observer) {
        const cb = arg(args, 0);
        if (!vm.isCallable(cb)) return vm.throwTypeError("MutationObserver needs a callback");
        const o = try vm.objects.create(proto, .ordinary, 0);
        try vm.defineValue(o, "__callback", cb, .hidden);
        return o.asValue();
    }
    if (idx == I.xhr) {
        const o = try vm.objects.create(proto, .ordinary, 0);
        try xhrReset(vm, o, 0);
        try vm.defineValue(o, "responseType", try vm.str(""), .default);
        try vm.defineValue(o, "timeout", Value.fromInt(0), .default);
        try vm.defineValue(o, "withCredentials", Value.false_, .default);
        try vm.defineValue(o, "onreadystatechange", Value.null_, .default);
        try vm.defineValue(o, "onload", Value.null_, .default);
        try vm.defineValue(o, "onloadend", Value.null_, .default);
        try vm.defineValue(o, "onerror", Value.null_, .default);
        return o.asValue();
    }
    // An event: new Event(type, { bubbles, cancelable, detail }).
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const type_name = try strArg(vm, arg(args, 0), sc.a());
    var bubbles = false;
    var cancelable = false;
    var composed = false;
    var detail = Value.null_;
    const init = arg(args, 1);
    if (init.isObject()) {
        const io = Vm.asObject(init);
        bubbles = vm.toBoolean(try vm.get(io, .{ .atom = try vm.atom("bubbles") }, init));
        cancelable = vm.toBoolean(try vm.get(io, .{ .atom = try vm.atom("cancelable") }, init));
        composed = vm.toBoolean(try vm.get(io, .{ .atom = try vm.atom("composed") }, init));
        detail = try vm.get(io, .{ .atom = try vm.atom("detail") }, init);
    }
    const ev = try p.newEvent(idx, type_name, bubbles, cancelable, false);
    if (composed) ev.internal(Slot).flags |= ev_composed;
    if (idx == I.custom_event) try p.setEventProp(ev, "detail", detail);
    // UIEventInit (UI Events §3.1): `view`, a Window or null, and
    // `detail`, a number (a widget's frame made one with its own window).
    if (idx == ifaceIndex("UIEvent") or idx == I.mouse_event or idx == ifaceIndex("KeyboardEvent") or idx == ifaceIndex("InputEvent") or idx == ifaceIndex("FocusEvent")) {
        var view = Value.null_;
        if (init.isObject()) {
            const v = try vm.get(Vm.asObject(init), .{ .atom = try vm.atom("view") }, init);
            if (!v.isNullish()) {
                if (!v.isObject()) return vm.throwTypeError("Failed to construct 'UIEvent': member view is not of type Window.");
                view = v;
            }
        }
        try p.setEventProp(ev, "view", view);
        if (detail.isNumber()) try p.setEventProp(ev, "detail", detail) else try p.setEventProp(ev, "detail", Value.fromInt(0));
    }
    // The prototype a subclass asked for.
    if (!proto.eqlBits(p.protosOf()[idx].asValue())) _ = try vm.setPrototypeOf(ev, proto);
    return ev.asValue();
}

/// The prototype a constructor call's NewTarget names (WebIDL §3.7.6's
/// "get prototype from constructor"): its `prototype` when that is an
/// object, else the interface's own.
fn protoFromNewTarget(p: *Page, new_target: Value, idx: usize) Error!Value {
    const vm = p.vm;
    if (new_target.isObject() and Vm.asObject(new_target) != p.ctorsOf()[idx]) {
        const proto = try vm.get(Vm.asObject(new_target), .{ .atom = try vm.atom("prototype") }, new_target);
        if (proto.isObject()) return proto;
    }
    return p.protosOf()[idx].asValue();
}

/// Whether an interface is HTMLElement or one of its descendants.
fn isHtmlElementIface(idx: usize) bool {
    @setEvalBranchQuota(100_000);
    inline for (interfaces, 0..) |iface, k| if (k == idx) {
        return comptime blk: {
            var name: ?[]const u8 = iface.name;
            while (name) |nm| {
                if (std.mem.eql(u8, nm, "HTMLElement")) break :blk true;
                name = interfaces[ifaceIndex(nm)].parent;
            }
            break :blk false;
        };
    };
    return false;
}

// ---------------------------------------------------------- EventTarget

/// The listener target: a node wrapper, the window, or a plain
/// EventTarget instance.
fn thisTarget(vm: *Vm, this: Value) Error!*Object {
    // A bare call — `const add = window.addEventListener; add(...)`, or a
    // patched method's `t.call(this, …)` from one — has no receiver, and
    // a browser takes the window (a [Global] interface's operations do;
    // GitHub's fetch helper, 2026-09-28).
    if (this.isNullish()) return vm.global;
    if (!this.isObject()) return vm.throwTypeError("Illegal invocation (not an object)");
    return Vm.asObject(this);
}

fn listenerFlags(vm: *Vm, opts: Value) Error!i32 {
    if (opts.isObject()) {
        const o = Vm.asObject(opts);
        var f: i32 = 0;
        if (vm.toBoolean(try vm.get(o, .{ .atom = try vm.atom("capture") }, opts))) f |= Page.flag_capture;
        if (vm.toBoolean(try vm.get(o, .{ .atom = try vm.atom("once") }, opts))) f |= Page.flag_once;
        if (vm.toBoolean(try vm.get(o, .{ .atom = try vm.atom("passive") }, opts))) f |= Page.flag_passive;
        return f;
    }
    return if (vm.toBoolean(opts)) Page.flag_capture else 0;
}

fn addEventListener(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisTarget(vm, this);
    const cb = arg(args, 1);
    if (cb.isNullish()) return Value.undefined_;
    const type_v = try vm.toStringValue(arg(args, 0));
    var flags = try listenerFlags(vm, arg(args, 2));
    // DOM §2.7 "default passive value": touchstart, touchmove, wheel and
    // mousewheel listeners on the window, the document, its html or
    // body element are passive unless `passive` says otherwise.
    const opts = arg(args, 2);
    const passive_given = opts.isObject() and !(try vm.get(Vm.asObject(opts), .{ .atom = try vm.atom("passive") }, opts)).isUndefined();
    if (!passive_given) {
        var tb: [16]u8 = undefined;
        const tn = js.builtins.utf8Clip(vm, Vm.asString(type_v), &tb);
        const eq = std.mem.eql;
        if (eq(u8, tn, "touchstart") or eq(u8, tn, "touchmove") or eq(u8, tn, "wheel") or eq(u8, tn, "mousewheel")) {
            const node = p.nodeOfValue(o.asValue());
            const is_root = if (node) |id| id == dom.document_id or p.doc.isHtml(id, "html") or p.doc.isHtml(id, "body") else o == vm.global;
            if (is_root) flags |= Page.flag_passive;
        }
    }
    const list = (try p.listenerList(o, true)).?;
    if (try p.hasListener(list, type_v, cb, flags)) return Value.undefined_;
    {
        var tb: [16]u8 = undefined;
        const tn = js.builtins.utf8Clip(vm, Vm.asString(type_v), &tb);
        const eq = std.mem.eql;
        if (eq(u8, tn, "wheel") or eq(u8, tn, "mousewheel")) {
            p.wheel_listeners +|= 1;
            if (flags & Page.flag_passive == 0) p.wheel_cancelable +|= 1;
        } else if (eq(u8, tn, "keydown") or eq(u8, tn, "keypress")) p.key_listeners +|= 1;
    }
    try vm.arrayPush(list, type_v);
    try vm.arrayPush(list, cb);
    try vm.arrayPush(list, Value.fromInt(flags));
    return Value.undefined_;
}

fn removeEventListener(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisTarget(vm, this);
    const list = (try p.listenerList(o, false)) orelse return Value.undefined_;
    const type_v = try vm.toStringValue(arg(args, 0));
    try p.removeListener(list, type_v, arg(args, 1), try listenerFlags(vm, arg(args, 2)));
    return Value.undefined_;
}

fn dispatchEventNative(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisTarget(vm, this);
    const ev = try thisEvent(vm, arg(args, 0));
    if (ev.internal(Slot).flags & ev_dispatching != 0) return throwDom(vm, .InvalidStateError, "the event is being dispatched");
    // An error event a script dispatches at the window (a library's own
    // reporting) is said, as the engine's own are.
    if (p.log_caught and this.isObject() and Vm.asObject(this) == vm.global) {
        var sc = Scratch.init(vm);
        defer sc.deinit();
        const t = try vm.get(ev, .{ .atom = try vm.atom("type") }, ev.asValue());
        if (t.isString() and std.mem.eql(u8, try vm.utf8(Vm.asString(t), sc.a()), "error")) {
            const m = try vm.get(ev, .{ .atom = try vm.atom("message") }, ev.asValue());
            const e = try vm.get(ev, .{ .atom = try vm.atom("error") }, ev.asValue());
            const text = if (m.isString()) try vm.utf8(Vm.asString(m), sc.a()) else "";
            var buf: [512]u8 = undefined;
            const etext: []const u8 = if (e.isUndefined()) "" else blk: {
                vm.exception = e;
                const x = p.exceptionText(&buf);
                vm.exception = Value.undefined_;
                break :blk x;
            };
            p.logf(.log, "caught: an error event dispatched at the window: {s}{s}{s}", .{ text, if (text.len > 0 and etext.len > 0) " — " else "", etext });
        }
    }
    ev.internal(Slot).flags &= ~ev_trusted;
    return Value.fromBool(try p.dispatch(this, ev));
}

// ----------------------------------------------------------------- Node

fn getNodeType(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisNode(vm, this);
    const n = pageOf(vm).doc.get(id);
    return Value.fromInt(switch (n.kind) {
        .element => 1,
        .text => if (isCdata(n)) 4 else 3,
        .comment => if (isPi(n)) 7 else 8,
        .document => 9,
        .doctype => 10,
        .fragment => 11,
    });
}

/// A CDATA section is a text node named `#cdata-section`, a processing
/// instruction a comment named by its target: the node record's name
/// is otherwise unused for both, and each is its kind's subclass
/// everywhere but the node type, the name and the serialization.
const cdata_name = "#cdata-section";
fn isCdata(n: *const dom.Node) bool {
    return n.kind == .text and n.name.ptr == cdata_name.ptr;
}
fn isPi(n: *const dom.Node) bool {
    return n.kind == .comment and n.name.len > 0;
}

/// A copy of a text or comment node in `doc`, a CDATA section or a
/// processing instruction staying one.
fn copyCharacterData(doc: *dom.Document, n: *const dom.Node) Error!NodeId {
    if (n.kind == .text) {
        const id = try doc.createText(n.text.items);
        if (isCdata(n)) doc.node(id).name = cdata_name;
        return id;
    }
    const id = try doc.createComment(n.text.items);
    if (isPi(n)) {
        doc.node(id).name = try doc.a.dupe(u8, n.name);
        doc.node(id).flags.owns_strings = true;
    }
    return id;
}

fn getPiTarget(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisNode(vm, this);
    return jsStr(vm, pageOf(vm).doc.get(id).name);
}

/// `createCDATASection(data)` (DOM §4.5): not in an HTML document, and
/// never holding `]]>`.
fn createCDATASection(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    if (p.isHtmlDoc()) return throwDom(vm, .NotSupportedError, "createCDATASection: not in an HTML document");
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const data = try strArg(vm, arg(args, 0), sc.a());
    if (std.mem.indexOf(u8, data, "]]>") != null) return throwDom(vm, .InvalidCharacterError, "createCDATASection: the data holds ]]>");
    const id = try p.doc.createText(data);
    p.doc.node(id).name = cdata_name;
    return p.wrapValue(id);
}

/// `createProcessingInstruction(target, data)` (DOM §4.5): a valid name
/// for the target, and data without `?>`.
fn createProcessingInstruction(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const target = try strArg(vm, arg(args, 0), sc.a());
    try checkName(vm, target, false);
    const data = try strArg(vm, arg(args, 1), sc.a());
    if (std.mem.indexOf(u8, data, "?>") != null) return throwDom(vm, .InvalidCharacterError, "createProcessingInstruction: the data holds ?>");
    const id = try p.doc.createComment(data);
    p.doc.node(id).name = try p.doc.a.dupe(u8, target);
    p.doc.node(id).flags.owns_strings = true; // the target is its copy
    return p.wrapValue(id);
}

fn getNodeName(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisNode(vm, this);
    const p = pageOf(vm);
    const n = p.doc.get(id);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    return switch (n.kind) {
        .element => jsStr(vm, if (n.namespace == .html and p.isHtmlDoc()) try upperName(n.name, sc.a()) else n.name),
        .text => jsStr(vm, if (isCdata(n)) "#cdata-section" else "#text"),
        .comment => jsStr(vm, if (isPi(n)) n.name else "#comment"),
        .document => jsStr(vm, "#document"),
        .doctype => jsStr(vm, n.name),
        .fragment => jsStr(vm, "#document-fragment"),
    };
}

fn getNodeValue(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisNode(vm, this);
    const n = pageOf(vm).doc.get(id);
    return switch (n.kind) {
        .text, .comment => jsStr(vm, n.text.items),
        else => Value.null_,
    };
}

fn setNodeValue(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    const n = p.doc.node(id);
    if (n.kind != .text and n.kind != .comment) return Value.undefined_;
    const v = arg(args, 0);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const text = if (v.isNullish()) "" else try strArg(vm, v, sc.a());
    try p.setText(id, text);
    return Value.undefined_;
}

fn getDataLength(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisNode(vm, this);
    const n = pageOf(vm).doc.get(id);
    // UTF-16 length, as the DOM counts.
    var count: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(n.text.items).iterator();
    while (it.nextCodepoint()) |c| count += if (c >= 0x10000) 2 else 1;
    return Value.fromInt(@intCast(count));
}

fn getTextContent(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    const n = p.doc.get(id);
    if (n.kind == .document or n.kind == .doctype) return Value.null_;
    var sc = Scratch.init(vm);
    defer sc.deinit();
    return jsStr(vm, try p.doc.textContent(id, sc.a()));
}

fn setTextContent(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    const n = p.doc.node(id);
    switch (n.kind) {
        .text, .comment => return setNodeValue(vm, this, args, Value.undefined_),
        .element, .fragment => {
            while (n.first_child) |c| p.detachNode(c);
            const v = arg(args, 0);
            if (!v.isNullish()) {
                const text = try docStr(vm, v);
                defer p.doc.a.free(text); // the text node copies it
                if (text.len > 0) try insertNode(p, id, try p.doc.createText(text), null);
            }
            p.touchAt(.text, id, "");
        },
        else => {},
    }
    return Value.undefined_;
}

fn getParentNode(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    return p.wrapValue(p.doc.get(id).parent);
}

fn getParentElement(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    const par = p.doc.get(id).parent orelse return Value.null_;
    if (p.doc.get(par).kind != .element) return Value.null_;
    return p.wrapValue(par);
}

fn getChildNodes(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var ids: std.ArrayList(NodeId) = .empty;
    var c = p.doc.get(id).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) try ids.append(sc.a(), cid);
    return nodeList(vm, ids.items);
}

fn getFirstChild(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    return p.wrapValue((try thisNodeRec(vm, this)).first_child);
}

fn getLastChild(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    return p.wrapValue((try thisNodeRec(vm, this)).last_child);
}

fn getPreviousSibling(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    return p.wrapValue((try thisNodeRec(vm, this)).prev);
}

fn getNextSibling(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    return p.wrapValue((try thisNodeRec(vm, this)).next);
}

fn getOwnerDocument(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    if (id == dom.document_id) return Value.null_;
    return p.wrapValue(dom.document_id);
}

fn getIsConnected(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    return Value.fromBool(isConnected(p.doc, id));
}

fn getBaseURI(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    _ = try thisNode(vm, this);
    const p = pageOf(vm);
    return jsStr(vm, p.nodeBase());
}

fn appendChild(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const parent = try thisNode(vm, this);
    const child = p.adoptArg(arg(args, 0)) orelse return vm.throwTypeError("appendChild: not a node");
    try insertNode(p, parent, child, null);
    return arg(args, 0);
}

fn insertBefore(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const parent = try thisNode(vm, this);
    const child = p.adoptArg(arg(args, 0)) orelse return vm.throwTypeError("insertBefore: not a node");
    const ref = arg(args, 1);
    const before: ?NodeId = if (ref.isNullish()) null else (p.nodeOfValue(ref) orelse return vm.throwTypeError("insertBefore: the reference is not a node"));
    try insertNode(p, parent, child, before);
    return arg(args, 0);
}

fn removeChild(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const parent = try thisNode(vm, this);
    const child = p.nodeOfValue(arg(args, 0)) orelse return vm.throwTypeError("removeChild: not a node");
    if (p.doc.get(child).parent != parent) return throwDom(vm, .NotFoundError, "the node is not a child");
    p.detachNode(child);
    return arg(args, 0);
}

fn replaceChild(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const parent = try thisNode(vm, this);
    const new_child = p.adoptArg(arg(args, 0)) orelse return vm.throwTypeError("replaceChild: not a node");
    const old = p.nodeOfValue(arg(args, 1)) orelse return vm.throwTypeError("replaceChild: not a node");
    if (p.doc.get(old).parent != parent) return throwDom(vm, .NotFoundError, "the node is not a child");
    const next = p.doc.get(old).next;
    p.detachNode(old);
    try insertNode(p, parent, new_child, if (next == new_child) null else next);
    return arg(args, 1);
}

fn cloneNode(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    const deep = vm.toBoolean(arg(args, 0));
    if (p.doc.get(id).kind == .document) {
        // A document's clone is a new document of the same kind, its
        // children copied in when deep.
        const from = p.doc;
        const di = try p.newDocument(null, p.isHtmlDoc(), null, if (p.cur == 0) p.url else p.docs.items[p.cur].url);
        p.switchTo(di);
        p.doc.quirks = from.quirks;
        if (deep) {
            var c = from.get(dom.document_id).first_child;
            while (c) |cid| : (c = from.get(cid).next) p.doc.appendChild(dom.document_id, try adopt(p, from, cid));
        }
        return p.wrapValue(dom.document_id);
    }
    const copy = try cloneSubtree(p, id, deep);
    return p.wrapValue(copy);
}

/// `document.importNode(node, deep)` (DOM §4.5): a clone in this
/// document; a node of another of the page's documents is copied over.
fn importNode(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const here = try thisNode(vm, this);
    if (p.doc.get(here).kind != .document) return vm.throwTypeError("importNode: not a document");
    const v = arg(args, 0);
    if (!v.isObject() or Vm.asObject(v).class != .dom or Vm.asObject(v).internal(Slot).kind != slot_node) return vm.throwTypeError("importNode: not a node");
    const s = Vm.asObject(v).internal(Slot);
    const deep = vm.toBoolean(arg(args, 1));
    if (s.doc == p.cur) {
        if (p.doc.get(s.id).kind == .document) return throwDom(vm, .NotSupportedError, "importNode: a document cannot be imported");
        return p.wrapValue(try cloneSubtree(p, s.id, deep));
    }
    if (s.doc >= p.docs.items.len) return vm.throwTypeError("importNode: not a node");
    const from = p.docs.items[s.doc].doc;
    if (from.get(s.id).kind == .document) return throwDom(vm, .NotSupportedError, "importNode: a document cannot be imported");
    const copy = try adopt(p, from, s.id);
    if (!deep) while (p.doc.get(copy).first_child) |c| p.doc.detach(c);
    var it = ShadowWalk.init(p.doc, copy);
    while (it.next()) |id| ceTryUpgrade(p, id);
    return p.wrapValue(copy);
}

/// `document.adoptNode(node)` (DOM §4.5): out of its parent, into this
/// document (a node of another of the page's documents is copied over,
/// its wrapper following the copy).
fn adoptNode(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const here = try thisNode(vm, this);
    if (p.doc.get(here).kind != .document) return vm.throwTypeError("adoptNode: not a document");
    const v = arg(args, 0);
    if (!v.isObject() or Vm.asObject(v).class != .dom or Vm.asObject(v).internal(Slot).kind != slot_node) return vm.throwTypeError("adoptNode: not a node");
    const s = Vm.asObject(v).internal(Slot);
    if (s.doc == p.cur) {
        const n = p.doc.get(s.id);
        if (n.kind == .document) return throwDom(vm, .NotSupportedError, "adoptNode: a document cannot be adopted");
        if (n.kind == .fragment and n.shadow != null) return throwDom(vm, .HierarchyRequestError, "adoptNode: a shadow root cannot be adopted");
        p.detachNode(s.id);
        return v;
    }
    _ = p.adoptArg(v) orelse return vm.throwTypeError("adoptNode: not a node");
    return v;
}

fn containsNode(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    const other = p.nodeOfValue(arg(args, 0)) orelse return Value.false_;
    return Value.fromBool(isAncestor(p.doc, id, other));
}

fn hasChildNodes(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return Value.fromBool((try thisNodeRec(vm, this)).first_child != null);
}

fn compareDocumentPosition(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    const other = p.nodeOfValue(arg(args, 0)) orelse return vm.throwTypeError("not a node");
    if (id == other) return Value.fromInt(0);
    if (isAncestor(p.doc, id, other)) return Value.fromInt(16 | 4); // contained by, following
    if (isAncestor(p.doc, other, id)) return Value.fromInt(8 | 2); // contains, preceding
    var w = p.doc.walk(dom.document_id);
    while (w.next()) |n| {
        if (n == id) return Value.fromInt(4);
        if (n == other) return Value.fromInt(2);
    }
    return Value.fromInt(1 | 32);
}

/// DOM §4.4 `getRootNode({ composed })`: the root of the node's tree —
/// a shadow root for a node in a shadow tree — or, composed, its
/// shadow-including root.
fn getRootNode(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var cur = try thisNode(vm, this);
    var composed = false;
    const opts = arg(args, 0);
    if (opts.isObject()) composed = vm.toBoolean(try vm.get(Vm.asObject(opts), .{ .atom = try vm.atom("composed") }, opts));
    if (composed) {
        while (p.doc.shadowParent(cur)) |par| cur = par;
    } else while (p.doc.get(cur).parent) |par| cur = par;
    return p.wrapValue(cur);
}

// ----------------------------------------------------------- shadow DOM

/// DOM §4.2.2.4's retargeting: `a` seen from `b` — while `a` is in a
/// shadow tree `b` is not inside, its host.
fn retargetNode(doc: *const dom.Document, a0: NodeId, b: NodeId) NodeId {
    var a = a0;
    while (true) {
        const r = doc.treeRoot(a);
        if (!doc.isShadowRoot(r)) return a;
        var c: ?NodeId = b;
        while (c) |x| : (c = doc.shadowParent(x)) if (x == r) return a;
        a = doc.get(r).shadow.?;
    }
}

/// `attachShadow({ mode, delegatesFocus, slotAssignment, clonable,
/// serializable })` (DOM §4.9).
fn attachShadow(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const init = arg(args, 0);
    if (!init.isObject()) return vm.throwTypeError("attachShadow: the init dictionary is required");
    const io = Vm.asObject(init);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const mode_v = try vm.get(io, .{ .atom = try vm.atom("mode") }, init);
    const mode = try strArg(vm, mode_v, sc.a());
    const closed = std.mem.eql(u8, mode, "closed");
    if (!closed and !std.mem.eql(u8, mode, "open")) return vm.throwTypeError("attachShadow: mode must be 'open' or 'closed'");
    var si: dom.ShadowInit = .{};
    si.delegates_focus = vm.toBoolean(try vm.get(io, .{ .atom = try vm.atom("delegatesFocus") }, init));
    si.clonable = vm.toBoolean(try vm.get(io, .{ .atom = try vm.atom("clonable") }, init));
    si.serializable = vm.toBoolean(try vm.get(io, .{ .atom = try vm.atom("serializable") }, init));
    const sa = try vm.get(io, .{ .atom = try vm.atom("slotAssignment") }, init);
    if (!sa.isUndefined()) {
        const sav = try strArg(vm, sa, sc.a());
        if (std.mem.eql(u8, sav, "manual")) si.manual = true else if (!std.mem.eql(u8, sav, "named")) return vm.throwTypeError("attachShadow: slotAssignment must be 'named' or 'manual'");
    }
    const n = p.doc.get(id);
    if (!dom.validShadowHost(n)) return throwDom(vm, .NotSupportedError, "attachShadow: this element cannot host a shadow root");
    if (n.shadow) |existing| {
        // DOM §4.2.14 step 5: a declarative root of the same mode is
        // taken over — emptied, and no longer declarative.
        const en = p.doc.get(existing);
        if (!en.shadow_init.declarative or en.flags.shadow_closed != closed) return throwDom(vm, .NotSupportedError, "attachShadow: the element already has a shadow root");
        while (p.doc.get(existing).first_child) |c| p.detachNode(c);
        p.doc.node(existing).shadow_init.declarative = false;
        return p.wrapValue(existing);
    }
    const root = try p.doc.attachShadow(id, closed);
    p.doc.node(root).shadow_init = si;
    p.touchAt(.shadow_root, id, "");
    p.slotsChanged();
    return p.wrapValue(root);
}

fn getShadowRoot(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const root = p.doc.get(id).shadow orelse return Value.null_;
    if (p.doc.get(root).flags.shadow_closed) return Value.null_;
    return p.wrapValue(root);
}

fn thisShadowRoot(vm: *Vm, this: Value) Error!NodeId {
    const id = try thisNode(vm, this);
    if (!pageOf(vm).doc.isShadowRoot(id)) return vm.throwTypeError("Illegal invocation (not a ShadowRoot)");
    return id;
}

fn shadowMode(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisShadowRoot(vm, this);
    return jsStr(vm, if (pageOf(vm).doc.get(id).flags.shadow_closed) "closed" else "open");
}

fn shadowHost(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisShadowRoot(vm, this);
    return p.wrapValue(p.doc.get(id).shadow);
}

fn shadowInitOf(vm: *Vm, this: Value) Error!dom.ShadowInit {
    const id = try thisShadowRoot(vm, this);
    return pageOf(vm).doc.get(id).shadow_init;
}
fn shadowDelegatesFocus(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return Value.fromBool((try shadowInitOf(vm, this)).delegates_focus);
}
fn shadowClonable(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return Value.fromBool((try shadowInitOf(vm, this)).clonable);
}
fn shadowSerializable(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return Value.fromBool((try shadowInitOf(vm, this)).serializable);
}
fn shadowSlotAssignment(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return jsStr(vm, if ((try shadowInitOf(vm, this)).manual) "manual" else "named");
}

/// `getHTML({ serializableShadowRoots, shadowRoots })` on an element or
/// a shadow root (HTML §8.5.1): the inner markup, with the shadow roots
/// the options name written as declarative templates.
fn getHTMLNative(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var opts: html.SerializeOptions = .{};
    var roots: std.ArrayList(NodeId) = .empty;
    const o = arg(args, 0);
    if (o.isObject()) {
        const oo = Vm.asObject(o);
        opts.serializable_shadow_roots = vm.toBoolean(try vm.get(oo, .{ .atom = try vm.atom("serializableShadowRoots") }, o));
        const list = try vm.get(oo, .{ .atom = try vm.atom("shadowRoots") }, o);
        if (list.isObject()) {
            const lo = Vm.asObject(list);
            const n: usize = @intFromFloat(@max(0, @min(1 << 16, try vm.toNumber(try vm.get(lo, .{ .atom = vm.atoms.length }, list)))));
            for (0..n) |i| {
                const v = try vm.get(lo, .{ .index = @intCast(i) }, list);
                if (!v.isObject()) return vm.throwTypeError("getHTML: shadowRoots holds a non-ShadowRoot");
                const vo = Vm.asObject(v);
                if (vo.class != .dom or vo.internal(Slot).kind != slot_node or vo.internal(Slot).doc != p.cur or !p.doc.isShadowRoot(vo.internal(Slot).id)) return vm.throwTypeError("getHTML: shadowRoots holds a non-ShadowRoot");
                try roots.append(sc.a(), vo.internal(Slot).id);
            }
        }
        opts.shadow_roots = roots.items;
    }
    var out: std.ArrayList(u8) = .empty;
    try html.serializeWith(sc.a(), p.doc, id, opts, &out);
    return jsStr(vm, out.items);
}

/// `setHTMLUnsafe(html)` on an element or a shadow root: its children
/// replaced by the markup, parsed as `innerHTML` is but with declarative
/// shadow roots made.
fn setHTMLUnsafeNative(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const markup = try strArg(vm, arg(args, 0), sc.a());
    const ctx = if (p.doc.isShadowRoot(id)) p.doc.get(id).shadow.? else id;
    const target = if (p.doc.get(id).template_contents) |tc| tc else id;
    const frag = try parseIntoWith(p, markup, ctx, true);
    while (p.doc.get(target).first_child) |c| p.detachNode(c);
    try insertNode(p, target, frag, null);
    return Value.undefined_;
}

/// `Document.parseHTMLUnsafe(html)`: a new HTML document from the
/// markup, declarative shadow roots included, its scripts never run.
fn parseHTMLUnsafeNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const markup = try strArg(vm, arg(args, 0), sc.a());
    const di = try p.newDocument(markup, true, null, "about:blank");
    p.docs.items[di].scripts_off = true;
    p.switchTo(di);
    var w = p.doc.walk(dom.document_id);
    while (w.next()) |n| if (p.doc.isHtml(n, "script")) {
        p.doc.node(n).flags.script_started = true;
    };
    return p.wrapValue(dom.document_id);
}

fn getSlotAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "slot");
}
fn setSlotAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "slot", arg(args, 0));
}

/// `assignedSlot`: the slot a node is assigned to, when that slot's
/// shadow root is open (DOM §4.2.9).
fn getAssignedSlot(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    const s = p.doc.assignedSlot(id) orelse return Value.null_;
    if (p.doc.get(p.doc.treeRoot(s)).flags.shadow_closed) return Value.null_;
    return p.wrapValue(s);
}

/// A slot's assigned nodes (DOM §4.2.2.3), or with `flatten` its
/// flattened ones: slots among them replaced by theirs, and a slot with
/// none by its own children.
fn slotNodes(p: *Page, slot: NodeId, flatten: bool, elements_only: bool, a: std.mem.Allocator, out: *std.ArrayList(NodeId)) Error!void {
    const doc = p.doc;
    var assigned: std.ArrayList(NodeId) = .empty;
    const root = doc.treeRoot(slot);
    if (doc.isShadowRoot(root)) {
        const host = doc.get(root).shadow.?;
        var c = doc.get(host).first_child;
        while (c) |cid| : (c = doc.get(cid).next) if (doc.assignedSlot(cid) == slot) try assigned.append(a, cid);
    }
    if (flatten and assigned.items.len == 0) {
        var c = doc.get(slot).first_child;
        while (c) |cid| : (c = doc.get(cid).next) try assigned.append(a, cid);
    }
    for (assigned.items) |n| {
        if (flatten and doc.isHtml(n, "slot") and doc.isShadowRoot(doc.treeRoot(n))) {
            try slotNodes(p, n, true, elements_only, a, out);
            continue;
        }
        if (elements_only and doc.get(n).kind != .element) continue;
        try out.append(a, n);
    }
}

fn slotListNative(vm: *Vm, this: Value, args: []const Value, elements_only: bool) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var flatten = false;
    const opts = arg(args, 0);
    if (opts.isObject()) flatten = vm.toBoolean(try vm.get(Vm.asObject(opts), .{ .atom = try vm.atom("flatten") }, opts));
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var ids: std.ArrayList(NodeId) = .empty;
    try slotNodes(p, id, flatten, elements_only, sc.a(), &ids);
    return nodeList(vm, ids.items);
}
fn slotAssignedNodes(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return slotListNative(vm, this, args, false);
}
fn slotAssignedElements(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return slotListNative(vm, this, args, true);
}

/// `adoptedStyleSheets` of a document or a shadow root (CSSOM §6.1.3):
/// the array the script set (kept on the wrapper), and what the
/// cascade reads — the document's `adopted` list for this tree.
fn adoptedScope(vm: *Vm, this: Value) Error!NodeId {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    if (id != dom.document_id and !p.doc.isShadowRoot(id)) return vm.throwTypeError("Illegal invocation (adoptedStyleSheets)");
    return id;
}

fn getAdoptedSheets(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    _ = try adoptedScope(vm, this);
    const o = Vm.asObject(this);
    if (try vm.objects.getOwn(o, .{ .atom = try vm.atom("__adopted") })) |own| if (own.val.isObject()) return own.val;
    const arr = try vm.newArray(0);
    try vm.defineValue(o, "__adopted", arr.asValue(), .hidden);
    return arr.asValue();
}

fn setAdoptedSheets(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const scope = try adoptedScope(vm, this);
    const v = arg(args, 0);
    if (!v.isObject()) return vm.throwTypeError("adoptedStyleSheets: not an array");
    var list: std.ArrayList(Value) = .empty;
    defer list.deinit(p.a);
    try vm.iterableToList(v, &list);
    var idx: std.ArrayList(u32) = .empty;
    defer idx.deinit(p.a);
    for (list.items) |sv| {
        if (!sv.isObject() or Vm.asObject(sv).class != .dom) return vm.throwTypeError("adoptedStyleSheets: not a CSSStyleSheet");
        const s = Vm.asObject(sv).internal(Slot);
        if (s.kind != slot_sheet or s.flags & sheet_constructed == 0) return throwDom(vm, .NotAllowedError, "adoptedStyleSheets: only constructed sheets can be adopted");
        try idx.append(p.a, s.id);
    }
    const doc = p.doc;
    var i: usize = 0;
    while (i < doc.adopted.items.len) {
        if (doc.adopted.items[i].scope == scope) _ = doc.adopted.orderedRemove(i) else i += 1;
    }
    for (idx.items) |k| try doc.adopted.append(doc.a, .{ .scope = scope, .sheet = k });
    // The getter answers with an array of the same sheets.
    const arr = try vm.arrayFromList(list.items);
    try vm.defineValue(Vm.asObject(this), "__adopted", arr.asValue(), .hidden);
    p.markSheets();
    p.touchAt(.sheet, dom.document_id, "adopted");
    return Value.undefined_;
}

fn constructedText(p: *Page, id: NodeId) ?[]const u8 {
    if (id >= p.doc.constructed.items.len) return null;
    return p.doc.constructed.items[id] orelse "";
}

/// `replaceSync(text)` / `replace(text)` on a constructed sheet: its
/// text is the new one (`@import` rules are dropped, as CSSOM says).
fn sheetSetConstructed(vm: *Vm, this: Value, text_v: Value) Error!void {
    const p = pageOf(vm);
    const o = Vm.asObject(this);
    const s = o.internal(Slot);
    if (s.flags & sheet_constructed == 0) return throwDom(vm, .NotAllowedError, "replace: only a constructed sheet can be replaced");
    p.switchTo(s.doc);
    const doc = p.doc;
    if (s.id >= doc.constructed.items.len) return vm.throwTypeError("replace: not a sheet");
    const text = try strArg(vm, text_v, doc.a);
    if (doc.constructed.items[s.id]) |old| doc.a.free(old);
    doc.constructed.items[s.id] = text;
    p.markSheets();
    p.touchAt(.sheet, dom.document_id, "constructed");
}

fn sheetReplaceSync(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    _ = try thisSheet(vm, this);
    try sheetSetConstructed(vm, this, arg(args, 0));
    return Value.undefined_;
}

fn sheetReplace(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    _ = try thisSheet(vm, this);
    sheetSetConstructed(vm, this, arg(args, 0)) catch |e| switch (e) {
        error.Exception => {
            const ex = vm.exception;
            vm.exception = Value.undefined_;
            const cap = try js.builtins.promise.newCapability(vm, vm.intrinsics.promise_ctor.asValue());
            _ = try vm.call(cap.reject, Value.undefined_, &.{ex});
            return cap.promise;
        },
        else => return e,
    };
    return js.realm.promiseResolve(vm, this);
}

// ------------------------------------------------------------- Document

fn getDocumentElement(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    var c = p.doc.get(dom.document_id).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.get(cid).kind == .element) return p.wrapValue(cid);
    return Value.null_;
}

fn childElementNamed(p: *Page, parent: NodeId, name: []const u8) ?NodeId {
    var c = p.doc.get(parent).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.isHtml(cid, name)) return cid;
    return null;
}

fn getHead(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    var c = p.doc.get(dom.document_id).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.isHtml(cid, "html")) return p.wrapValue(childElementNamed(p, cid, "head"));
    return Value.null_;
}

fn getBody(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    var c = p.doc.get(dom.document_id).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.isHtml(cid, "html")) return p.wrapValue(childElementNamed(p, cid, "body") orelse childElementNamed(p, cid, "frameset"));
    return Value.null_;
}

fn titleElement(p: *Page) ?NodeId {
    var w = p.doc.walk(dom.document_id);
    while (w.next()) |id| if (p.doc.isHtml(id, "title")) return id;
    return null;
}

fn getTitle(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    const t = titleElement(p) orelse return jsStr(vm, "");
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const text = try p.doc.textContent(t, sc.a());
    // Whitespace collapsed and trimmed, as the getter says.
    var out: std.ArrayList(u8) = .empty;
    var space = true;
    for (text) |ch| {
        if (std.ascii.isWhitespace(ch)) {
            if (!space) try out.append(sc.a(), ' ');
            space = true;
        } else {
            try out.append(sc.a(), ch);
            space = false;
        }
    }
    return jsStr(vm, std.mem.trimEnd(u8, out.items, " "));
}

fn setTitle(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    const text = try docStr(vm, arg(args, 0));
    defer p.doc.a.free(text);
    const t = titleElement(p) orelse blk: {
        // No title yet: one in the head, if there is a head.
        var c = p.doc.get(dom.document_id).first_child;
        while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.isHtml(cid, "html")) {
            const head = childElementNamed(p, cid, "head") orelse return Value.undefined_;
            const t = try p.doc.createElement(.html, "title");
            p.doc.appendChild(head, t);
            break :blk t;
        };
        return Value.undefined_;
    };
    while (p.doc.get(t).first_child) |c| p.doc.detach(c);
    p.doc.appendChild(t, try p.doc.createText(text));
    p.touchAt(.title, dom.document_id, "");
    if (p.host.changed) |f| f(p.host.ctx, .title, std.mem.trim(u8, text, " \t\r\n"));
    return Value.undefined_;
}

/// `document.write(...)`: while a parser-inserted script runs, its
/// markup goes right after the script element, parsed as the parser
/// would have parsed it there; from anywhere else it is refused with a
/// log line (a document is never blown away here).
fn documentWriteText(vm: *Vm, args: []const Value, newline: bool) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var text: std.ArrayList(u8) = .empty;
    for (args) |a| try text.appendSlice(sc.a(), try strArg(vm, a, sc.a()));
    if (newline) try text.append(sc.a(), '\n');
    // A document opened by script gathers what is written until close.
    if (p.docs.items[p.cur].open) {
        try p.docs.items[p.cur].write_buf.appendSlice(p.a, text.items);
        try reparseOpened(p);
        return Value.undefined_;
    }
    // A script writing into another document (a frame's, one it
    // made) has no parser there: HTML §8.4.3 opens that document first,
    // and what is written is parsed when it is closed.
    if (p.current_script == null or p.current_script_doc != p.cur) if (p.cur != 0) {
        p.docs.items[p.cur].open = true;
        p.docs.items[p.cur].write_buf.clearRetainingCapacity();
        try p.docs.items[p.cur].write_buf.appendSlice(p.a, text.items);
        try reparseOpened(p);
        return Value.undefined_;
    };
    const script = p.current_script orelse {
        p.log(.warn, "script: document.write outside a parser-inserted script is ignored");
        return Value.undefined_;
    };
    if (p.current_script_doc != p.cur) {
        p.log(.warn, "script: document.write from another document's script is ignored");
        return Value.undefined_;
    }
    const parent = p.doc.get(script).parent orelse return Value.undefined_;
    const frag = try parseInto(p, text.items, parent);
    try insertNode(p, parent, frag, p.doc.get(script).next);
    return Value.undefined_;
}

/// `document.open()`: the document emptied, what `write` adds gathered
/// until `close()` parses it whole and adopts the tree — a document's
/// nodes cannot be replaced in place, so they are copied in.
fn documentOpen(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    if (p.cur == 0) {
        p.log(.warn, "script: document.open() on the page's own document is ignored");
        return this;
    }
    while (p.doc.get(dom.document_id).first_child) |c| p.detachNode(c);
    p.docs.items[p.cur].open = true;
    p.docs.items[p.cur].write_buf.clearRetainingCapacity();
    return this;
}

fn documentClose(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    const entry = &p.docs.items[p.cur];
    if (!entry.open) return Value.undefined_;
    entry.open = false;
    // The end of the input: an empty write is still a document.
    try reparseOpened(p);
    entry.write_buf.clearRetainingCapacity();
    return Value.undefined_;
}

/// What has been written into an opened document so far, parsed whole
/// in place of its children: a script sees what it wrote at once, as
/// with the parser HTML's `document.open` makes, though a later write
/// makes the nodes again. Scripts written in are started (this parser
/// runs none): moved into another document, they do not run there.
fn reparseOpened(p: *Page) Error!void {
    while (p.doc.get(dom.document_id).first_child) |c| p.detachNode(c);
    var scratch = std.heap.ArenaAllocator.init(p.a);
    defer scratch.deinit();
    const parsed = try html.parse(scratch.allocator(), p.docs.items[p.cur].write_buf.items, .{ .scripting = true });
    var w = parsed.walk(dom.document_id);
    while (w.next()) |id| if (parsed.isHtml(id, "script")) {
        parsed.node(id).flags.script_started = true;
    };
    var c = parsed.get(dom.document_id).first_child;
    while (c) |cid| : (c = parsed.get(cid).next) {
        const copy = try adopt(p, parsed, cid);
        p.doc.appendChild(dom.document_id, copy);
    }
    p.doc.quirks = parsed.quirks;
    p.touchAt(.document, dom.document_id, "");
}

fn getPublicId(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisNode(vm, this);
    return jsStr(vm, pageOf(vm).doc.get(id).public_id orelse "");
}

fn getSystemId(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisNode(vm, this);
    return jsStr(vm, pageOf(vm).doc.get(id).system_id orelse "");
}

fn documentWrite(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    _ = try thisNode(vm, this);
    return documentWriteText(vm, args, false);
}

fn documentWriteln(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    _ = try thisNode(vm, this);
    return documentWriteText(vm, args, true);
}

/// `iframe.contentDocument` (an object's, a frame's): the document the
/// element holds, loaded on first touch; null for any other element.
fn getContentDocument(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if (!(p.doc.isHtml(id, "iframe") or p.doc.isHtml(id, "object") or p.doc.isHtml(id, "frame") or p.doc.isHtml(id, "embed"))) return Value.null_;
    const di = try p.frameDocument(id);
    // HTML §4.8.5: null unless the caller is of the document's origin.
    if (!p.sameOriginDocs(p.incumbent(), di)) return Value.null_;
    p.switchTo(di);
    return p.wrapValue(dom.document_id);
}

fn getContentWindow(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if (!(p.doc.isHtml(id, "iframe") or p.doc.isHtml(id, "object") or p.doc.isHtml(id, "frame"))) return Value.null_;
    const di = try p.frameDocument(id);
    p.xo_how = "a frame element's contentWindow";
    return p.windowFor(p.incumbent(), di);
}

fn getDoctype(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    var c = p.doc.get(dom.document_id).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.get(cid).kind == .doctype) return p.wrapValue(cid);
    return Value.null_;
}

/// `document.implementation`, one object per document.
fn getImplementation(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    const w = try p.wrap(dom.document_id);
    if (try vm.objects.getOwn(w, .{ .atom = try vm.atom("__impl") })) |own| return own.val;
    const o = try vm.newObject();
    _ = try vm.defineNative(o, "createDocument", 2, implCreateDocument);
    _ = try vm.defineNative(o, "createHTMLDocument", 0, implCreateHTMLDocument);
    _ = try vm.defineNative(o, "createDocumentType", 3, implCreateDocumentType);
    _ = try vm.defineNative(o, "hasFeature", 0, implHasFeature);
    _ = try vm.objects.defineOwn(w, .{ .atom = try vm.atom("__impl") }, o.asValue(), .hidden);
    return o.asValue();
}

fn namespaceOf(text: []const u8) dom.Namespace {
    if (std.mem.eql(u8, text, "http://www.w3.org/2000/svg")) return .svg;
    if (std.mem.eql(u8, text, "http://www.w3.org/1998/Math/MathML")) return .mathml;
    return .html;
}

/// A new, XML-flavoured document (names keep their case), with a root
/// element when a name is given and the doctype adopted when given.
fn implCreateDocument(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const di = try p.newDocument(null, false, null, "about:blank");
    const saved = p.cur;
    p.switchTo(di);
    defer p.switchTo(saved);
    const dt = arg(args, 2);
    if (!dt.isNullish()) if (p.adoptArg(dt)) |d| if (p.doc.get(d).kind == .doctype) p.doc.appendChild(dom.document_id, d);
    const qn = arg(args, 1);
    if (!qn.isNullish()) {
        const qname = try strArg(vm, qn, sc.a());
        if (qname.len > 0) {
            try checkName(vm, qname, true);
            const nsv = arg(args, 0);
            const ns: dom.Namespace = if (nsv.isNullish()) .html else namespaceOf(try strArg(vm, nsv, sc.a()));
            const root = try p.doc.createElement(ns, try p.doc.a.dupe(u8, qname));
            p.doc.appendChild(dom.document_id, root);
        }
    }
    return p.wrapValue(dom.document_id);
}

fn implCreateHTMLDocument(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const t = arg(args, 0);
    const title = if (t.isUndefined()) "" else try strArg(vm, t, sc.a());
    const markup = if (t.isUndefined()) "<!DOCTYPE html><html><head></head><body></body></html>" else try std.fmt.allocPrint(sc.a(), "<!DOCTYPE html><html><head><title></title></head><body></body></html>", .{});
    const di = try p.newDocument(markup, true, null, "about:blank");
    const saved = p.cur;
    p.switchTo(di);
    defer p.switchTo(saved);
    if (title.len > 0) if (titleElement(p)) |te| p.doc.appendChild(te, try p.doc.createText(try p.doc.a.dupe(u8, title)));
    return p.wrapValue(dom.document_id);
}

/// A doctype node, in a document of its own until adopted.
fn implCreateDocumentType(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name = try strArg(vm, arg(args, 0), sc.a());
    try checkName(vm, name, true);
    const pub_id = try strArg(vm, arg(args, 1), sc.a());
    const sys_id = try strArg(vm, arg(args, 2), sc.a());
    const di = try p.newDocument(null, false, null, "about:blank");
    const saved = p.cur;
    p.switchTo(di);
    defer p.switchTo(saved);
    const dt = try p.doc.createDoctype(try p.doc.a.dupe(u8, name), try p.doc.a.dupe(u8, pub_id), try p.doc.a.dupe(u8, sys_id));
    return p.wrapValue(dt);
}

fn implHasFeature(_: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    return Value.true_;
}

/// An XML Name check, as createElement/createDocumentType want it: a
/// letter, '_' or ':' first, then letters, digits, '-', '.', '_', ':';
/// with `qualified`, at most one ':' and not at either end.
fn checkName(vm: *Vm, name: []const u8, qualified: bool) Error!void {
    if (name.len == 0) return throwDom(vm, .InvalidCharacterError, "an empty name");
    var colons: usize = 0;
    for (name, 0..) |c, i| {
        const start_ok = std.ascii.isAlphabetic(c) or c == '_' or c == ':' or c >= 0x80;
        const rest_ok = start_ok or std.ascii.isDigit(c) or c == '-' or c == '.';
        if (i == 0 and !start_ok) return throwDom(vm, .InvalidCharacterError, "not a name");
        if (!rest_ok) return throwDom(vm, .InvalidCharacterError, "not a name");
        if (c == ':') colons += 1;
    }
    if (qualified) {
        if (colons > 1 or name[0] == ':' or name[name.len - 1] == ':') return throwDom(vm, .NamespaceError, "not a qualified name");
    }
}

fn getLocation(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    _ = try thisNode(vm, this);
    const p = pageOf(vm);
    if (p.cur == 0) return p.location_obj.asValue();
    const l = p.docs.items[p.cur].loc;
    return if (l.isObject()) l else Value.null_;
}

fn collectByTag(vm: *Vm, this: Value, names: []const []const u8) Error!Value {
    const p = pageOf(vm);
    const root = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var ids: std.ArrayList(NodeId) = .empty;
    var w = p.doc.walk(root);
    while (w.next()) |id| for (names) |nm| if (p.doc.isHtml(id, nm)) {
        try ids.append(sc.a(), id);
        break;
    };
    return nodeList(vm, ids.items);
}

fn getForms(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const root = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var ids: std.ArrayList(NodeId) = .empty;
    var w = p.doc.walk(root);
    while (w.next()) |id| if (p.doc.isHtml(id, "form")) try ids.append(sc.a(), id);
    return namedCollection(vm, ids.items);
}
fn getImages(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return collectByTag(vm, this, &.{"img"});
}
fn getScripts(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return collectByTag(vm, this, &.{"script"});
}
fn getLinks(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const root = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var ids: std.ArrayList(NodeId) = .empty;
    var w = p.doc.walk(root);
    while (w.next()) |id| if ((p.doc.isHtml(id, "a") or p.doc.isHtml(id, "area")) and p.doc.hasAttr(id, "href")) try ids.append(sc.a(), id);
    return nodeList(vm, ids.items);
}

fn getDocumentURL(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    _ = try thisNode(vm, this);
    const p = pageOf(vm);
    return jsStr(vm, p.nodeBase());
}

fn getReadyState(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    _ = try thisNode(vm, this);
    const p = pageOf(vm);
    return jsStr(vm, @tagName(if (p.cur == 0) p.ready_state else if (p.docs.items[p.cur].owner != null) p.docs.items[p.cur].ready else ReadyState.complete));
}

fn getDefaultView(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    return p.viewOf(p.cur);
}

fn getCharacterSet(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    _ = try thisNode(vm, this);
    return jsStr(vm, "UTF-8");
}

fn getCompatMode(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    _ = try thisNode(vm, this);
    return jsStr(vm, if (pageOf(vm).doc.quirks == .quirks) "BackCompat" else "CSS1Compat");
}

/// `document.activeElement` and a shadow root's (HTML §6.6.5): the
/// focused element retargeted against the tree asked — the host in the
/// document of a focused element inside a component — else the body for
/// a document and null for a shadow root.
fn getActiveElement(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const root = try thisNode(vm, this);
    const is_doc = p.doc.get(root).kind == .document;
    const focused: ?NodeId = if (p.cur == 0) p.focused else if (p.docs.items[p.cur].owner != null) p.doc.focused else null;
    if (focused) |f| if (f < p.doc.nodes.len and p.doc.isConnected(f)) {
        var a = f;
        while (true) {
            const r = p.doc.treeRoot(a);
            if (r == root) return p.wrapValue(a);
            a = p.doc.get(r).shadow orelse break; // not in a shadow tree
        }
    };
    return if (is_doc) getBody(vm, this, &.{}, Value.undefined_) else Value.null_;
}

/// HTML §8.1.8.2's GlobalEventHandlers, by event name (those a page
/// here can hear, and the common rest).
const global_handlers = [_][]const u8{
    "abort",      "animationend",  "animationiteration", "animationstart", "auxclick",    "beforeinput",  "blur",         "cancel",
    "change",     "click",         "close",              "contextmenu",    "dblclick",    "drag",         "dragend",      "dragenter",
    "dragleave",  "dragover",      "dragstart",          "drop",           "error",       "focus",        "input",        "invalid",
    "keydown",    "keypress",      "keyup",              "load",           "mousedown",   "mouseenter",   "mouseleave",   "mousemove",
    "mouseout",   "mouseover",     "mouseup",            "pointercancel",  "pointerdown", "pointerenter", "pointerleave", "pointermove",
    "pointerout", "pointerover",   "pointerup",          "reset",          "resize",      "scroll",       "select",       "submit",
    "toggle",     "transitionend", "wheel",
};

/// WindowEventHandlers, the window's alone.
const window_handlers = [_][]const u8{ "beforeunload", "hashchange", "languagechange", "message", "offline", "online", "pagehide", "pageshow", "popstate", "rejectionhandled", "storage", "unhandledrejection", "unload" };

/// An event handler attribute's setter: the value (an object, else
/// null — WebIDL's [LegacyTreatNonObjectAsNull]) becomes the target's
/// own property of the attribute's name, which dispatch reads.
fn setHandlerAttribute(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    if (!this.isObject()) return Value.undefined_;
    const f = vm.current_native orelse return Value.undefined_;
    const key = try vm.toPropertyKey(Vm.functionData(f).data);
    const v = arg(args, 0);
    _ = try vm.objects.defineOwn(Vm.asObject(this), key, if (v.isObject()) v else Value.null_, .hidden);
    // A handler may cancel a wheel (not on the document's roots, where
    // it is passive: DOM §2.7) or take a key: the window must know.
    if (v.isObject()) {
        const p = pageOf(vm);
        var nb: [24]u8 = undefined;
        const name = js.builtins.utf8Clip(vm, Vm.asString(Vm.functionData(f).data), &nb);
        const node = p.nodeOfValue(this);
        const root = if (node) |id| id == dom.document_id or p.doc.isHtml(id, "html") or p.doc.isHtml(id, "body") else true;
        p.noteHandler(name, root);
    }
    return Value.undefined_;
}

/// Whether the element can take the focus by a script's `focus()`:
/// HTML §6.6.3's focusable areas that need no layout to name — a
/// control not disabled (an input not hidden), a link with an href, an
/// element with a `tabindex` or `contenteditable`.
fn isFocusable(d: *const dom.Document, id: NodeId) bool {
    const n = d.get(id);
    if (n.kind != .element) return false;
    if (d.hasAttr(id, "tabindex")) return true;
    if (n.namespace != .html) return false;
    if (d.isHtml(id, "a") or d.isHtml(id, "area")) return d.hasAttr(id, "href");
    if (d.isHtml(id, "input") or d.isHtml(id, "button") or d.isHtml(id, "select") or d.isHtml(id, "textarea")) {
        if (d.hasAttr(id, "disabled")) return false;
        if (d.isHtml(id, "input")) if (d.getAttr(id, "type")) |t| if (std.ascii.eqlIgnoreCase(t, "hidden")) return false;
        return true;
    }
    if (d.getAttr(id, "contenteditable")) |v| return !std.ascii.eqlIgnoreCase(v, "false");
    return false;
}

/// An input whose value is text the user types, or a textarea.
fn isTextControl(d: *const dom.Document, id: NodeId) bool {
    if (d.isHtml(id, "textarea")) return true;
    if (!d.isHtml(id, "input")) return false;
    const t = d.getAttr(id, "type") orelse return true;
    for ([_][]const u8{ "text", "search", "url", "tel", "email", "password", "number" }) |k| if (std.ascii.eqlIgnoreCase(t, k)) return true;
    return false;
}

/// `el.focus()` (HTML §6.6.6): a focusable, connected element of the
/// page's document takes the focus, with its events; the host follows.
fn focusNative(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if (p.cur != 0) {
        // A frame's own focus (its document's); the host hears it and
        // shows it when the user's focus is in that frame.
        if (!p.host.frames or p.docs.items[p.cur].owner == null or id >= p.doc.nodes.len or !p.doc.isConnected(id) or !isFocusable(p.doc, id)) return Value.undefined_;
        if (p.doc.focused == id) return Value.undefined_;
        p.frameFocusUpdate(id);
        if (p.host.focused) |f| f(p.host.ctx, p.doc.focused);
        return Value.undefined_;
    }
    if (!p.inMainTree(id) or !isFocusable(p.doc, id)) return Value.undefined_;
    if (p.focused == id) return Value.undefined_;
    p.focusUpdate(id);
    if (p.host.focused) |f| f(p.host.ctx, p.focused);
    return Value.undefined_;
}

/// `el.blur()`: the focused element lets the focus go to the viewport.
fn blurNative(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if (p.cur != 0) {
        if (!p.host.frames or p.docs.items[p.cur].owner == null or p.doc.focused != id) return Value.undefined_;
        p.frameFocusUpdate(null);
        if (p.host.focused) |f| f(p.host.ctx, null);
        return Value.undefined_;
    }
    if (p.focused != id) return Value.undefined_;
    p.focusUpdate(null);
    if (p.host.focused) |f| f(p.host.ctx, p.focused);
    return Value.undefined_;
}

fn hasFocus(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    _ = try thisNode(vm, this);
    return Value.true_;
}

/// `document.elementFromPoint(x, y)` (CSSOM View §5.1): the element whose
/// box is topmost at the viewport point (CSS pixels), by the host's hit
/// test of this document's own layout — in a frame, the frame's (an
/// element of a frame inside it is not this document's: that frame's
/// element answers). Null outside the viewport, for a document not laid
/// out, or with no host to ask.
fn elementFromPoint(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    const x = vm.toNumber(arg(args, 0)) catch return Value.null_;
    const y = vm.toNumber(arg(args, 1)) catch return Value.null_;
    const vp = p.viewportOf(p.cur);
    if (std.math.isNan(x) or std.math.isNan(y) or x < 0 or y < 0 or x >= vp[0] or y >= vp[1]) return Value.null_;
    if (p.cur != 0 and (!p.host.frames or p.docs.items[p.cur].owner == null)) return Value.null_;
    const f = p.host.hit orelse return Value.null_;
    var id = f(p.host.ctx, x, y) orelse return Value.null_;
    while (id < p.doc.nodes.len and p.doc.get(id).kind != .element) id = p.doc.get(id).parent orelse return Value.null_;
    if (id >= p.doc.nodes.len) return Value.null_;
    return p.wrapValue(id);
}

fn getElementById(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const root = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const want = try strArg(vm, arg(args, 0), sc.a());
    var w = p.doc.walk(root);
    while (w.next()) |id| {
        if (p.doc.get(id).kind != .element) continue;
        if (p.doc.getAttr(id, "id")) |v| if (std.mem.eql(u8, v, want)) return p.wrapValue(id);
    }
    return Value.null_;
}

fn createElement(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    const name = try docStr(vm, arg(args, 0));
    try checkName(vm, name, false);
    if (p.isHtmlDoc()) for (name) |*c| {
        c.* = std.ascii.toLower(c.*);
    };
    // A defined autonomous custom element is constructed now (HTML's
    // "create an element" with the synchronous flag).
    if (p.cur == 0 and p.isHtmlDoc()) if (ceLookup(p, name, null)) |di| {
        if (std.mem.eql(u8, p.ce_defs.items[di].name, name)) return ceCreate(p, di, name);
    };
    const id = try p.doc.createElement(.html, name);
    p.doc.node(id).flags.owns_strings = true; // the name is this node's copy
    return p.wrapValue(id);
}

fn createElementNS(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const nsv = arg(args, 0);
    const ns_text = if (nsv.isNullish()) "" else try strArg(vm, nsv, sc.a());
    const name = try docStr(vm, arg(args, 1));
    try checkName(vm, name, true);
    // The standard's namespace rules: a prefix needs a namespace, `xml:`
    // its own, `xmlns` (as name or prefix) the xmlns namespace and the
    // xmlns namespace nothing else.
    const eq = std.mem.eql;
    const prefix: ?[]const u8 = if (std.mem.indexOfScalar(u8, name, ':')) |c| name[0..c] else null;
    const xmlns_ns = "http://www.w3.org/2000/xmlns/";
    if (prefix != null and ns_text.len == 0) return throwDom(vm, .NamespaceError, "a prefix needs a namespace");
    if (prefix != null and eq(u8, prefix.?, "xml") and !eq(u8, ns_text, "http://www.w3.org/XML/1998/namespace")) return throwDom(vm, .NamespaceError, "the xml prefix has its own namespace");
    const is_xmlns = eq(u8, name, "xmlns") or (prefix != null and eq(u8, prefix.?, "xmlns"));
    if (is_xmlns != eq(u8, ns_text, xmlns_ns)) return throwDom(vm, .NamespaceError, "xmlns and its namespace go together");
    const ns: dom.Namespace = if (eq(u8, ns_text, "http://www.w3.org/2000/svg")) .svg else if (eq(u8, ns_text, "http://www.w3.org/1998/Math/MathML")) .mathml else if (eq(u8, ns_text, "http://www.w3.org/1999/xhtml")) .html else .other;
    // The qualified name stays as given (`prefix:local` is the tagName).
    const id = try p.doc.createElement(ns, name);
    if (ns == .other and ns_text.len > 0) p.doc.node(id).ns_uri = try p.doc.a.dupe(u8, ns_text);
    p.doc.node(id).flags.owns_strings = true; // the name and the URI are this node's copies
    return p.wrapValue(id);
}

fn createTextNode(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    const text = try docStr(vm, arg(args, 0));
    defer p.doc.a.free(text);
    return p.wrapValue(try p.doc.createText(text));
}

fn createComment(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    const text = try docStr(vm, arg(args, 0));
    defer p.doc.a.free(text);
    return p.wrapValue(try p.doc.createComment(text));
}

fn createDocumentFragment(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    return p.wrapValue(try p.doc.createFragment());
}

fn createEvent(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const kind = try strArg(vm, arg(args, 0), sc.a());
    const eq = std.ascii.eqlIgnoreCase;
    const iface: usize = if (eq(kind, "CustomEvent")) I.custom_event else if (eq(kind, "MouseEvent") or eq(kind, "MouseEvents")) I.mouse_event else if (eq(kind, "UIEvent") or eq(kind, "UIEvents")) ifaceIndex("UIEvent") else if (eq(kind, "KeyboardEvent") or eq(kind, "KeyEvents")) ifaceIndex("KeyboardEvent") else if (eq(kind, "Event") or eq(kind, "Events") or eq(kind, "HTMLEvents") or eq(kind, "MutationEvents") or eq(kind, "SVGEvents")) I.event else return throwDom(vm, .NotSupportedError, "not an event interface");
    const ev = try p.newEvent(iface, "", false, false, false);
    _ = try vm.defineNative(ev, "initEvent", 1, initEvent);
    _ = try vm.defineNative(ev, "initUIEvent", 1, initUIEvent);
    _ = try vm.defineNative(ev, "initCustomEvent", 1, initCustomEvent);
    _ = try vm.defineNative(ev, "initMouseEvent", 1, initUIEvent);
    _ = try vm.defineNative(ev, "initKeyboardEvent", 1, initUIEvent);
    return ev.asValue();
}

fn initUIEvent(vm: *Vm, this: Value, args: []const Value, nt: Value) Error!Value {
    const p = pageOf(vm);
    const ev = try thisEvent(vm, this);
    _ = try initEvent(vm, this, args, nt);
    try p.setEventProp(ev, "view", if (arg(args, 3).isNullish()) Value.null_ else arg(args, 3));
    try p.setEventProp(ev, "detail", if (arg(args, 4).isUndefined()) Value.fromInt(0) else arg(args, 4));
    return Value.undefined_;
}

fn initCustomEvent(vm: *Vm, this: Value, args: []const Value, nt: Value) Error!Value {
    const p = pageOf(vm);
    const ev = try thisEvent(vm, this);
    _ = try initEvent(vm, this, args, nt);
    try p.setEventProp(ev, "detail", if (arg(args, 3).isUndefined()) Value.null_ else arg(args, 3));
    return Value.undefined_;
}

fn initEvent(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const ev = try thisEvent(vm, this);
    // DOM §2.2 initEvent: nothing while dispatching; else the flags
    // reset (stopped, canceled, trusted), the target gone.
    if (ev.internal(Slot).flags & ev_dispatching != 0) return Value.undefined_;
    try p.setEventProp(ev, "type", try vm.toStringValue(arg(args, 0)));
    try p.setEventProp(ev, "target", Value.null_);
    const s = ev.internal(Slot);
    s.flags &= ~(ev_bubbles | ev_cancelable | ev_stop | ev_stop_immediate | ev_canceled | ev_trusted);
    if (vm.toBoolean(arg(args, 1))) s.flags |= ev_bubbles;
    if (vm.toBoolean(arg(args, 2))) s.flags |= ev_cancelable;
    return Value.undefined_;
}

// ----------------------------------------------------- parent queries

fn querySelector(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const root = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const text = try strArg(vm, arg(args, 0), sc.a());
    const sel = selectors.Selector.parse(sc.a(), text) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return throwDom(vm, .SyntaxError, "not a valid selector"),
    };
    selectors.scope_element = scopeOf(p, root);
    defer selectors.scope_element = null;
    return p.wrapValue(sel.queryFirst(p.doc, root));
}

/// The scoping root `:scope` matches for a query on `root`: the element
/// itself; for a document or fragment none, so `:scope` is `:root`.
fn scopeOf(p: *Page, root: NodeId) ?NodeId {
    return if (p.doc.get(root).kind == .element) root else null;
}

fn querySelectorAll(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const root = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const text = try strArg(vm, arg(args, 0), sc.a());
    const sel = selectors.Selector.parse(sc.a(), text) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return throwDom(vm, .SyntaxError, "not a valid selector"),
    };
    selectors.scope_element = scopeOf(p, root);
    defer selectors.scope_element = null;
    var ids: std.ArrayList(NodeId) = .empty;
    sel.queryAll(p.doc, root, sc.a(), &ids) catch return error.OutOfMemory;
    return nodeList(vm, ids.items);
}

fn getElementsByTagName(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const root = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const want = try attrKey(vm, arg(args, 0), sc.a());
    const all = std.mem.eql(u8, want, "*");
    var ids: std.ArrayList(NodeId) = .empty;
    var w = p.doc.walk(root);
    while (w.next()) |id| {
        const n = p.doc.get(id);
        if (n.kind != .element) continue;
        if (all or std.ascii.eqlIgnoreCase(n.name, want)) try ids.append(sc.a(), id);
    }
    return nodeList(vm, ids.items);
}

fn hasClass(classes: []const u8, want: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, classes, " \t\r\n\x0c");
    while (it.next()) |c| if (std.mem.eql(u8, c, want)) return true;
    return false;
}

fn getElementsByClassName(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const root = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const want = try strArg(vm, arg(args, 0), sc.a());
    var ids: std.ArrayList(NodeId) = .empty;
    var w = p.doc.walk(root);
    while (w.next()) |id| {
        if (p.doc.get(id).kind != .element) continue;
        const cls = p.doc.getAttr(id, "class") orelse continue;
        // Every wanted class must be present.
        var all = true;
        var wit = std.mem.tokenizeAny(u8, want, " \t\r\n\x0c");
        var any = false;
        while (wit.next()) |wc| {
            any = true;
            if (!hasClass(cls, wc)) all = false;
        }
        if (any and all) try ids.append(sc.a(), id);
    }
    return nodeList(vm, ids.items);
}

fn getChildren(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var ids: std.ArrayList(NodeId) = .empty;
    try elementChildren(p, id, sc.a(), &ids);
    return nodeList(vm, ids.items);
}

fn getFirstElementChild(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    var c = p.doc.get(id).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.get(cid).kind == .element) return p.wrapValue(cid);
    return Value.null_;
}

fn getLastElementChild(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    var c = p.doc.get(id).last_child;
    while (c) |cid| : (c = p.doc.get(cid).prev) if (p.doc.get(cid).kind == .element) return p.wrapValue(cid);
    return Value.null_;
}

fn getChildElementCount(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    var n: i32 = 0;
    var c = p.doc.get(id).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.get(cid).kind == .element) {
        n += 1;
    };
    return Value.fromInt(n);
}

fn appendNodes(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const parent = try thisNode(vm, this);
    const node = try nodesIntoNode(vm, args);
    try insertNode(p, parent, node, null);
    return Value.undefined_;
}

fn prependNodes(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const parent = try thisNode(vm, this);
    const node = try nodesIntoNode(vm, args);
    try insertNode(p, parent, node, p.doc.get(parent).first_child);
    return Value.undefined_;
}

fn replaceChildren(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const parent = try thisNode(vm, this);
    // The new nodes first (a string becomes a text node), then the old go.
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var ids: std.ArrayList(NodeId) = .empty;
    for (args) |a| try ids.append(sc.a(), try nodeOrText(vm, a));
    while (p.doc.get(parent).first_child) |c| p.detachNode(c);
    for (ids.items) |id| try insertNode(p, parent, id, null);
    p.touchAt(.inserted, parent, "");
    return Value.undefined_;
}

// -------------------------------------------------------- ChildNode

fn removeSelf(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    p.detachNode(id);
    return Value.undefined_;
}

/// Whether `id` is one of the node arguments (DOM §4.2.6's "not in
/// nodes"), by its wrapper in the current document.
fn inNodeArgs(p: *Page, args: []const Value, id: NodeId) bool {
    for (args) |v| {
        if (!v.isObject()) continue;
        const o = Vm.asObject(v);
        if (o.class != .dom) continue;
        const s = o.internal(Slot);
        if (s.kind == slot_node and s.doc == p.cur and s.id == id) return true;
    }
    return false;
}

/// DOM §4.2.6 "convert nodes into a node": the one node (a string as a
/// text node), or a fragment holding them all in order — so a node
/// that is both an argument and the reference cannot be inserted
/// before itself.
fn nodesIntoNode(vm: *Vm, args: []const Value) Error!NodeId {
    const p = pageOf(vm);
    if (args.len == 1) return nodeOrText(vm, args[0]);
    const doc_at = p.cur;
    const frag = try p.doc.createFragment();
    for (args) |a| {
        const n = try nodeOrText(vm, a);
        p.switchTo(doc_at);
        try insertNode(p, frag, n, null);
    }
    return frag;
}

fn insertBeforeSelf(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    const parent = p.doc.get(id).parent orelse return Value.undefined_;
    var prev = p.doc.get(id).prev;
    while (prev) |v| : (prev = p.doc.get(v).prev) if (!inNodeArgs(p, args, v)) break;
    const node = try nodesIntoNode(vm, args);
    const before = if (prev) |v| p.doc.get(v).next else p.doc.get(parent).first_child;
    try insertNode(p, parent, node, before);
    return Value.undefined_;
}

fn insertAfterSelf(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    const parent = p.doc.get(id).parent orelse return Value.undefined_;
    var next = p.doc.get(id).next;
    while (next) |v| : (next = p.doc.get(v).next) if (!inNodeArgs(p, args, v)) break;
    const node = try nodesIntoNode(vm, args);
    try insertNode(p, parent, node, next);
    return Value.undefined_;
}

fn replaceWith(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    const parent = p.doc.get(id).parent orelse return Value.undefined_;
    var next = p.doc.get(id).next;
    while (next) |v| : (next = p.doc.get(v).next) if (!inNodeArgs(p, args, v)) break;
    const node = try nodesIntoNode(vm, args);
    // Still a child (no argument took it away): it is replaced in place.
    if (node == id) return Value.undefined_;
    if (p.doc.get(id).parent == parent) {
        try insertNode(p, parent, node, id);
        p.detachNode(id);
    } else try insertNode(p, parent, node, next);
    p.touchAt(.inserted, parent, "");
    return Value.undefined_;
}

// ------------------------------------------------------------- Element

fn getTagName(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return getNodeName(vm, this, &.{}, Value.undefined_);
}

fn getLocalName(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisElement(vm, this);
    const n = pageOf(vm).doc.get(id);
    // An element made in another namespace keeps `prefix:local` as its
    // name; the parser's elements have no prefix.
    if (n.namespace == .other) if (std.mem.indexOfScalar(u8, n.name, ':')) |c| return jsStr(vm, n.name[c + 1 ..]);
    return jsStr(vm, n.name);
}

fn getPrefix(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisElement(vm, this);
    const n = pageOf(vm).doc.get(id);
    if (n.namespace == .other) if (std.mem.indexOfScalar(u8, n.name, ':')) |c| return jsStr(vm, n.name[0..c]);
    return Value.null_;
}

fn getNamespaceURI(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisElement(vm, this);
    const n = pageOf(vm).doc.get(id);
    return jsStr(vm, switch (n.namespace) {
        .html => "http://www.w3.org/1999/xhtml",
        .svg => "http://www.w3.org/2000/svg",
        .mathml => "http://www.w3.org/1998/Math/MathML",
        // No URI: an element in no namespace (createElementNS(null, …)).
        .other => n.ns_uri orelse return Value.null_,
    });
}

/// A reflected attribute: the getter gives "" when absent.
fn attrGetter(vm: *Vm, this: Value, name: []const u8) Error!Value {
    const id = try thisElement(vm, this);
    return jsStr(vm, pageOf(vm).doc.getAttr(id, name) orelse "");
}

fn attrSetter(vm: *Vm, this: Value, name: []const u8, v: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    try p.setAttr(id, name, try docStr(vm, v));
    return Value.undefined_;
}

fn boolAttrGetter(vm: *Vm, this: Value, name: []const u8) Error!Value {
    const id = try thisElement(vm, this);
    return Value.fromBool(pageOf(vm).doc.hasAttr(id, name));
}

fn boolAttrSetter(vm: *Vm, this: Value, name: []const u8, v: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if (vm.toBoolean(v)) try p.setAttr(id, name, "") else p.removeAttr(id, name);
    return Value.undefined_;
}

fn getId(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "id");
}
fn setId(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "id", arg(args, 0));
}
fn getClassName(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "class");
}
fn setClassName(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "class", arg(args, 0));
}
fn getTitleAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "title");
}
fn setTitleAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "title", arg(args, 0));
}
fn getLang(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "lang");
}
fn setLang(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "lang", arg(args, 0));
}
fn getDir(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "dir");
}
fn setDir(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "dir", arg(args, 0));
}
fn getHidden(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return boolAttrGetter(vm, this, "hidden");
}
fn setHidden(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return boolAttrSetter(vm, this, "hidden", arg(args, 0));
}
fn getHrefAttrResolved(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return urlAttrGetter(vm, this, "href");
}
fn setHrefAttrRaw(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "href", arg(args, 0));
}
fn getRelAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "rel");
}
fn setRelAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "rel", arg(args, 0));
}
fn getAsAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "as");
}
fn setAsAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "as", arg(args, 0));
}
fn getTypeAttrRaw(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "type");
}
fn getAsyncAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return boolAttrGetter(vm, this, "async");
}
fn setAsyncAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return boolAttrSetter(vm, this, "async", arg(args, 0));
}
fn getDeferAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return boolAttrGetter(vm, this, "defer");
}
fn setDeferAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return boolAttrSetter(vm, this, "defer", arg(args, 0));
}
fn getNoModuleAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return boolAttrGetter(vm, this, "nomodule");
}
fn setNoModuleAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return boolAttrSetter(vm, this, "nomodule", arg(args, 0));
}
fn getCrossOriginAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisElement(vm, this);
    const v = pageOf(vm).doc.getAttr(id, "crossorigin") orelse return Value.null_;
    return jsStr(vm, v);
}
fn setCrossOriginAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "crossorigin", arg(args, 0));
}
fn getIntegrityAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "integrity");
}
fn setIntegrityAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "integrity", arg(args, 0));
}
/// A template's contents: the fragment the parser filled (made on
/// first touch for a template a script created).
fn templateContent(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if (p.doc.get(id).template_contents == null) p.doc.node(id).template_contents = try p.doc.createFragment();
    return p.wrapValue(p.doc.get(id).template_contents.?);
}
fn getMediaAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "media");
}
fn setMediaAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "media", arg(args, 0));
}
fn getHttpEquiv(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "http-equiv");
}
fn setHttpEquiv(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "http-equiv", arg(args, 0));
}
fn getContentAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "content");
}
fn setContentAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "content", arg(args, 0));
}
fn getAltAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "alt");
}
fn setAltAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "alt", arg(args, 0));
}

/// A URL attribute resolved against the document, as the IDL wants.
fn urlAttrGetter(vm: *Vm, this: Value, name: []const u8) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const raw = p.doc.getAttr(id, name) orelse return jsStr(vm, "");
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const base = url.parse(sc.a(), p.nodeBase(), null) catch null;
    const u = url.parse(sc.a(), raw, if (base) |*b| b else null) catch return jsStr(vm, raw);
    return jsStr(vm, try u.href(sc.a()));
}
fn getDataAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return urlAttrGetter(vm, this, "data");
}
fn setDataAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "data", arg(args, 0));
}
fn getSrcAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return urlAttrGetter(vm, this, "src");
}
fn setSrcAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const r = try attrSetter(vm, this, "src", arg(args, 0));
    // A connected script given a `src` is prepared (§4.12.1.1); a
    // picture or a frame loads.
    if (p.doc.isHtml(id, "script")) {
        p.prepareScript(id);
    } else if (p.doc.get(id).parent != null) p.pending_loads.append(p.a, .{ .doc = p.cur, .id = id }) catch {};
    return r;
}
fn getHtmlFor(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "for");
}
fn setHtmlFor(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "for", arg(args, 0));
}
fn getTabIndex(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisElement(vm, this);
    const t = pageOf(vm).doc.getAttr(id, "tabindex") orelse return Value.fromInt(-1);
    return Value.fromInt(std.fmt.parseInt(i32, std.mem.trim(u8, t, " "), 10) catch -1);
}
fn setTabIndex(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "tabindex", try vm.toStringValue(arg(args, 0)));
}
fn getValueAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    // A textarea's value is its raw value, else its text; a select's is
    // its selected option's; an input's by its type's value mode.
    if (p.doc.isHtml(id, "textarea")) {
        if (p.doc.values.get(id)) |v| return jsStr(vm, v);
        return getTextContent(vm, this, &.{}, Value.undefined_);
    }
    if (p.doc.isHtml(id, "input")) switch (valueMode(p.doc, id)) {
        .value => return jsStr(vm, p.doc.controlValue(id) orelse ""),
        .default_on => return jsStr(vm, p.doc.getAttr(id, "value") orelse "on"),
        .default => {},
    };
    if (p.doc.isHtml(id, "select")) {
        var first: ?NodeId = null;
        var w = p.doc.walk(id);
        while (w.next()) |c| if (p.doc.isHtml(c, "option")) {
            if (first == null) first = c;
            if (p.doc.hasAttr(c, "selected")) return optionValue(vm, c);
        };
        return if (first) |f| optionValue(vm, f) else jsStr(vm, "");
    }
    return attrGetter(vm, this, "value");
}

fn optionValue(vm: *Vm, id: NodeId) Error!Value {
    const p = pageOf(vm);
    if (p.doc.getAttr(id, "value")) |v| return jsStr(vm, v);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    return jsStr(vm, std.mem.trim(u8, try p.doc.textContent(id, sc.a()), " \t\r\n"));
}
fn setValueAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    // A text control's value is the document's (`controlValue`), where
    // the page's typing keeps it and paint and form submission read it
    // (a value kept apart on the wrapper was neither shown nor sent — a
    // site's entry page that fills a hidden field and submits sent it
    // empty). The `value` attribute stays the default: React rewrites
    // `defaultValue` on every render, and with one value for both that
    // undid the user's typing in an edit field.
    if (p.doc.isHtml(id, "textarea") or (p.doc.isHtml(id, "input") and valueMode(p.doc, id) == .value)) {
        var sc = Scratch.init(vm);
        defer sc.deinit();
        const v = try strArg(vm, arg(args, 0), sc.a());
        try p.doc.setControlValue(id, v);
        p.touchAt(.value, id, "");
        return Value.undefined_;
    }
    return attrSetter(vm, this, "value", arg(args, 0));
}

/// HTML §4.10.5's value modes: a text-like input's value is its own
/// ("value"); a button's or a hidden input's is the attribute
/// ("default"); a checkbox's or radio's the attribute, else "on".
const ValueMode = enum { value, default, default_on };

fn valueMode(d: *const dom.Document, id: NodeId) ValueMode {
    const t = d.getAttr(id, "type") orelse return .value;
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(t, "checkbox") or eq(t, "radio")) return .default_on;
    for ([_][]const u8{ "hidden", "submit", "image", "reset", "button" }) |k| if (eq(t, k)) return .default;
    return .value;
}

/// The `value` attribute itself (`defaultValue`).
fn getValueAttrRaw(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "value");
}
fn setValueAttrRaw(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "value", arg(args, 0));
}
fn getMaxLength(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisElement(vm, this);
    const t = pageOf(vm).doc.getAttr(id, "maxlength") orelse return Value.fromInt(-1);
    return Value.fromInt(std.fmt.parseInt(i32, std.mem.trim(u8, t, " "), 10) catch -1);
}
fn setMaxLength(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "maxlength", try vm.toStringValue(arg(args, 0)));
}
// The text control selection API (HTML §4.10.5.2.10): a text control's
// selection is kept on its wrapper as [start, end, direction] in UTF-16
// units of its value, clamped to it; with none set, the caret is at the
// end. The page host's own caret does not follow it yet.

/// The control's value length in UTF-16 code units, or null when the
/// selection API does not apply to it.
fn selectionLength(p: *Page, id: NodeId) Error!?u32 {
    if (!isTextControl(p.doc, id)) return null;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(p.a);
    try p.fieldText(id, &text);
    var n: u32 = 0;
    var it = std.unicode.Utf8View.initUnchecked(text.items).iterator();
    while (it.nextCodepoint()) |cp| n += if (cp >= 0x10000) 2 else 1;
    return n;
}

const Selection = struct { start: u32, end: u32, dir: u8 };

fn selectionOf(vm: *Vm, this: Value) Error!?Selection {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const len = (try selectionLength(p, id)) orelse return null;
    var s: Selection = .{ .start = len, .end = len, .dir = 0 };
    if (try vm.objects.getOwn(Vm.asObject(this), .{ .symbol = p.sym_selection })) |own| if (own.val.isObject()) {
        const o = Vm.asObject(own.val);
        s.start = @intFromFloat(try vm.toNumber(try vm.get(o, .{ .index = 0 }, own.val)));
        s.end = @intFromFloat(try vm.toNumber(try vm.get(o, .{ .index = 1 }, own.val)));
        s.dir = @intFromFloat(try vm.toNumber(try vm.get(o, .{ .index = 2 }, own.val)));
    };
    s.end = @min(s.end, len);
    s.start = @min(s.start, s.end);
    return s;
}

fn storeSelection(vm: *Vm, this: Value, start_in: f64, end_in: f64, dir: u8) Error!void {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const len = (try selectionLength(p, id)) orelse return throwDom(vm, .InvalidStateError, "the element has no text selection");
    const end: u32 = @intFromFloat(@min(@max(end_in, 0), @as(f64, @floatFromInt(len))));
    const start: u32 = @min(@as(u32, @intFromFloat(@min(@max(start_in, 0), @as(f64, @floatFromInt(len))))), end);
    const arr = try vm.newArray(0);
    _ = try vm.objects.defineOwn(arr, .{ .index = 0 }, Value.fromInt(@intCast(start)), .default);
    _ = try vm.objects.defineOwn(arr, .{ .index = 1 }, Value.fromInt(@intCast(end)), .default);
    _ = try vm.objects.defineOwn(arr, .{ .index = 2 }, Value.fromInt(dir), .default);
    _ = try vm.objects.defineOwn(Vm.asObject(this), .{ .symbol = p.sym_selection }, arr.asValue(), .hidden);
}

fn getSelectionStart(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const s = (try selectionOf(vm, this)) orelse return Value.null_;
    return Value.fromInt(@intCast(s.start));
}
fn getSelectionEnd(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const s = (try selectionOf(vm, this)) orelse return Value.null_;
    return Value.fromInt(@intCast(s.end));
}
fn getSelectionDirection(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const s = (try selectionOf(vm, this)) orelse return Value.null_;
    return jsStr(vm, switch (s.dir) {
        1 => "forward",
        2 => "backward",
        else => "none",
    });
}
fn setSelectionStart(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const s = (try selectionOf(vm, this)) orelse return throwDom(vm, .InvalidStateError, "the element has no text selection");
    const start = try vm.toIntegerOrInfinity(arg(args, 0));
    try storeSelection(vm, this, start, @max(start, @as(f64, @floatFromInt(s.end))), s.dir);
    return Value.undefined_;
}
fn setSelectionEnd(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const s = (try selectionOf(vm, this)) orelse return throwDom(vm, .InvalidStateError, "the element has no text selection");
    try storeSelection(vm, this, @floatFromInt(s.start), try vm.toIntegerOrInfinity(arg(args, 0)), s.dir);
    return Value.undefined_;
}
fn setSelectionRange(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    var dir: u8 = 0;
    if (args.len > 2 and !args[2].isUndefined()) {
        var sc = Scratch.init(vm);
        defer sc.deinit();
        const d = try strArg(vm, args[2], sc.a());
        dir = if (std.mem.eql(u8, d, "forward")) 1 else if (std.mem.eql(u8, d, "backward")) 2 else 0;
    }
    try storeSelection(vm, this, try vm.toIntegerOrInfinity(arg(args, 0)), try vm.toIntegerOrInfinity(arg(args, 1)), dir);
    return Value.undefined_;
}
/// `select()`: the whole value (a control with no text selection
/// ignores it).
fn selectText(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if ((try selectionLength(p, id)) == null) return Value.undefined_;
    try storeSelection(vm, this, 0, std.math.inf(f64), 0);
    return Value.undefined_;
}

fn trueNative(_: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    return Value.true_;
}

fn getSelectedAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return boolAttrGetter(vm, this, "selected");
}
fn setSelectedAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    // One option selected per select: the others let go.
    if (vm.toBoolean(arg(args, 0))) if (p.doc.get(id).parent) |par| {
        var sel: ?NodeId = par;
        while (sel) |s| : (sel = p.doc.get(s).parent) if (p.doc.isHtml(s, "select")) break;
        if (sel) |s| {
            var w = p.doc.walk(s);
            while (w.next()) |o| if (o != id and p.doc.isHtml(o, "option")) p.removeAttr(o, "selected");
        }
    };
    return boolAttrSetter(vm, this, "selected", arg(args, 0));
}
fn optionValueAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisElement(vm, this);
    return optionValue(vm, id);
}
fn optionIndex(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sel: ?NodeId = p.doc.get(id).parent;
    while (sel) |s| : (sel = p.doc.get(s).parent) if (p.doc.isHtml(s, "select")) break;
    const s = sel orelse return Value.fromInt(0);
    var i: i32 = 0;
    var w = p.doc.walk(s);
    while (w.next()) |o| if (p.doc.isHtml(o, "option")) {
        if (o == id) return Value.fromInt(i);
        i += 1;
    };
    return Value.fromInt(0);
}
fn setSelectedIndex(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const want = try vm.toIntegerOrInfinity(arg(args, 0));
    var i: f64 = 0;
    var w = p.doc.walk(id);
    while (w.next()) |o| if (p.doc.isHtml(o, "option")) {
        if (i == want) try p.setAttr(o, "selected", "") else p.removeAttr(o, "selected");
        i += 1;
    };
    return Value.undefined_;
}
/// `select.add(option, before)`: before an option, an index, or at the end.
fn selectAdd(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const opt = p.adoptArg(arg(args, 0)) orelse return vm.throwTypeError("add needs an option");
    const before_v = arg(args, 1);
    var before: ?NodeId = null;
    if (before_v.isNumber()) {
        const n = before_v.asNumber();
        var i: f64 = 0;
        var w = p.doc.walk(id);
        while (w.next()) |o| if (p.doc.isHtml(o, "option")) {
            if (i == n) before = o;
            i += 1;
        };
    } else if (!before_v.isNullish()) before = p.nodeOfValue(before_v);
    const parent = if (before) |b| (p.doc.get(b).parent orelse id) else id;
    try insertNode(p, parent, opt, before);
    return Value.undefined_;
}
fn selectRemove(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if (arg(args, 0).isUndefined()) {
        p.detachNode(id);
        return Value.undefined_;
    }
    const n = try vm.toIntegerOrInfinity(arg(args, 0));
    var i: f64 = 0;
    var w = p.doc.walk(id);
    while (w.next()) |o| if (p.doc.isHtml(o, "option")) {
        if (i == n) {
            p.detachNode(o);
            break;
        }
        i += 1;
    };
    return Value.undefined_;
}
/// `checked` is the control's state (what the user or a script set),
/// `defaultChecked` the attribute; `:checked` and the form's submission
/// follow the state.
fn getChecked(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisElement(vm, this);
    return Value.fromBool(pageOf(vm).doc.isChecked(id));
}
fn getDefaultChecked(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return boolAttrGetter(vm, this, "checked");
}
fn setDefaultChecked(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return boolAttrSetter(vm, this, "checked", arg(args, 0));
}
fn setChecked(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    // A radio checked unchecks the rest of its group (same name, same
    // form, or the same document without one).
    if (vm.toBoolean(arg(args, 0))) if (p.doc.getAttr(id, "type")) |t| if (std.ascii.eqlIgnoreCase(t, "radio")) if (p.doc.getAttr(id, "name")) |name| {
        var scope: NodeId = dom.document_id;
        var up = p.doc.get(id).parent;
        while (up) |u| : (up = p.doc.get(u).parent) if (p.doc.isHtml(u, "form")) {
            scope = u;
            break;
        };
        var w = p.doc.walk(scope);
        while (w.next()) |o| if (o != id and p.doc.isHtml(o, "input")) {
            const ot = p.doc.getAttr(o, "type") orelse continue;
            if (!std.ascii.eqlIgnoreCase(ot, "radio")) continue;
            if (std.mem.eql(u8, p.doc.getAttr(o, "name") orelse "", name)) p.doc.setChecked(o, false);
        };
    };
    p.doc.setChecked(id, vm.toBoolean(arg(args, 0)));
    p.touchAt(.checked, id, "");
    return Value.undefined_;
}
fn getDisabled(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return boolAttrGetter(vm, this, "disabled");
}
fn setDisabled(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return boolAttrSetter(vm, this, "disabled", arg(args, 0));
}
fn getTypeAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisElement(vm, this);
    const p = pageOf(vm);
    const t = p.doc.getAttr(id, "type") orelse (if (p.doc.isHtml(id, "button")) "submit" else if (p.doc.isHtml(id, "input")) "text" else "");
    var sc = Scratch.init(vm);
    defer sc.deinit();
    return jsStr(vm, try std.ascii.allocLowerString(sc.a(), t));
}
fn setTypeAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "type", arg(args, 0));
}
fn getNameAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "name");
}
fn setNameAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "name", arg(args, 0));
}
fn getPlaceholder(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "placeholder");
}
fn setPlaceholder(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "placeholder", arg(args, 0));
}
fn getHref(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const raw = p.doc.getAttr(id, "href") orelse return jsStr(vm, "");
    // Resolved against the document, as the IDL attribute is.
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const base = url.parse(sc.a(), p.nodeBase(), null) catch null;
    const u = url.parse(sc.a(), raw, if (base) |*b| b else null) catch return jsStr(vm, raw);
    return jsStr(vm, try u.href(sc.a()));
}
fn setHref(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "href", arg(args, 0));
}

/// `__popoverOpen(state?)`: whether the popover is showing, after
/// setting it when a boolean is given (the prelude's showPopover,
/// hidePopover and togglePopover are HTML §6.12's steps around it).
fn popoverOpen(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const was = p.doc.get(id).flags.popover_open;
    const a0 = arg(args, 0);
    if (a0.isBool()) {
        const now = vm.toBoolean(a0);
        if (now != was) {
            p.doc.node(id).flags.popover_open = now;
            p.touchAt(.checked, id, "");
        }
    }
    return Value.fromBool(was);
}

fn getAttribute(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name = try elemAttrKey(vm, id, arg(args, 0), sc.a());
    const v = p.doc.getAttr(id, name) orelse return Value.null_;
    return jsStr(vm, v);
}

fn setAttribute(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const name = try elemAttrKey(vm, id, arg(args, 0), p.doc.a);
    if (!validAttrName(name)) {
        p.doc.a.free(name);
        return throwDom(vm, .InvalidCharacterError, "not a valid attribute name");
    }
    const value = try docStr(vm, arg(args, 1));
    try p.setAttr(id, name, value);
    dropUnkeptName(p, id, name);
    return Value.undefined_;
}

/// DOM's "valid attribute local name" (whatwg/dom#1079, the relaxed
/// rule the big engines ship): not empty, and no ASCII white space, NUL,
/// `/`, `=` or `>` — a framework's `@click` or `:class` is a name.
fn validAttrName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| switch (c) {
        0, '\t', '\n', 0x0c, '\r', ' ', '/', '=', '>' => return false,
        else => {},
    };
    return true;
}

/// The namespace argument of a `*AttributeNS` method: null for no
/// namespace (null or ""), else the prefix the parser keeps for the
/// foreign attributes' namespaces (xlink, xml, xmlns) — the only
/// namespaced attributes a node holds; any other namespace is one this
/// engine does not store, which `setAttributeNS` refuses outright.
const AttrNs = union(enum) { none, prefix: []const u8, unsupported };

fn attrNamespace(vm: *Vm, v: Value, a: std.mem.Allocator) Error!AttrNs {
    if (v.isNullish()) return .none;
    const ns = try strArg(vm, v, a);
    if (ns.len == 0) return .none;
    if (std.mem.eql(u8, ns, "http://www.w3.org/1999/xlink")) return .{ .prefix = "xlink" };
    if (std.mem.eql(u8, ns, "http://www.w3.org/XML/1998/namespace")) return .{ .prefix = "xml" };
    if (std.mem.eql(u8, ns, "http://www.w3.org/2000/xmlns/")) return .{ .prefix = "xmlns" };
    return .unsupported;
}

/// The attribute in namespace `ns` with local name `local`.
fn findAttrNs(p: *Page, id: NodeId, ns: AttrNs, local: []const u8) ?usize {
    for (p.doc.get(id).attrs.items, 0..) |at, i| {
        if (!std.mem.eql(u8, at.name, local)) continue;
        switch (ns) {
            .none => if (at.prefix == null) return i,
            .prefix => |want| if (at.prefix) |have| if (std.mem.eql(u8, have, want)) return i,
            .unsupported => {},
        }
    }
    return null;
}

fn getAttributeNS(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const ns = try attrNamespace(vm, arg(args, 0), sc.a());
    const local = try strArg(vm, arg(args, 1), sc.a());
    const i = findAttrNs(p, id, ns, local) orelse return Value.null_;
    return jsStr(vm, p.doc.get(id).attrs.items[i].value);
}

fn hasAttributeNS(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const ns = try attrNamespace(vm, arg(args, 0), sc.a());
    const local = try strArg(vm, arg(args, 1), sc.a());
    return Value.fromBool(findAttrNs(p, id, ns, local) != null);
}

fn removeAttributeNS(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const ns = try attrNamespace(vm, arg(args, 0), sc.a());
    const local = try strArg(vm, arg(args, 1), sc.a());
    // Without a namespace it is the attribute of that exact name.
    if (ns == .none) if (findAttrNs(p, id, ns, local) != null) p.removeAttr(id, local);
    return Value.undefined_;
}

/// `setAttributeNS(null, name, value)`: the attribute of that exact name
/// (no lowercasing, no prefix). A namespace is refused with
/// NotSupportedError: nodes here keep no namespace of their own for an
/// attribute a script makes.
fn setAttributeNS(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const ns = try attrNamespace(vm, arg(args, 0), sc.a());
    if (ns != .none) return throwDom(vm, .NotSupportedError, "setAttributeNS: attributes in a namespace are not supported");
    const checked = try strArg(vm, arg(args, 1), sc.a());
    try checkName(vm, checked, true);
    if (std.mem.indexOfScalar(u8, checked, ':') != null) return throwDom(vm, .NamespaceError, "a prefix needs a namespace");
    const value = try docStr(vm, arg(args, 2));
    const name = try p.doc.a.dupe(u8, checked);
    try p.setAttr(id, name, value);
    dropUnkeptName(p, id, name);
    return Value.undefined_;
}

/// A name made for `setAttr` in the document's allocator goes back when
/// the node did not keep that very string (it had the attribute already,
/// or it owns its strings and took a copy).
fn dropUnkeptName(p: *Page, id: NodeId, name: []u8) void {
    for (p.doc.get(id).attrs.items) |at| if (at.name.ptr == name.ptr) return;
    p.doc.a.free(name);
}

fn removeAttribute(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name = try elemAttrKey(vm, id, arg(args, 0), sc.a());
    p.removeAttr(id, name);
    return Value.undefined_;
}

fn hasAttribute(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name = try elemAttrKey(vm, id, arg(args, 0), sc.a());
    return Value.fromBool(p.doc.hasAttr(id, name));
}

fn hasAttributes(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisElement(vm, this);
    return Value.fromBool(pageOf(vm).doc.get(id).attrs.items.len > 0);
}

fn toggleAttribute(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const name = try elemAttrKey(vm, id, arg(args, 0), p.doc.a);
    if (!validAttrName(name)) {
        p.doc.a.free(name);
        return throwDom(vm, .InvalidCharacterError, "not a valid attribute name");
    }
    const has = p.doc.hasAttr(id, name);
    const force = arg(args, 1);
    const want = if (force.isUndefined()) !has else vm.toBoolean(force);
    if (want and !has) try p.setAttr(id, name, "");
    if (!want and has) p.removeAttr(id, name);
    dropUnkeptName(p, id, name);
    return Value.fromBool(want);
}

fn getAttributeNames(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const arr = try vm.newArray(0);
    const mark = vm.heap.tempMark();
    defer vm.heap.tempRelease(mark);
    vm.heap.tempPush(arr.cell());
    for (p.doc.get(id).attrs.items) |at| try vm.arrayPush(arr, try jsStr(vm, at.name));
    return arr.asValue();
}

fn matchesSelector(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const text = try strArg(vm, arg(args, 0), sc.a());
    const sel = selectors.Selector.parse(sc.a(), text) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return throwDom(vm, .SyntaxError, "not a valid selector"),
    };
    selectors.scope_element = id;
    defer selectors.scope_element = null;
    return Value.fromBool(sel.matches(p.doc, id));
}

fn closest(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const text = try strArg(vm, arg(args, 0), sc.a());
    const sel = selectors.Selector.parse(sc.a(), text) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return throwDom(vm, .SyntaxError, "not a valid selector"),
    };
    selectors.scope_element = id;
    defer selectors.scope_element = null;
    var cur: ?NodeId = id;
    while (cur) |c| : (cur = p.doc.get(c).parent) if (sel.matches(p.doc, c)) return p.wrapValue(c);
    return Value.null_;
}

fn getInnerHTML(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    return jsStr(vm, try serializeInner(p, id, sc.a()));
}

fn setInnerHTML(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const v = arg(args, 0);
    const markup = if (v.isNullish()) "" else try strArg(vm, v, sc.a());
    const frag = try parseInto(p, markup, id);
    // A template's markup goes to its contents (HTML §8.4's innerHTML
    // setter: "if context is a template, its template contents"): Lit
    // builds every component's template this way.
    if (p.doc.isHtml(id, "template") and p.doc.get(id).template_contents == null) p.doc.node(id).template_contents = try p.doc.createFragment();
    const target = p.doc.get(id).template_contents orelse id;
    while (p.doc.get(target).first_child) |c| p.detachNode(c);
    try insertNode(p, target, frag, null);
    return Value.undefined_;
}

fn getOuterHTML(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var out: std.ArrayList(u8) = .empty;
    try html.serializeOuter(sc.a(), p.doc, id, &out);
    return jsStr(vm, out.items);
}

fn setOuterHTML(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const parent = p.doc.get(id).parent orelse return Value.undefined_;
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const markup = try strArg(vm, arg(args, 0), sc.a());
    const frag = try parseInto(p, markup, parent);
    const next = p.doc.get(id).next;
    p.detachNode(id);
    try insertNode(p, parent, frag, next);
    return Value.undefined_;
}

fn getNextElementSibling(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var c = (try thisNodeRec(vm, this)).next;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.get(cid).kind == .element) return p.wrapValue(cid);
    return Value.null_;
}

fn getPreviousElementSibling(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var c = (try thisNodeRec(vm, this)).prev;
    while (c) |cid| : (c = p.doc.get(cid).prev) if (p.doc.get(cid).kind == .element) return p.wrapValue(cid);
    return Value.null_;
}

const Adjacent = enum { beforebegin, afterbegin, beforeend, afterend };

/// Where `insertAdjacent*`'s position puts a node (DOM §4.9 "insert
/// adjacent"); null for beforebegin/afterend on an element with no
/// parent. A position that is none of the four is a SyntaxError.
fn adjacentPlace(vm: *Vm, id: NodeId, where_v: Value) Error!?struct { parent: NodeId, before: ?NodeId } {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const where = try strArg(vm, where_v, sc.a());
    for (where) |*c| c.* = std.ascii.toLower(c.*);
    const w = std.meta.stringToEnum(Adjacent, where) orelse return throwDom(vm, .SyntaxError, "not a position");
    const n = p.doc.get(id);
    return switch (w) {
        .beforebegin => .{ .parent = n.parent orelse return null, .before = id },
        .afterbegin => .{ .parent = id, .before = n.first_child },
        .beforeend => .{ .parent = id, .before = null },
        .afterend => .{ .parent = n.parent orelse return null, .before = n.next },
    };
}

fn insertAdjacentHTML(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    // HTML §8.5.2: outside the element its parent is the context, and
    // none, or a document, is NoModificationAllowedError.
    const place = (try adjacentPlace(vm, id, arg(args, 0))) orelse return throwDom(vm, .NoModificationAllowedError, "insertAdjacentHTML: the element has no parent");
    if (p.doc.get(place.parent).kind == .document) return throwDom(vm, .NoModificationAllowedError, "insertAdjacentHTML: the parent is a document");
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const markup = try strArg(vm, arg(args, 1), sc.a());
    const frag = try parseInto(p, markup, place.parent);
    try insertNode(p, place.parent, frag, place.before);
    return Value.undefined_;
}

fn insertAdjacentElement(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const place = (try adjacentPlace(vm, id, arg(args, 0))) orelse return Value.null_;
    const el = p.adoptArg(arg(args, 1)) orelse return vm.throwTypeError("not an element");
    try insertNode(p, place.parent, el, place.before);
    return arg(args, 1);
}

fn insertAdjacentText(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const place = (try adjacentPlace(vm, id, arg(args, 0))) orelse return Value.undefined_;
    const data = try docStr(vm, arg(args, 1));
    defer p.doc.a.free(data);
    const t = try p.doc.createText(data);
    try insertNode(p, place.parent, t, place.before);
    return Value.undefined_;
}

const BoxKind = enum { checkbox, radio };

/// A checkbox or radio a click toggles (not a disabled one).
fn boxKind(d: *const dom.Document, id: NodeId) ?BoxKind {
    if (!d.isHtml(id, "input") or d.hasAttr(id, "disabled")) return null;
    const t = d.getAttr(id, "type") orelse return null;
    if (std.ascii.eqlIgnoreCase(t, "checkbox")) return .checkbox;
    if (std.ascii.eqlIgnoreCase(t, "radio")) return .radio;
    return null;
}

/// The radio of `id`'s group that is checked now (same name, same form
/// or none), else null.
fn checkedInGroup(p: *Page, id: NodeId) ?NodeId {
    const name = p.doc.getAttr(id, "name") orelse return if (p.doc.isChecked(id)) id else null;
    var scope: NodeId = p.doc.treeRoot(id);
    var up = p.doc.get(id).parent;
    while (up) |u| : (up = p.doc.get(u).parent) if (p.doc.isHtml(u, "form")) {
        scope = u;
        break;
    };
    var w = p.doc.walk(scope);
    while (w.next()) |o| if (boxKind(p.doc, o) == .radio and p.doc.isChecked(o)) {
        if (std.mem.eql(u8, p.doc.getAttr(o, "name") orelse "", name)) return o;
    };
    return null;
}

fn clickNative(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    // A box toggles, a radio checks, as for the user's click.
    if (boxKind(p.doc, id) != null) {
        _ = p.clickActivating(id, 1);
        return Value.undefined_;
    }
    if (!p.clickHere(id, 1)) return Value.undefined_;
    // The activation behaviour a script's click() has here: a submit
    // button submits its form (the `submit` event, then the host); a
    // link is the host's to follow.
    if (p.doc.isHtml(id, "input") or p.doc.isHtml(id, "button")) {
        const t = p.doc.getAttr(id, "type") orelse (if (p.doc.isHtml(id, "button")) "submit" else "text");
        if (std.ascii.eqlIgnoreCase(t, "submit")) {
            var up = p.doc.get(id).parent;
            while (up) |u| : (up = p.doc.get(u).parent) if (p.doc.isHtml(u, "form")) {
                if (p.submitHere(u)) if (p.cur == 0 or p.host.frames) if (p.host.submit) |f| f(p.host.ctx, u);
                return Value.undefined_;
            };
            return Value.undefined_;
        }
    }
    if (p.cur == 0 or p.host.frames) if (p.host.activate) |f| f(p.host.ctx, id);
    return Value.undefined_;
}

fn noopNative(_: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    return Value.undefined_;
}

// --------------------------------------------------------- DOMTokenList

fn getClassList(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const o = try vm.objects.create(p.protosOf()[I.tokens].asValue(), .dom, @sizeOf(Slot));
    o.internal(Slot).* = .{ .kind = slot_tokens, .id = id, .doc = p.cur };
    return o.asValue();
}

fn thisTokens(vm: *Vm, this: Value) Error!NodeId {
    if (this.isObject()) {
        const o = Vm.asObject(this);
        if (o.class == .dom and o.internal(Slot).kind == slot_tokens) {
            pageOf(vm).switchTo(o.internal(Slot).doc);
            return o.internal(Slot).id;
        }
    }
    return vm.throwTypeError("Illegal invocation (wrong receiver for thisTokens)");
}

fn tokensOf(p: *Page, id: NodeId, a: std.mem.Allocator) Error!std.ArrayList([]const u8) {
    var list: std.ArrayList([]const u8) = .empty;
    const cls = p.doc.getAttr(id, "class") orelse return list;
    var it = std.mem.tokenizeAny(u8, cls, " \t\r\n\x0c");
    while (it.next()) |t| {
        var dup = false;
        for (list.items) |x| if (std.mem.eql(u8, x, t)) {
            dup = true;
        };
        if (!dup) try list.append(a, t);
    }
    return list;
}

fn writeTokens(p: *Page, id: NodeId, list: []const []const u8) Error!void {
    var out: std.ArrayList(u8) = .empty;
    for (list, 0..) |t, i| {
        if (i > 0) try out.append(p.doc.a, ' ');
        try out.appendSlice(p.doc.a, t);
    }
    try p.setAttr(id, "class", out.items);
}

fn tokensLength(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisTokens(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const list = try tokensOf(p, id, sc.a());
    return Value.fromInt(@intCast(list.items.len));
}

fn tokensValue(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisTokens(vm, this);
    return jsStr(vm, p.doc.getAttr(id, "class") orelse "");
}

fn tokensSetValue(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisTokens(vm, this);
    try p.setAttr(id, "class", try docStr(vm, arg(args, 0)));
    return Value.undefined_;
}

fn tokensItem(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisTokens(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const list = try tokensOf(p, id, sc.a());
    const i = try vm.toIntegerOrInfinity(arg(args, 0));
    if (i < 0 or i >= @as(f64, @floatFromInt(list.items.len))) return Value.null_;
    return jsStr(vm, list.items[@intFromFloat(i)]);
}

fn tokensContains(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisTokens(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const want = try strArg(vm, arg(args, 0), sc.a());
    return Value.fromBool(hasClass(p.doc.getAttr(id, "class") orelse "", want));
}

fn checkToken(vm: *Vm, t: []const u8) Error!void {
    if (t.len == 0) return throwDom(vm, .SyntaxError, "an empty token");
    for (t) |c| if (std.ascii.isWhitespace(c)) return throwDom(vm, .InvalidCharacterError, "a token with whitespace");
}

fn tokensAdd(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisTokens(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var list = try tokensOf(p, id, sc.a());
    for (args) |a| {
        const t = try strArg(vm, a, sc.a());
        try checkToken(vm, t);
        if (!hasClass(p.doc.getAttr(id, "class") orelse "", t)) {
            var dup = false;
            for (list.items) |x| if (std.mem.eql(u8, x, t)) {
                dup = true;
            };
            if (!dup) try list.append(sc.a(), t);
        }
    }
    try writeTokens(p, id, list.items);
    return Value.undefined_;
}

fn tokensRemove(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisTokens(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var list = try tokensOf(p, id, sc.a());
    for (args) |a| {
        const t = try strArg(vm, a, sc.a());
        try checkToken(vm, t);
        var i: usize = 0;
        while (i < list.items.len) {
            if (std.mem.eql(u8, list.items[i], t)) _ = list.orderedRemove(i) else i += 1;
        }
    }
    try writeTokens(p, id, list.items);
    return Value.undefined_;
}

fn tokensToggle(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisTokens(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const t = try strArg(vm, arg(args, 0), sc.a());
    try checkToken(vm, t);
    var list = try tokensOf(p, id, sc.a());
    var has = false;
    for (list.items) |x| if (std.mem.eql(u8, x, t)) {
        has = true;
    };
    const force = arg(args, 1);
    const want = if (force.isUndefined()) !has else vm.toBoolean(force);
    if (want and !has) try list.append(sc.a(), t);
    if (!want and has) {
        var i: usize = 0;
        while (i < list.items.len) {
            if (std.mem.eql(u8, list.items[i], t)) _ = list.orderedRemove(i) else i += 1;
        }
    }
    if (want != has) try writeTokens(p, id, list.items);
    return Value.fromBool(want);
}

fn tokensReplace(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisTokens(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const old = try strArg(vm, arg(args, 0), sc.a());
    const new = try strArg(vm, arg(args, 1), sc.a());
    try checkToken(vm, old);
    try checkToken(vm, new);
    const list = try tokensOf(p, id, sc.a());
    var found = false;
    for (list.items) |*x| if (std.mem.eql(u8, x.*, old)) {
        x.* = new;
        found = true;
    };
    if (found) try writeTokens(p, id, list.items);
    return Value.fromBool(found);
}

// ---------------------------------------------------------------- Event

fn eventBubbles(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const ev = try thisEvent(vm, this);
    return Value.fromBool(ev.internal(Slot).flags & ev_bubbles != 0);
}
fn eventCancelable(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const ev = try thisEvent(vm, this);
    return Value.fromBool(ev.internal(Slot).flags & ev_cancelable != 0);
}
fn eventDefaultPrevented(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const ev = try thisEvent(vm, this);
    return Value.fromBool(ev.internal(Slot).flags & ev_canceled != 0);
}
fn eventIsTrusted(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const ev = try thisEvent(vm, this);
    return Value.fromBool(ev.internal(Slot).flags & ev_trusted != 0);
}
fn eventComposed(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const ev = try thisEvent(vm, this);
    return Value.fromBool(ev.internal(Slot).flags & ev_composed != 0);
}
/// `KeyboardEvent.getModifierState(name)`: the modifiers held and the
/// locks on when the event was made (UI Events' modifier key names).
fn keyGetModifierState(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const ev = try thisEvent(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name = try strArg(vm, arg(args, 0), sc.a());
    const eq = std.mem.eql;
    const bit: u32 = if (eq(u8, name, "Shift")) keys.lock_shift else if (eq(u8, name, "Control")) keys.lock_ctrl else if (eq(u8, name, "Alt")) keys.lock_alt else if (eq(u8, name, "Meta")) keys.lock_meta else if (eq(u8, name, "AltGraph")) keys.lock_altgraph else if (eq(u8, name, "CapsLock")) keys.lock_caps else if (eq(u8, name, "NumLock")) keys.lock_num else 0;
    return Value.fromBool(bit != 0 and ev.internal(Slot).id & bit != 0);
}

fn eventPreventDefault(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const ev = try thisEvent(vm, this);
    const s = ev.internal(Slot);
    if (s.flags & ev_cancelable != 0 and s.flags & ev_in_passive == 0) s.flags |= ev_canceled;
    return Value.undefined_;
}

/// `cancelBubble`: the stop-propagation flag; setting true sets it,
/// false does nothing (DOM §2.2).
fn eventCancelBubble(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const ev = try thisEvent(vm, this);
    return Value.fromBool(ev.internal(Slot).flags & ev_stop != 0);
}
fn eventSetCancelBubble(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const ev = try thisEvent(vm, this);
    if (vm.toBoolean(arg(args, 0))) ev.internal(Slot).flags |= ev_stop;
    return Value.undefined_;
}
/// `returnValue`: false once canceled; setting false cancels as
/// preventDefault does, true does nothing.
fn eventReturnValue(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const ev = try thisEvent(vm, this);
    return Value.fromBool(ev.internal(Slot).flags & ev_canceled == 0);
}
fn eventSetReturnValue(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    if (!vm.toBoolean(arg(args, 0))) return eventPreventDefault(vm, this, &.{}, Value.undefined_);
    _ = try thisEvent(vm, this);
    return Value.undefined_;
}
fn eventSrcElement(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const ev = try thisEvent(vm, this);
    return vm.get(ev, .{ .atom = try vm.atom("target") }, this);
}
fn eventStopPropagation(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const ev = try thisEvent(vm, this);
    ev.internal(Slot).flags |= ev_stop;
    return Value.undefined_;
}
fn eventStopImmediate(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const ev = try thisEvent(vm, this);
    ev.internal(Slot).flags |= ev_stop | ev_stop_immediate;
    return Value.undefined_;
}
/// The event's path as dispatch built it (DOM §2.9: through slots and
/// across shadow roots for a composed event), kept on the event while
/// it is dispatched; empty after.
fn eventComposedPath(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const ev = try thisEvent(vm, this);
    if (ev.internal(Slot).flags & ev_dispatching == 0) return (try vm.newArray(0)).asValue();
    if (try vm.objects.getOwn(ev, .{ .symbol = p.sym_slot })) |own| if (own.val.isObject()) {
        // A copy: the script may change what it gets.
        var list: std.ArrayList(Value) = .empty;
        defer list.deinit(p.a);
        try vm.listFromArrayLike(own.val, &list);
        return (try vm.arrayFromList(list.items)).asValue();
    };
    return (try vm.newArray(0)).asValue();
}

// --------------------------------------------------------------- Window

// --------------------------------------------------- console formatting

/// A console argument as a devtools console shows it, bounded: a string
/// raw at the top and quoted inside, an Error as its stack's first
/// lines, an array or plain object two levels deep with its first
/// entries, a node as `<tag id=… class=…>`. It reads data properties
/// only — an accessor shows as `[Getter]`, a proxy as `Proxy {…}` — so
/// logging a value never runs the page's code (`toString` of a date or
/// a regular expression aside).
const ConsoleFmt = struct {
    vm: *Vm,
    p: *Page,
    a: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    seen: [6]*Object = undefined,
    nseen: usize = 0,

    const max_len = 2000;
    const max_depth = 2;
    const max_items = 12;

    fn put(f: *ConsoleFmt, s: []const u8) Error!void {
        const room = max_len -| f.out.items.len;
        try f.out.appendSlice(f.a, s[0..@min(s.len, room)]);
    }

    fn full(f: *const ConsoleFmt) bool {
        return f.out.items.len >= max_len;
    }

    fn str(f: *ConsoleFmt, s: *js.vm.String, quoted: bool) Error!void {
        const u = try f.vm.utf8(s, f.a);
        if (!quoted) return f.put(u);
        try f.put("'");
        try f.put(u[0..@min(u.len, 200)]);
        if (u.len > 200) try f.put("…");
        try f.put("'");
    }

    /// The value through the engine's ToString, an exception swallowed.
    fn viaToString(f: *ConsoleFmt, v: Value) Error!void {
        const s = f.vm.toString(v) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.Exception => {
                f.vm.exception = Value.undefined_;
                return f.put("[object]");
            },
        };
        return f.str(s, false);
    }

    /// A data property found on `o` or its chain without calling anything.
    fn dataProp(f: *ConsoleFmt, o: *Object, name: []const u8) Error!?Value {
        const key: Key = .{ .atom = try f.vm.atom(name) };
        var cur: ?*Object = o;
        var hops: usize = 0;
        while (cur) |c| : (hops += 1) {
            if (hops > 32 or c.class == .proxy) return null;
            if (try f.vm.objects.getOwn(c, key)) |own| return if (own.attrs.accessor) null else own.val;
            const pr = c.shape.proto;
            cur = if (pr.isObject()) Vm.asObject(pr) else null;
        }
        return null;
    }

    fn ctorName(f: *ConsoleFmt, o: *Object) Error!?[]const u8 {
        const c = (try f.dataProp(o, "constructor")) orelse return null;
        if (!c.isObject()) return null;
        const n = (try f.dataProp(Vm.asObject(c), "name")) orelse return null;
        if (!n.isString()) return null;
        return try f.vm.utf8(Vm.asString(n), f.a);
    }

    fn value(f: *ConsoleFmt, v: Value, depth: usize, top: bool) Error!void {
        if (f.full()) return;
        if (v.isUndefined()) return f.put("undefined");
        if (v.isNull()) return f.put("null");
        if (v.isBool()) return f.put(if (v.asBool()) "true" else "false");
        if (v.isString()) return f.str(Vm.asString(v), !top);
        if (v.isSymbol()) {
            const sym = Vm.asSymbol(v);
            try f.put("Symbol(");
            if (sym.description) |d| try f.str(d, false);
            return f.put(")");
        }
        if (v.isBigInt()) {
            try f.viaToString(v);
            return f.put("n");
        }
        if (!v.isObject()) return f.viaToString(v);
        const o = Vm.asObject(v);
        for (f.seen[0..f.nseen]) |s| if (s == o) return f.put("[Circular]");
        if (f.vm.isCallable(v)) {
            const n = try f.dataProp(o, "name");
            if (n != null and n.?.isString() and Vm.asString(n.?).len > 0) {
                try f.put("[Function: ");
                try f.str(Vm.asString(n.?), false);
                return f.put("]");
            }
            return f.put("[Function (anonymous)]");
        }
        switch (o.class) {
            .error_ => {
                const s = js.builtins.errors.stackString(f.vm, o) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    error.Exception => {
                        f.vm.exception = Value.undefined_;
                        return f.put("Error");
                    },
                };
                const u = try f.vm.utf8(s, f.a);
                // The header and, at the top, the first three frames.
                var lines = std.mem.splitScalar(u8, u, '\n');
                var i: usize = 0;
                while (lines.next()) |ln| : (i += 1) {
                    if (i > (if (top) @as(usize, 3) else 0)) break;
                    if (i > 0) try f.put("\n");
                    try f.put(ln);
                }
                return;
            },
            .dom => {
                const sl = o.internal(Slot);
                if (sl.kind == slot_node and sl.doc < f.p.docs.items.len) {
                    const d = f.p.docs.items[sl.doc].doc;
                    if (sl.id >= d.nodes.len) return f.put("(a node gone)");
                    const n = d.get(sl.id);
                    switch (n.kind) {
                        .element => {
                            try f.put("<");
                            try f.put(n.name);
                            if (d.getAttr(sl.id, "id")) |x| {
                                try f.put(" id=\"");
                                try f.put(x[0..@min(x.len, 60)]);
                                try f.put("\"");
                            }
                            if (d.getAttr(sl.id, "class")) |x| {
                                try f.put(" class=\"");
                                try f.put(x[0..@min(x.len, 80)]);
                                try f.put("\"");
                            }
                            return f.put(">");
                        },
                        .text => {
                            try f.put("#text \"");
                            try f.put(n.text.items[0..@min(n.text.items.len, 60)]);
                            return f.put("\"");
                        },
                        .comment => return f.put("<!--…-->"),
                        .document => return f.put("#document"),
                        else => return f.put("#node"),
                    }
                }
            },
            .date, .regexp => return f.viaToString(v),
            .proxy => return f.put("Proxy {…}"),
            .promise => return f.put("Promise {…}"),
            .map, .set => {
                try f.put(if (o.class == .map) "Map(" else "Set(");
                if (try f.dataProp(o, "size")) |sz| try f.value(sz, depth + 1, false) else {
                    // `size` is a getter on the prototype: ask the engine.
                    const sz = f.vm.get(o, .{ .atom = try f.vm.atom("size") }, v) catch Value.undefined_;
                    f.vm.exception = Value.undefined_;
                    try f.value(sz, depth + 1, false);
                }
                return f.put(") {…}");
            },
            else => {},
        }
        const is_array = o.class == .array;
        if (depth >= max_depth) return f.put(if (is_array) "[Array]" else "{…}");
        if (f.nseen < f.seen.len) {
            f.seen[f.nseen] = o;
            f.nseen += 1;
        }
        defer f.nseen -|= 1;
        var own_keys: std.ArrayList(Key) = .empty;
        defer own_keys.deinit(f.vm.meta);
        try f.vm.objects.ownKeys(o, &own_keys);
        if (is_array) {
            try f.put("[");
        } else {
            if (try f.ctorName(o)) |name| if (!std.mem.eql(u8, name, "Object")) {
                try f.put(name);
                try f.put(" ");
            };
            try f.put("{");
        }
        var shown: usize = 0;
        var skipped: usize = 0;
        for (own_keys.items) |k| {
            if (k == .symbol) continue;
            if (is_array and k == .atom and k.atom == f.vm.atoms.length) continue;
            const own = (try f.vm.objects.getOwn(o, k)) orelse continue;
            if (!own.attrs.enumerable) continue;
            if (shown >= max_items or f.full()) {
                skipped += 1;
                continue;
            }
            try f.put(if (shown == 0) (if (is_array) "" else " ") else ", ");
            if (!is_array or k != .index) {
                switch (k) {
                    .atom => |s| try f.str(s, false),
                    .index => |i| try f.put(try std.fmt.allocPrint(f.a, "{d}", .{i})),
                    .symbol => {},
                }
                try f.put(": ");
            }
            if (own.attrs.accessor) try f.put("[Getter]") else try f.value(own.val, depth + 1, false);
            shown += 1;
        }
        if (skipped > 0) try f.put(try std.fmt.allocPrint(f.a, ", … {d} more", .{skipped}));
        if (is_array) return f.put("]");
        return f.put(if (shown > 0) " }" else "}");
    }

    /// The arguments as one line, the first's `%s %d %i %f %o %O %c %%`
    /// taking arguments in turn (Console §2.2.1 Formatter).
    fn line(f: *ConsoleFmt, args: []const Value) Error!void {
        var next: usize = 0;
        if (args.len > 0 and args[0].isString()) {
            const fmt = try f.vm.utf8(Vm.asString(args[0]), f.a);
            next = 1;
            var i: usize = 0;
            while (i < fmt.len) : (i += 1) {
                if (fmt[i] != '%' or i + 1 >= fmt.len) {
                    try f.out.append(f.a, fmt[i]);
                    continue;
                }
                const c = fmt[i + 1];
                switch (c) {
                    '%' => try f.put("%"),
                    's', 'd', 'i', 'f', 'o', 'O', 'c' => {
                        if (next >= args.len) {
                            try f.out.append(f.a, '%');
                            try f.out.append(f.a, c);
                        } else {
                            const v = args[next];
                            next += 1;
                            switch (c) {
                                's' => if (v.isString()) try f.str(Vm.asString(v), false) else try f.value(v, 1, false),
                                'd', 'i' => {
                                    const n = if (v.isNumber()) v.asNumber() else std.math.nan(f64);
                                    if (std.math.isNan(n)) try f.put("NaN") else try f.put(try std.fmt.allocPrint(f.a, "{d}", .{@trunc(n)}));
                                },
                                'f' => try f.value(if (v.isNumber()) v else Value.fromF64(std.math.nan(f64)), 0, true),
                                'o', 'O' => try f.value(v, 0, false),
                                else => {}, // %c: a style, not shown
                            }
                        }
                    },
                    else => {
                        try f.out.append(f.a, '%');
                        try f.out.append(f.a, c);
                    },
                }
                i += 1;
            }
        }
        for (args[next..]) |v| {
            if (f.out.items.len > 0) try f.put(" ");
            try f.value(v, 0, true);
        }
        if (f.out.items.len > max_len) f.out.shrinkRetainingCapacity(max_len);
    }
};

fn consoleLine(vm: *Vm, level: Level, args: []const Value) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    // Formatting reads values only; the budget is off so a long log of a
    // runaway loop still says what it says.
    const budget = vm.step_limit;
    vm.step_limit = std.math.maxInt(u64);
    defer vm.step_limit = budget;
    var f: ConsoleFmt = .{ .vm = vm, .p = p, .a = sc.a() };
    try f.line(args);
    p.log(level, f.out.items);
    return Value.undefined_;
}

fn consoleLog(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    return consoleLine(vm, .log, args);
}
fn consoleWarn(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    return consoleLine(vm, .warn, args);
}
fn consoleError(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    return consoleLine(vm, .err, args);
}
fn consoleAssert(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    if (vm.toBoolean(arg(args, 0))) return Value.undefined_;
    return consoleLine(vm, .err, if (args.len > 1) args[1..] else &.{});
}

fn alert(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const text = try strArg(vm, arg(args, 0), sc.a());
    p.logf(.warn, "alert: {s}", .{text});
    return Value.undefined_;
}

/// `window.open(url)`: a popup is a navigation here (there is one
/// window); null comes back, as for a blocked popup.
fn windowOpen(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const u = arg(args, 0);
    if (!u.isNullish()) {
        var sc = Scratch.init(vm);
        defer sc.deinit();
        const raw = try strArg(vm, u, sc.a());
        if (raw.len > 0) try p.navigateTo(raw);
    }
    return Value.null_;
}

fn confirmNative(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    _ = vm;
    return Value.false_;
}

fn promptNative(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    _ = vm;
    return Value.null_;
}

fn getComputedStyle(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, arg(args, 0));
    if (p.doc.get(id).kind != .element) return vm.throwTypeError("getComputedStyle needs an element");
    var flags: u32 = style_computed;
    const which = arg(args, 1);
    if (which.isString()) {
        var sc = Scratch.init(vm);
        defer sc.deinit();
        const t = try strArg(vm, which, sc.a());
        const name = std.mem.trimStart(u8, t, ":");
        if (t.len > name.len and std.ascii.eqlIgnoreCase(name, "before")) flags |= style_before;
        if (t.len > name.len and std.ascii.eqlIgnoreCase(name, "after")) flags |= style_after;
    }
    const o = try vm.objects.create(p.protosOf()[I.style].asValue(), .dom, @sizeOf(Slot));
    o.internal(Slot).* = .{ .kind = slot_style, .id = id, .flags = flags, .doc = p.cur };
    return o.asValue();
}

fn scrollToNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var x: f64 = 0;
    var y: f64 = 0;
    const a0 = arg(args, 0);
    if (a0.isObject()) {
        const o = Vm.asObject(a0);
        x = vm.toNumber(try vm.get(o, .{ .atom = try vm.atom("left") }, a0)) catch 0;
        y = vm.toNumber(try vm.get(o, .{ .atom = try vm.atom("top") }, a0)) catch 0;
    } else {
        x = vm.toNumber(a0) catch 0;
        y = vm.toNumber(arg(args, 1)) catch 0;
    }
    if (std.math.isNan(x)) x = 0;
    if (std.math.isNan(y)) y = 0;
    if (!p.toWindowDoc()) return Value.undefined_;
    if (p.host.scroll) |f| f(p.host.ctx, x, y);
    return Value.undefined_;
}

fn scrollByNative(vm: *Vm, this: Value, args: []const Value, nt: Value) Error!Value {
    const p = pageOf(vm);
    var dx: f64 = 0;
    var dy: f64 = 0;
    const a0 = arg(args, 0);
    if (a0.isObject()) {
        const o = Vm.asObject(a0);
        dx = vm.toNumber(try vm.get(o, .{ .atom = try vm.atom("left") }, a0)) catch 0;
        dy = vm.toNumber(try vm.get(o, .{ .atom = try vm.atom("top") }, a0)) catch 0;
    } else {
        dx = vm.toNumber(a0) catch 0;
        dy = vm.toNumber(arg(args, 1)) catch 0;
    }
    _ = this;
    _ = nt;
    if (std.math.isNan(dx)) dx = 0;
    if (std.math.isNan(dy)) dy = 0;
    if (!p.toWindowDoc()) return Value.undefined_;
    const sc0 = p.scrollOf(p.cur);
    if (p.host.scroll) |f| f(p.host.ctx, sc0[0] + dx, sc0[1] + dy);
    return Value.undefined_;
}

/// `matchMedia(q).matches`: the query against the viewport now, by the
/// style engine's own media queries (CSSOM View §4.2). It had answered
/// false to every query, `(min-width: 1px)` included.
fn mediaMatchesNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const text = try strArg(vm, arg(args, 0), sc.a());
    const q = @import("media.zig").Query.parseText(sc.a(), text) catch return error.OutOfMemory;
    const vp = p.viewportOf(p.realmDocument());
    return Value.fromBool(q.matches(.{ .width = vp[0], .height = vp[1] }));
}

/// `crypto.subtle.digest`'s hash (WebCrypto §14.3.5): SHA-1 and SHA-256,
/// std's, the whole input at once; a byte string out. SHA-384 and
/// SHA-512 are NotSupportedError: their 64-bit core is 10 KB of code the
/// page image (5 MB of stage) has no room for.
fn digestNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name = try strArg(vm, arg(args, 0), sc.a());
    const data = try viewBytes(vm, arg(args, 1));
    const sha = std.crypto.hash;
    var out: [64]u8 = undefined;
    const n: usize = if (std.mem.eql(u8, name, "SHA-1")) blk: {
        sha.Sha1.hash(data, out[0..20], .{});
        break :blk 20;
    } else if (std.mem.eql(u8, name, "SHA-256")) blk: {
        sha.sha2.Sha256.hash(data, out[0..32], .{});
        break :blk 32;
    } else return throwDom(vm, .NotSupportedError, "Algorithm: Unrecognized name");
    return Value.fromCell((try vm.strings.fromLatin1(out[0..n])).cell());
}

fn locationToString(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    return jsStr(vm, pageOf(vm).url);
}

/// Which document's `location` `this` is.
fn locDoc(p: *Page, this: Value) u32 {
    if (this.isObject()) {
        const o = Vm.asObject(this);
        if (o == p.location_obj) return 0;
        for (p.docs.items, 0..) |d, i| if (d.loc.isObject() and Vm.asObject(d.loc) == o) return @intCast(i);
    }
    return p.realmDocument();
}

fn locationGetHref(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    return jsStr(vm, p.docUrlOf(locDoc(p, this)));
}

fn locationSetHref(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const d = locDoc(p, this);
    const raw = try strArg(vm, arg(args, 0), sc.a());
    if (d == 0) {
        try p.navigateTo(raw);
    } else try p.navigateOther(p.incumbent(), d, raw);
    return Value.undefined_;
}

fn locationAssign(vm: *Vm, this: Value, args: []const Value, nt: Value) Error!Value {
    return locationSetHref(vm, this, args, nt);
}

fn locationReload(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const d = locDoc(p, this);
    if (d != 0) {
        try p.queueFrameNav(d, p.docUrlOf(d));
        return Value.undefined_;
    }
    if (p.host.navigate) |f| f(p.host.ctx, p.url);
    return Value.undefined_;
}

fn locationGetHash(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const u = p.docUrlOf(locDoc(p, this));
    if (std.mem.indexOfScalar(u8, u, '#')) |i| {
        if (i + 1 < u.len) return jsStr(vm, u[i..]);
    }
    return jsStr(vm, "");
}

fn locationSetHash(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var frag = try strArg(vm, arg(args, 0), sc.a());
    if (frag.len > 0 and frag[0] == '#') frag = frag[1..];
    const d = locDoc(p, this);
    if (d != 0) {
        const cur = p.docUrlOf(d);
        const base = if (std.mem.indexOfScalar(u8, cur, '#')) |i| cur[0..i] else cur;
        try p.frameUrlChanged(d, try std.fmt.allocPrint(sc.a(), "{s}#{s}", .{ base, frag }));
        return Value.undefined_;
    }
    const base = if (std.mem.indexOfScalar(u8, p.url, '#')) |i| p.url[0..i] else p.url;
    const next = try std.fmt.allocPrint(sc.a(), "{s}#{s}", .{ base, frag });
    if (std.mem.eql(u8, next, p.url)) return Value.undefined_;
    const old = try sc.a().dupe(u8, p.url);
    try p.historyEntry(next, Value.null_, false);
    p.fragmentNavigated(old);
    return Value.undefined_;
}

fn historyPush(vm: *Vm, args: []const Value, replace: bool) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const d = p.realmDocument();
    if (d != 0) {
        // A frame's own history: its URL and state, its length (the
        // window's joint session history is the host's, of the page).
        const u = arg(args, 2);
        if (!u.isNullish()) {
            const raw = try strArg(vm, u, sc.a());
            const next = sameOriginUrl(p, raw, sc.a()) orelse return throwDom(vm, .SecurityError, "a history entry must be same-origin");
            try p.frameUrlChanged(d, next);
        }
        p.docs.items[d].hist_state = arg(args, 0);
        if (!replace) p.docs.items[d].hist_len += 1;
        return Value.undefined_;
    }
    var next_url: []const u8 = p.url;
    const u = arg(args, 2);
    if (!u.isNullish()) {
        const raw = try strArg(vm, u, sc.a());
        next_url = sameOriginUrl(p, raw, sc.a()) orelse return throwDom(vm, .SecurityError, "a history entry must be same-origin");
    }
    try p.historyEntry(next_url, arg(args, 0), replace);
    return Value.undefined_;
}

fn historyPushState(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    return historyPush(vm, args, false);
}

fn historyReplaceState(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    return historyPush(vm, args, true);
}

fn historyBack(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    if (pageOf(vm).realmDocument() != 0) return Value.undefined_;
    try pageOf(vm).historyGo(-1);
    return Value.undefined_;
}

fn historyForward(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    if (pageOf(vm).realmDocument() != 0) return Value.undefined_;
    try pageOf(vm).historyGo(1);
    return Value.undefined_;
}

fn historyGoNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const d = try vm.toIntegerOrInfinity(arg(args, 0));
    if (d == 0) {
        const p = pageOf(vm);
        if (p.host.navigate) |f| f(p.host.ctx, p.url);
        return Value.undefined_;
    }
    if (d < -1000 or d > 1000) return Value.undefined_;
    try pageOf(vm).historyGo(@intFromFloat(d));
    return Value.undefined_;
}

fn historyLength(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    if (p.realmDocument() != 0) return Value.fromInt(@intCast(p.docs.items[p.realmDocument()].hist_len));
    try p.historySeed();
    return Value.fromInt(@intCast(p.history.items.len));
}

fn historyState(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    if (p.realmDocument() != 0) return p.docs.items[p.realmDocument()].hist_state;
    try p.historySeed();
    return p.history.items[p.history_index].state;
}

// ------------------------------------------------------------ modules

/// The module loader: a specifier resolved against the importing
/// module's URL (or the document's), fetched through the host like a
/// classic `src`; bare specifiers are not modules here.
/// `import.meta.url`: the module's own URL.
fn hostImportMeta(vm: *Vm, name: []const u8, meta: *Object) Error!void {
    try vm.defineValue(meta, "url", try jsStr(vm, name), .default);
}

fn hostLoad(vm: *Vm, referrer: ?[]const u8, specifier_in: []const u8) Error!?js.module.Loaded {
    const p = pageOf(vm);
    var scratch = std.heap.ArenaAllocator.init(p.a);
    defer scratch.deinit();
    const sa = scratch.allocator();
    // The page's import map (`<script type="importmap">`), read once:
    // a bare specifier maps by its entry or its longest prefix entry.
    const specifier = try p.mapImport(specifier_in, sa);
    // A `data:` module is its own text (a saved page inlines its
    // modules so; `import(script.src)` of one is how it runs them).
    if (std.ascii.startsWithIgnoreCase(specifier, "data:")) {
        const d = (url.decodeData(sa, specifier) catch null) orelse return null;
        return .{ .name = try vm.meta.dupe(u8, specifier), .source = try vm.meta.dupe(u8, d.bytes) };
    }
    // A `blob:` module is its Blob's text (a module loader's polyfill
    // rewrites what it loads into these, and probes with one first).
    if (try p.blobText(sa, specifier)) |text| {
        return .{ .name = try vm.meta.dupe(u8, specifier), .source = try vm.meta.dupe(u8, text) };
    }
    const relative = std.mem.startsWith(u8, specifier, "./") or std.mem.startsWith(u8, specifier, "../") or std.mem.startsWith(u8, specifier, "/");
    const absolute = std.mem.indexOf(u8, specifier, "://") != null;
    if (!relative and !absolute) return null;
    // The referrer is a module's or an external script's URL; code with
    // no URL of its own (an inline script, eval, a timer's string)
    // resolves against the document (HTML §8.1.6.5's fallback to the
    // settings object's base URL). Taken as the base, its name made
    // `import('./x.js')` in an inline script a module that never loads.
    const base = (if (referrer) |r| url.parse(sa, r, null) catch null else null) orelse (url.parse(sa, p.docUrlOf(p.realmDocument()), null) catch null);
    const u = url.parse(sa, specifier, if (base) |*b| b else null) catch return null;
    // The canonical name has no fragment: one module per resource.
    const abs = u.serialize(sa, true) catch return null;
    const fetch = p.host.fetch orelse return null;
    const text = fetch(p.host.ctx, abs) orelse return null;
    // Compiled where the host put it, then handed back (`Host.release`).
    return .{ .name = try vm.meta.dupe(u8, abs), .source = @constCast(text), .release = hostLoadRelease };
}

/// The URL a module specifier names, as `hostLoad` resolves it; null for
/// one that is not fetched (`data:`, `blob:`, a bare name).
fn moduleUrl(p: *Page, referrer: ?[]const u8, specifier_in: []const u8, sa: std.mem.Allocator) ?[]const u8 {
    const specifier = p.mapImport(specifier_in, sa) catch return null;
    if (std.ascii.startsWithIgnoreCase(specifier, "data:") or std.ascii.startsWithIgnoreCase(specifier, "blob:")) return null;
    const relative = std.mem.startsWith(u8, specifier, "./") or std.mem.startsWith(u8, specifier, "../") or std.mem.startsWith(u8, specifier, "/");
    const absolute = std.mem.indexOf(u8, specifier, "://") != null;
    if (!relative and !absolute) return null;
    const base = (if (referrer) |r| url.parse(sa, r, null) catch null else null) orelse (url.parse(sa, p.docUrlOf(p.realmDocument()), null) catch null);
    const u = url.parse(sa, specifier, if (base) |*b| b else null) catch return null;
    return u.serialize(sa, true) catch null;
}

/// A module's imports start fetching before the loader asks for the
/// first (`Vm.host_prefetch`).
fn hostPrefetch(vm: *Vm, referrer: ?[]const u8, specifier: []const u8) void {
    const p = pageOf(vm);
    const pf = p.host.prefetch orelse return;
    var scratch = std.heap.ArenaAllocator.init(p.a);
    defer scratch.deinit();
    const abs = moduleUrl(p, referrer, specifier, scratch.allocator()) orelse return;
    pf(p.host.ctx, abs, 1);
}

/// `import()` of a module whose file is not in yet waits for it rather
/// than the script that asked (`Vm.host_ready`): its fetch starts here.
fn hostImportReady(vm: *Vm, referrer: ?[]const u8, specifier: []const u8) bool {
    const p = pageOf(vm);
    const ready = p.host.ready orelse return true;
    var scratch = std.heap.ArenaAllocator.init(p.a);
    defer scratch.deinit();
    const abs = moduleUrl(p, referrer, specifier, scratch.allocator()) orelse return true;
    if (p.vm.modules.contains(abs)) return true;
    if (p.host.prefetch) |pf| pf(p.host.ctx, abs, 2);
    return ready(p.host.ctx, abs);
}

fn hostLoadRelease(vm: *Vm, source: []u8) void {
    const p = pageOf(vm);
    if (p.host.release) |rel| rel(p.host.ctx, source);
}

// ---------------------------------------------------- custom elements
//
// HTML §4.13, natively: the registry (`customElements`), the element
// definitions, upgrades and the HTML element constructor, and the
// custom element reactions. A reaction is queued where the DOM changes
// (an insertion, a removal, an attribute) and run when the native that
// changed it returns (`Vm.host_reactions`, §4.13.6's [CEReactions]):
// never inside the tree mutation, always before script sees the
// result. Only the page's own document has a registry; a frame's realm
// and a document a script made have none.

/// A custom element definition (§4.13.4).
const CeDef = struct {
    name: []u8,
    /// The element's local name: the name, or for a customized
    /// built-in the element it extends.
    local: []u8,
    ctor: Value,
    observed: [][]u8,
    /// connectedCallback, disconnectedCallback, adoptedCallback,
    /// attributeChangedCallback (undefined when the class has none).
    callbacks: [4]Value,
    /// The construction stack (§4.13.5's upgrade): the elements being
    /// upgraded, innermost last; null once the constructor has taken
    /// its element ("already constructed").
    stack: std.ArrayList(?NodeId) = .empty,
};

const CeKind = enum(u3) { connected, disconnected, adopted, attribute_changed, upgrade, run_script };

const CeReaction = struct {
    doc: u32,
    id: NodeId,
    def: u32,
    kind: CeKind,
    /// attributeChangedCallback's name, old and new value (owned).
    name: ?[]u8 = null,
    old: ?[]u8 = null,
    new: ?[]u8 = null,
};

const CeWait = struct { name: []u8, promise: Value, resolve: Value };

const ce_callback_names = [_][]const u8{ "connectedCallback", "disconnectedCallback", "adoptedCallback", "attributeChangedCallback" };

fn ceInstall(p: *Page) Error!void {
    const vm = p.vm;
    const proto = try vm.newObject();
    const ctor = try vm.newNativeNamed(try vm.str("CustomElementRegistry"), 0, illegalConstructor, Value.undefined_, true);
    try vm.defineValue(ctor, "prototype", proto.asValue(), .frozen);
    try vm.defineValue(proto, "constructor", ctor.asValue(), .hidden);
    _ = try vm.defineNative(proto, "define", 2, ceDefine);
    _ = try vm.defineNative(proto, "get", 1, ceGet);
    _ = try vm.defineNative(proto, "getName", 1, ceGetName);
    _ = try vm.defineNative(proto, "whenDefined", 1, ceWhenDefined);
    _ = try vm.defineNative(proto, "upgrade", 1, ceUpgradeNative);
    _ = try vm.objects.defineOwn(proto, .{ .symbol = vm.symbols.to_string_tag }, try vm.str("CustomElementRegistry"), .{ .writable = false, .enumerable = false, .configurable = true });
    const reg = try vm.objects.create(proto.asValue(), .ordinary, 0);
    try vm.defineValue(vm.global, "CustomElementRegistry", ctor.asValue(), .hidden);
    try vm.defineValue(vm.global, "customElements", reg.asValue(), .hidden);
    p.ce_registry = reg.asValue();
    vm.host_reactions = hostReactions;
}

fn illegalConstructor(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    return vm.throwTypeError("Illegal constructor");
}

fn ceTrace(p: *Page, m: *js.heap.Marker) void {
    m.markValue(p.ce_registry);
    for (p.ce_defs.items) |d| {
        m.markValue(d.ctor);
        for (d.callbacks) |c| m.markValue(c);
    }
    for (p.ce_waiting.items) |w| {
        m.markValue(w.promise);
        m.markValue(w.resolve);
    }
}

fn ceDeinit(p: *Page) void {
    for (p.ce_defs.items) |*d| {
        p.a.free(d.name);
        p.a.free(d.local);
        for (d.observed) |o| p.a.free(o);
        p.a.free(d.observed);
        d.stack.deinit(p.a);
    }
    p.ce_defs.deinit(p.a);
    p.ce_index.deinit(p.a);
    p.ce_candidates.deinit(p.a);
    for (p.ce_reactions.items) |r| ceFreeReaction(p, r);
    p.ce_reactions.deinit(p.a);
    for (p.ce_waiting.items) |w| p.a.free(w.name);
    p.ce_waiting.deinit(p.a);
}

fn ceFreeReaction(p: *Page, r: CeReaction) void {
    if (r.name) |s| p.a.free(s);
    if (r.old) |s| p.a.free(s);
    if (r.new) |s| p.a.free(s);
}

/// The definition for an element of `local` (with `is`), if any (§4.13.4
/// "look up a custom element definition").
fn ceLookup(p: *const Page, local: []const u8, is: ?[]const u8) ?u32 {
    // An autonomous one is defined under the element's own name; a
    // customized built-in under its `is`, for its local name. A name is
    // defined once, and a custom name is never a built-in's, so at most
    // one of the two can answer.
    if (p.ce_index.get(local)) |i| {
        const d = p.ce_defs.items[i];
        if (std.mem.eql(u8, d.local, local)) return i;
    }
    if (is) |nm| if (p.ce_index.get(nm)) |i| {
        const d = p.ce_defs.items[i];
        if (std.mem.eql(u8, d.local, local) and !std.mem.eql(u8, d.name, d.local)) return i;
    };
    return null;
}

fn ceLookupCtor(p: *const Page, ctor: Value) ?u32 {
    for (p.ce_defs.items, 0..) |d, i| if (d.ctor.eqlBits(ctor)) return @intCast(i);
    return null;
}

/// The definition of an element already custom (or being upgraded).
fn ceDefOf(p: *Page, id: NodeId) ?u32 {
    const n = p.doc.get(id);
    if (n.kind != .element or n.namespace != .html) return null;
    // `is` is read only when some definition is a customized built-in.
    return ceLookup(p, n.name, if (p.ce_customized > 0) p.doc.getAttr(id, "is") else null);
}

fn ceEnqueue(p: *Page, r: CeReaction) void {
    p.ce_reactions.append(p.a, r) catch {
        ceFreeReaction(p, r);
        return;
    };
    p.vm.reaction_count = @intCast(p.ce_reactions.items.len);
}

/// §4.13.6 "try to upgrade an element": a definition for it queues its
/// upgrade.
fn ceTryUpgrade(p: *Page, id: NodeId) void {
    if (p.cur != 0 or p.ce_defs.items.len == 0) return;
    const n = p.doc.get(id);
    if (n.kind != .element or n.flags.ce != .none) return;
    const di = ceDefOf(p, id) orelse return;
    ceEnqueue(p, .{ .doc = p.cur, .id = id, .def = di, .kind = .upgrade });
}

/// §4.13.6 "enqueue a custom element callback reaction", for an element
/// that is custom (or, `force`, being upgraded).
fn ceEnqueueCallback(p: *Page, id: NodeId, kind: CeKind, attr: ?[]const u8, old: ?[]const u8, new: ?[]const u8, force: bool) void {
    if (p.cur != 0) return;
    const n = p.doc.get(id);
    if (!force and n.flags.ce != .custom) return;
    const di = ceDefOf(p, id) orelse return;
    const d = p.ce_defs.items[di];
    if (d.callbacks[@intFromEnum(kind)].isUndefined()) return;
    if (kind == .attribute_changed) {
        const name = attr orelse return;
        const seen = for (d.observed) |o| {
            if (std.mem.eql(u8, o, name)) break true;
        } else false;
        if (!seen) return;
    }
    var r: CeReaction = .{ .doc = p.cur, .id = id, .def = di, .kind = kind };
    if (attr) |s| r.name = p.a.dupe(u8, s) catch return;
    if (old) |s| r.old = p.a.dupe(u8, s) catch null;
    if (new) |s| r.new = p.a.dupe(u8, s) catch null;
    ceEnqueue(p, r);
}

/// Whether an attribute change on `id` is one a callback watches: the
/// caller then keeps the old value for the reaction.
fn ceObserves(p: *Page, id: NodeId, name: []const u8) bool {
    if (p.cur != 0 or p.ce_defs.items.len == 0) return false;
    if (p.doc.get(id).flags.ce != .custom) return false;
    const di = ceDefOf(p, id) orelse return false;
    const d = p.ce_defs.items[di];
    if (d.callbacks[3].isUndefined()) return false;
    for (d.observed) |o| if (std.mem.eql(u8, o, name)) return true;
    return false;
}

/// The custom elements under `root` (inclusive, the shadow trees
/// included) that are now connected hear of it; the rest try to
/// upgrade (§4.2.3's insertion steps).
fn ceConnected(p: *Page, root: NodeId) void {
    if (p.cur != 0 or p.ce_defs.items.len == 0) return;
    var it = ShadowWalk.init(p.doc, root);
    while (it.next()) |id| {
        const n = p.doc.get(id);
        if (n.kind != .element) continue;
        if (n.flags.ce == .custom) ceEnqueueCallback(p, id, .connected, null, null, null, false) else ceTryUpgrade(p, id);
    }
}

/// The custom elements under `root` (inclusive) leaving the document.
fn ceDisconnected(p: *Page, root: NodeId) void {
    if (p.cur != 0 or p.ce_defs.items.len == 0) return;
    var it = ShadowWalk.init(p.doc, root);
    while (it.next()) |id| {
        if (p.doc.get(id).flags.ce == .custom) ceEnqueueCallback(p, id, .disconnected, null, null, null, false);
    }
}

/// `Vm.host_reactions`: a native returned with reactions queued since
/// `base`; run them, element by element in the order the elements were
/// first queued (§4.13.6 "invoke custom element reactions").
fn hostReactions(vm: *Vm, base: u32) void {
    const p: *Page = @ptrCast(@alignCast(vm.host_data orelse return));
    p.runReactions(base);
}

/// Every reaction still queued (a microtask checkpoint with no native
/// on the stack: the backup element queue's job).
fn ceFlush(p: *Page) void {
    if (p.vm.depth != 0 or p.ce_reactions.items.len == 0) return;
    p.runReactions(0);
}

fn ceRunOne(p: *Page, r: CeReaction) void {
    const vm = p.vm;
    p.switchTo(r.doc);
    if (r.id >= p.doc.nodes.len or p.doc.get(r.id).flags.freed) return;
    if (r.kind == .run_script) {
        // An inline script a script inserted: it runs now, in the realm
        // of its document.
        const saved_realm = vm.realm;
        defer vm.switchRealm(saved_realm);
        if (p.docs.items[r.doc].realm) |rr| vm.switchRealm(rr);
        p.runScriptElement(r.id);
        return;
    }
    if (r.def >= p.ce_defs.items.len) return;
    if (r.kind == .upgrade) {
        if (p.verbose) p.logf(.log, "script: upgrade <{s}>", .{p.doc.get(r.id).name});
        ceUpgradeElement(p, r.id, r.def) catch |e| {
            // The element's queue goes with the failure.
            var i: usize = 0;
            while (i < p.ce_reactions.items.len) {
                const q = p.ce_reactions.items[i];
                if (q.doc == r.doc and q.id == r.id) {
                    ceFreeReaction(p, p.ce_reactions.orderedRemove(i));
                } else i += 1;
            }
            vm.reaction_count = @intCast(p.ce_reactions.items.len);
            p.reportError(e, "a custom element's constructor");
        };
        return;
    }
    const cb = p.ce_defs.items[r.def].callbacks[@intFromEnum(r.kind)];
    if (!vm.isCallable(cb)) return;
    if (p.verbose) p.logf(.log, "script: {s} {s} <{s}>", .{ p.ce_defs.items[r.def].name, @tagName(r.kind), p.doc.get(r.id).name });
    const this = p.wrapValue(r.id) catch return;
    var args: [4]Value = .{ Value.undefined_, Value.null_, Value.null_, Value.null_ };
    var argc: usize = 0;
    if (r.kind == .attribute_changed) {
        args[0] = vm.str(r.name orelse "") catch return;
        args[1] = if (r.old) |s| (vm.str(s) catch return) else Value.null_;
        args[2] = if (r.new) |s| (vm.str(s) catch return) else Value.null_;
        args[3] = Value.null_;
        argc = 4;
    }
    _ = vm.call(cb, this, args[0..argc]) catch |e| p.reportError(e, ce_callback_names[@intFromEnum(r.kind)]);
}

/// §4.13.5 "upgrade an element".
fn ceUpgradeElement(p: *Page, id: NodeId, di: u32) Error!void {
    const vm = p.vm;
    const n = p.doc.node(id);
    if (n.flags.ce != .none) return;
    n.flags.ce = .failed;
    // The attributes as they are, and the connection, are reactions of
    // their own, run after the constructor (the element's queue).
    {
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |s| p.a.free(s);
            names.deinit(p.a);
        }
        for (p.doc.get(id).attrs.items) |at| try names.append(p.a, try p.a.dupe(u8, at.name));
        for (names.items) |nm| ceEnqueueCallback(p, id, .attribute_changed, nm, null, p.doc.getAttr(id, nm), true);
    }
    if (isConnected(p.doc, id)) ceEnqueueCallback(p, id, .connected, null, null, null, true);
    const w = try p.wrap(id);
    const mark = vm.heap.tempMark();
    defer vm.heap.tempRelease(mark);
    vm.heap.tempPush(w.cell());
    try p.ce_defs.items[di].stack.append(p.a, id);
    p.doc.node(id).flags.ce = .precustomized;
    const ctor = p.ce_defs.items[di].ctor;
    const result = vm.construct(ctor, &.{}, ctor);
    // `define` may not run inside a constructor, so the list holds still.
    _ = p.ce_defs.items[di].stack.pop();
    p.switchTo(0);
    const got = result catch |e| {
        p.doc.node(id).flags.ce = .failed;
        return e;
    };
    if (!got.eqlBits(w.asValue())) {
        p.doc.node(id).flags.ce = .failed;
        return vm.throwTypeError("a custom element's constructor did not return the element it upgraded");
    }
    p.doc.node(id).flags.ce = .custom;
    // `:defined` matches it now.
    p.touchAt(.defined, id, p.doc.get(id).name);
}

/// The HTML element constructor (§3.2.3): `super()` from a custom
/// element's class. Upgrading, it hands back the element on top of the
/// definition's construction stack; else it makes a new element.
fn htmlElementConstruct(p: *Page, new_target: Value, iface: usize) Error!Value {
    const vm = p.vm;
    if (!new_target.isObject() or Vm.asObject(new_target) == p.ctorsOf()[iface]) return vm.throwTypeError("Illegal constructor");
    p.switchTo(0);
    const di = ceLookupCtor(p, new_target) orelse return vm.throwTypeError("Illegal constructor: the class is not a defined custom element");
    const d = &p.ce_defs.items[di];
    const autonomous = std.mem.eql(u8, d.name, d.local);
    if (autonomous and iface != I.html_element) return vm.throwTypeError("Illegal constructor: an autonomous custom element extends HTMLElement");
    var proto = try vm.get(Vm.asObject(new_target), .{ .atom = try vm.atom("prototype") }, new_target);
    if (!proto.isObject()) proto = p.protos[iface].asValue();
    if (d.stack.items.len == 0) {
        // `new C()` or `document.createElement`: a fresh element, custom.
        const id = try p.doc.createElement(.html, try p.doc.a.dupe(u8, d.local));
        p.doc.node(id).flags.owns_strings = true;
        if (!autonomous) try p.doc.setAttr(id, "is", try p.doc.a.dupe(u8, d.name));
        p.doc.node(id).flags.ce = .custom;
        const w = try p.wrap(id);
        _ = try vm.setPrototypeOf(w, proto);
        return w.asValue();
    }
    const top = d.stack.items[d.stack.items.len - 1] orelse return throwDom(vm, .InvalidStateError, "the custom element was already constructed");
    const w = try p.wrap(top);
    _ = try vm.setPrototypeOf(w, proto);
    d.stack.items[d.stack.items.len - 1] = null;
    return w.asValue();
}

/// `document.createElement` of a defined autonomous custom element
/// (§4.13 "create an element", synchronous): its constructor runs now;
/// what it hands back must be a fresh element of that name, and a throw
/// leaves an HTMLUnknownElement marked failed, the error reported.
fn ceCreate(p: *Page, di: u32, name: []const u8) Error!Value {
    const vm = p.vm;
    const ctor = p.ce_defs.items[di].ctor;
    const ok: Error!Value = blk: {
        const v = vm.construct(ctor, &.{}, ctor) catch |e| break :blk e;
        p.switchTo(0);
        const id = p.nodeOfValue(v) orelse break :blk vm.throwTypeError("a custom element's constructor did not return an element");
        const n = p.doc.get(id);
        if (n.kind != .element or n.attrs.items.len > 0 or n.first_child != null or n.parent != null or !std.mem.eql(u8, n.name, name))
            break :blk throwDom(vm, .NotSupportedError, "a custom element's constructor must return a new, empty element of its name");
        break :blk v;
    };
    return ok catch |e| {
        if (e == error.OutOfMemory) return e;
        p.reportError(e, "a custom element's constructor");
        p.switchTo(0);
        const id = try p.doc.createElement(.html, try p.doc.a.dupe(u8, name));
        p.doc.node(id).flags.owns_strings = true;
        p.doc.node(id).flags.ce = .failed;
        return p.wrapValue(id);
    };
}

fn ceDefine(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    p.switchTo(0);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name = try strArg(vm, arg(args, 0), sc.a());
    const ctor = arg(args, 1);
    if (!vm.isConstructor(ctor)) return vm.throwTypeError("customElements.define: the constructor is not a constructor");
    if (!dom.validCustomName(name)) return throwDom(vm, .SyntaxError, "customElements.define: not a valid custom element name");
    if (p.ce_index.contains(name)) return throwDom(vm, .NotSupportedError, "customElements.define: the name has already been defined");
    for (p.ce_defs.items) |d| {
        if (d.ctor.eqlBits(ctor)) return throwDom(vm, .NotSupportedError, "customElements.define: the constructor has already been defined");
    }
    var local: []const u8 = name;
    const opts = arg(args, 2);
    if (opts.isObject()) {
        const ext = try vm.get(Vm.asObject(opts), .{ .atom = try vm.atom("extends") }, opts);
        if (!ext.isUndefined()) {
            const e = try strArg(vm, ext, sc.a());
            if (dom.validCustomName(e)) return throwDom(vm, .NotSupportedError, "customElements.define: extends names a custom element");
            for (e) |*c| c.* = std.ascii.toLower(c.*);
            local = e;
        }
    }
    if (p.ce_defining) return throwDom(vm, .NotSupportedError, "customElements.define: a definition is already being made");
    p.ce_defining = true;
    defer p.ce_defining = false;
    const proto = try vm.get(Vm.asObject(ctor), .{ .atom = try vm.atom("prototype") }, ctor);
    if (!proto.isObject()) return vm.throwTypeError("customElements.define: the constructor's prototype is not an object");
    var callbacks: [4]Value = @splat(Value.undefined_);
    for (ce_callback_names, 0..) |cn, k| {
        const v = try vm.get(Vm.asObject(proto), .{ .atom = try vm.atom(cn) }, proto);
        if (!v.isUndefined() and !vm.isCallable(v)) return vm.throwTypeError("customElements.define: a lifecycle callback is not a function");
        callbacks[k] = v;
    }
    const mark = vm.heap.tempMark();
    defer vm.heap.tempRelease(mark);
    for (callbacks) |c| if (c.isCell()) vm.heap.tempPush(c.asCell());
    var observed: std.ArrayList([]u8) = .empty;
    errdefer {
        for (observed.items) |o| p.a.free(o);
        observed.deinit(p.a);
    }
    if (!callbacks[3].isUndefined()) {
        const oa = try vm.get(Vm.asObject(ctor), .{ .atom = try vm.atom("observedAttributes") }, ctor);
        if (!oa.isUndefined()) {
            var list: std.ArrayList(Value) = .empty;
            defer list.deinit(vm.meta);
            try vm.iterableToList(oa, &list);
            for (list.items) |v| try observed.append(p.a, try strArg(vm, v, p.a));
        }
    }
    // Read as the specification reads them (a getter may throw); not used.
    _ = try vm.get(Vm.asObject(ctor), .{ .atom = try vm.atom("disabledFeatures") }, ctor);
    _ = try vm.get(Vm.asObject(ctor), .{ .atom = try vm.atom("formAssociated") }, ctor);
    const d: CeDef = .{
        .name = try p.a.dupe(u8, name),
        .local = try p.a.dupe(u8, local),
        .ctor = ctor,
        .observed = try observed.toOwnedSlice(p.a),
        .callbacks = callbacks,
    };
    try p.ce_defs.append(p.a, d);
    const di: u32 = @intCast(p.ce_defs.items.len - 1);
    try p.ce_index.put(p.a, d.name, di);
    if (!std.mem.eql(u8, d.name, d.local)) p.ce_customized += 1;
    // The elements already in the document, in shadow-including tree
    // order, upgrade (when `define` returns).
    // The candidates — elements no definition has claimed whose name
    // could be one's — are gathered by one walk and kept while the
    // tree's shape is unchanged (`tree_epoch`): a site defining 219
    // elements in one script walked its 10,000 nodes 219 times.
    if (p.ce_candidates_epoch != p.doc.tree_epoch or !p.ce_candidates_valid) {
        p.ce_candidates.clearRetainingCapacity();
        var it = ShadowWalk.init(p.doc, dom.document_id);
        while (it.next()) |id| {
            const n = p.doc.get(id);
            if (n.kind != .element or n.namespace != .html or n.flags.ce != .none) continue;
            if (std.mem.indexOfScalar(u8, n.name, '-') == null and p.doc.getAttr(id, "is") == null) continue;
            try p.ce_candidates.append(p.a, id);
        }
        p.ce_candidates_epoch = p.doc.tree_epoch;
        p.ce_candidates_valid = true;
    }
    for (p.ce_candidates.items) |id| {
        const n = p.doc.get(id);
        if (n.flags.ce != .none) continue;
        if (ceLookup(p, n.name, if (p.ce_customized > 0) p.doc.getAttr(id, "is") else null) != di) continue;
        ceEnqueue(p, .{ .doc = 0, .id = id, .def = di, .kind = .upgrade });
    }
    if (p.verbose) {
        var queued: usize = 0;
        for (p.ce_reactions.items) |r| if (r.def == di and r.kind == .upgrade) {
            queued += 1;
        };
        p.logf(.log, "script: customElements.define {s}: {d} upgrades queued, {d} reactions pending", .{ name, queued, p.ce_reactions.items.len });
    }
    // whenDefined's promises for the name.
    var i: usize = 0;
    while (i < p.ce_waiting.items.len) {
        const w = p.ce_waiting.items[i];
        if (std.mem.eql(u8, w.name, name)) {
            _ = p.ce_waiting.orderedRemove(i);
            p.a.free(w.name);
            _ = try vm.call(w.resolve, Value.undefined_, &.{ctor});
        } else i += 1;
    }
    return Value.undefined_;
}

fn ceGet(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name = try strArg(vm, arg(args, 0), sc.a());
    if (p.ce_index.get(name)) |i| return p.ce_defs.items[i].ctor;
    return Value.undefined_;
}

fn ceGetName(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const di = ceLookupCtor(p, arg(args, 0)) orelse return Value.null_;
    return jsStr(vm, p.ce_defs.items[di].name);
}

fn ceWhenDefined(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name = try strArg(vm, arg(args, 0), sc.a());
    const cap = try js.builtins.promise.newCapability(vm, vm.intrinsics.promise_ctor.asValue());
    if (!dom.validCustomName(name)) {
        _ = try vm.call(cap.reject, Value.undefined_, &.{try domException(vm, "SyntaxError", "whenDefined: not a valid custom element name")});
        return cap.promise;
    }
    for (p.ce_defs.items) |d| if (std.mem.eql(u8, d.name, name)) {
        _ = try vm.call(cap.resolve, Value.undefined_, &.{d.ctor});
        return cap.promise;
    };
    // One promise per name, as the map in the specification keeps.
    for (p.ce_waiting.items) |w| if (std.mem.eql(u8, w.name, name)) return w.promise;
    try p.ce_waiting.append(p.a, .{ .name = try p.a.dupe(u8, name), .promise = cap.promise, .resolve = cap.resolve });
    return cap.promise;
}

fn ceUpgradeNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const root = p.nodeSwitching(arg(args, 0)) orelse return vm.throwTypeError("customElements.upgrade: not a node");
    var it = ShadowWalk.init(p.doc, root);
    while (it.next()) |id| ceTryUpgrade(p, id);
    return Value.undefined_;
}

/// Whether `id` is connected: its shadow-including root is the document.
fn isConnected(doc: *const dom.Document, id: NodeId) bool {
    return doc.isConnected(id);
}

/// Shadow-including tree order under a root (the root first): a host's
/// shadow root and its tree come right after the host, before its
/// children (DOM §4.2.2.1's shadow-including preorder).
const ShadowWalk = struct {
    doc: *const dom.Document,
    stack: [64]NodeId = undefined,
    depth: usize = 0,
    root: NodeId,
    cur: ?NodeId,
    started: bool = false,

    fn init(doc: *const dom.Document, root: NodeId) ShadowWalk {
        return .{ .doc = doc, .root = root, .cur = root };
    }

    fn next(w: *ShadowWalk) ?NodeId {
        if (!w.started) {
            w.started = true;
            return w.cur;
        }
        const cur = w.cur orelse return null;
        const d = w.doc;
        const n = d.get(cur);
        // Into the shadow tree first, then the children.
        if (n.kind == .element) if (n.shadow) |sr| if (w.depth < w.stack.len) {
            w.stack[w.depth] = cur;
            w.depth += 1;
            w.cur = sr;
            return sr;
        };
        return w.after(cur, true);
    }

    /// The node after `cur` in the walk: its first child (when `down`),
    /// else the next sibling of it or of an ancestor, climbing out of a
    /// shadow tree back to its host's children.
    fn after(w: *ShadowWalk, cur: NodeId, down: bool) ?NodeId {
        const d = w.doc;
        if (down) if (d.get(cur).first_child) |c| {
            w.cur = c;
            return c;
        };
        var up: NodeId = cur;
        while (true) {
            if (up == w.root) {
                w.cur = null;
                return null;
            }
            const un = d.get(up);
            if (un.next) |nx| {
                w.cur = nx;
                return nx;
            }
            if (un.parent) |par| {
                up = par;
                continue;
            }
            // The top of a shadow tree: back to its host's children.
            if (w.depth > 0 and un.kind == .fragment and un.shadow != null) {
                w.depth -= 1;
                const host = w.stack[w.depth];
                if (d.get(host).first_child) |c| {
                    w.cur = c;
                    return c;
                }
                up = host;
                continue;
            }
            w.cur = null;
            return null;
        }
    }
};

// ------------------------------------------------------------- tables

fn childNamed(p: *Page, parent: NodeId, name: []const u8) ?NodeId {
    var c = p.doc.get(parent).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.isHtml(cid, name)) return cid;
    return null;
}

fn tableCaption(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    return p.wrapValue(childNamed(p, id, "caption"));
}
fn tableTHead(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    return p.wrapValue(childNamed(p, id, "thead"));
}
fn tableTFoot(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    return p.wrapValue(childNamed(p, id, "tfoot"));
}

/// Setting caption/tHead/tFoot: the old one goes, the new one takes
/// its place (a caption first; a head after captions and colgroups; a
/// foot at the end).
fn tableSetPart(vm: *Vm, this: Value, v: Value, name: []const u8) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const new_part: ?NodeId = if (v.isNullish()) null else (p.adoptArg(v) orelse return vm.throwTypeError("not an element"));
    if (new_part) |np| if (!p.doc.isHtml(np, name)) return throwDom(vm, .HierarchyRequestError, "not the right element");
    if (childNamed(p, id, name)) |old| if (new_part == null or old != new_part.?) p.detachNode(old);
    if (new_part) |np| {
        if (p.doc.get(np).parent == id) return Value.undefined_;
        try insertNode(p, id, np, tablePartPlace(p, id, name));
    }
    return Value.undefined_;
}

/// Where a caption, head or foot goes among a table's children.
fn tablePartPlace(p: *Page, table: NodeId, name: []const u8) ?NodeId {
    if (std.mem.eql(u8, name, "caption")) return p.doc.get(table).first_child;
    if (std.mem.eql(u8, name, "thead")) {
        var c = p.doc.get(table).first_child;
        while (c) |cid| : (c = p.doc.get(cid).next) if (!(p.doc.isHtml(cid, "caption") or p.doc.isHtml(cid, "colgroup"))) return cid;
        return null;
    }
    return null;
}

fn tableSetCaption(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return tableSetPart(vm, this, arg(args, 0), "caption");
}
fn tableSetTHead(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return tableSetPart(vm, this, arg(args, 0), "thead");
}
fn tableSetTFoot(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return tableSetPart(vm, this, arg(args, 0), "tfoot");
}

fn tableCreatePart(vm: *Vm, this: Value, name: []const u8) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if (childNamed(p, id, name)) |old| return p.wrapValue(old);
    const part = try p.doc.createElement(.html, name);
    try insertNode(p, id, part, tablePartPlace(p, id, name));
    return p.wrapValue(part);
}
fn tableDeletePart(vm: *Vm, this: Value, name: []const u8) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if (childNamed(p, id, name)) |old| p.detachNode(old);
    return Value.undefined_;
}
fn tableCreateCaption(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return tableCreatePart(vm, this, "caption");
}
fn tableDeleteCaption(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return tableDeletePart(vm, this, "caption");
}
fn tableCreateTHead(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return tableCreatePart(vm, this, "thead");
}
fn tableDeleteTHead(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return tableDeletePart(vm, this, "thead");
}
fn tableCreateTFoot(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return tableCreatePart(vm, this, "tfoot");
}
fn tableDeleteTFoot(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return tableDeletePart(vm, this, "tfoot");
}
fn tableCreateTBody(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const body = try p.doc.createElement(.html, "tbody");
    // After the last tbody, else at the end.
    var last: ?NodeId = null;
    var c = p.doc.get(id).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.isHtml(cid, "tbody")) {
        last = cid;
    };
    try insertNode(p, id, body, if (last) |l| p.doc.get(l).next else null);
    return p.wrapValue(body);
}

fn tableTBodies(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var ids: std.ArrayList(NodeId) = .empty;
    var c = p.doc.get(id).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.isHtml(cid, "tbody")) try ids.append(sc.a(), cid);
    return nodeList(vm, ids.items);
}

/// A table's rows: the head's, then the bodies' and the table's own in
/// tree order, then the foot's.
fn tableRowIds(p: *Page, table: NodeId, a: std.mem.Allocator) Error![]NodeId {
    var ids: std.ArrayList(NodeId) = .empty;
    var c = p.doc.get(table).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.isHtml(cid, "thead")) {
        var r = p.doc.get(cid).first_child;
        while (r) |rid| : (r = p.doc.get(rid).next) if (p.doc.isHtml(rid, "tr")) try ids.append(a, rid);
    };
    c = p.doc.get(table).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) {
        if (p.doc.isHtml(cid, "tr")) try ids.append(a, cid);
        if (p.doc.isHtml(cid, "tbody")) {
            var r = p.doc.get(cid).first_child;
            while (r) |rid| : (r = p.doc.get(rid).next) if (p.doc.isHtml(rid, "tr")) try ids.append(a, rid);
        }
    }
    c = p.doc.get(table).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.isHtml(cid, "tfoot")) {
        var r = p.doc.get(cid).first_child;
        while (r) |rid| : (r = p.doc.get(rid).next) if (p.doc.isHtml(rid, "tr")) try ids.append(a, rid);
    };
    return ids.items;
}

fn tableRows(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    return nodeList(vm, try tableRowIds(p, id, sc.a()));
}

fn indexArg(vm: *Vm, v: Value, len: usize) Error!?usize {
    const n = if (v.isUndefined()) -1 else try vm.toIntegerOrInfinity(v);
    if (n < -1 or n > @as(f64, @floatFromInt(len))) return throwDom(vm, .IndexSizeError, "the index is past the rows");
    if (n == -1 or n == @as(f64, @floatFromInt(len))) return null;
    return @intFromFloat(n);
}

fn tableInsertRow(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const rows = try tableRowIds(p, id, sc.a());
    const at = try indexArg(vm, arg(args, 0), rows.len);
    const row = try p.doc.createElement(.html, "tr");
    if (at) |i| {
        try insertNode(p, p.doc.get(rows[i]).parent.?, row, rows[i]);
    } else {
        // At the end: into the last tbody, made if the table has none.
        var last_body: ?NodeId = null;
        var c = p.doc.get(id).first_child;
        while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.isHtml(cid, "tbody")) {
            last_body = cid;
        };
        if (last_body == null and rows.len == 0) {
            const body = try p.doc.createElement(.html, "tbody");
            try insertNode(p, id, body, null);
            last_body = body;
        }
        if (last_body) |b| try insertNode(p, b, row, null) else try insertNode(p, id, row, null);
    }
    return p.wrapValue(row);
}

fn tableDeleteRow(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const rows = try tableRowIds(p, id, sc.a());
    const n = try vm.toIntegerOrInfinity(arg(args, 0));
    if (n == -1) {
        if (rows.len > 0) p.detachNode(rows[rows.len - 1]);
        return Value.undefined_;
    }
    if (n < 0 or n >= @as(f64, @floatFromInt(rows.len))) return throwDom(vm, .IndexSizeError, "no row at the index");
    p.detachNode(rows[@intFromFloat(n)]);
    return Value.undefined_;
}

fn sectionRowIds(p: *Page, section: NodeId, a: std.mem.Allocator) Error![]NodeId {
    var ids: std.ArrayList(NodeId) = .empty;
    var r = p.doc.get(section).first_child;
    while (r) |rid| : (r = p.doc.get(rid).next) if (p.doc.isHtml(rid, "tr")) try ids.append(a, rid);
    return ids.items;
}

fn sectionRows(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    return nodeList(vm, try sectionRowIds(p, id, sc.a()));
}

fn sectionInsertRow(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const rows = try sectionRowIds(p, id, sc.a());
    const at = try indexArg(vm, arg(args, 0), rows.len);
    const row = try p.doc.createElement(.html, "tr");
    try insertNode(p, id, row, if (at) |i| rows[i] else null);
    return p.wrapValue(row);
}

fn sectionDeleteRow(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const rows = try sectionRowIds(p, id, sc.a());
    const n = try vm.toIntegerOrInfinity(arg(args, 0));
    if (n == -1) {
        if (rows.len > 0) p.detachNode(rows[rows.len - 1]);
        return Value.undefined_;
    }
    if (n < 0 or n >= @as(f64, @floatFromInt(rows.len))) return throwDom(vm, .IndexSizeError, "no row at the index");
    p.detachNode(rows[@intFromFloat(n)]);
    return Value.undefined_;
}

fn rowTable(p: *Page, row: NodeId) ?NodeId {
    var up = p.doc.get(row).parent;
    while (up) |u| : (up = p.doc.get(u).parent) if (p.doc.isHtml(u, "table")) return u;
    return null;
}

fn rowIndex(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const table = rowTable(p, id) orelse return Value.fromInt(-1);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    for (try tableRowIds(p, table, sc.a()), 0..) |r, i| if (r == id) return Value.fromInt(@intCast(i));
    return Value.fromInt(-1);
}

fn sectionRowIndex(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const parent = p.doc.get(id).parent orelse return Value.fromInt(-1);
    var i: i32 = 0;
    var r = p.doc.get(parent).first_child;
    while (r) |rid| : (r = p.doc.get(rid).next) if (p.doc.isHtml(rid, "tr")) {
        if (rid == id) return Value.fromInt(i);
        i += 1;
    };
    return Value.fromInt(-1);
}

fn rowCellIds(p: *Page, row: NodeId, a: std.mem.Allocator) Error![]NodeId {
    var ids: std.ArrayList(NodeId) = .empty;
    var c = p.doc.get(row).first_child;
    while (c) |cid| : (c = p.doc.get(cid).next) if (p.doc.isHtml(cid, "td") or p.doc.isHtml(cid, "th")) try ids.append(a, cid);
    return ids.items;
}

fn rowCells(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    return nodeList(vm, try rowCellIds(p, id, sc.a()));
}

fn rowInsertCell(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const cells = try rowCellIds(p, id, sc.a());
    const at = try indexArg(vm, arg(args, 0), cells.len);
    const cell = try p.doc.createElement(.html, "td");
    try insertNode(p, id, cell, if (at) |i| cells[i] else null);
    return p.wrapValue(cell);
}

fn rowDeleteCell(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const cells = try rowCellIds(p, id, sc.a());
    const n = try vm.toIntegerOrInfinity(arg(args, 0));
    if (n == -1) {
        if (cells.len > 0) p.detachNode(cells[cells.len - 1]);
        return Value.undefined_;
    }
    if (n < 0 or n >= @as(f64, @floatFromInt(cells.len))) return throwDom(vm, .IndexSizeError, "no cell at the index");
    p.detachNode(cells[@intFromFloat(n)]);
    return Value.undefined_;
}

fn cellIndex(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const parent = p.doc.get(id).parent orelse return Value.fromInt(-1);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    for (try rowCellIds(p, parent, sc.a()), 0..) |c, i| if (c == id) return Value.fromInt(@intCast(i));
    return Value.fromInt(-1);
}

// ---------------------------------------------------------------- SVG

fn svgOwner(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var up = p.doc.get(id).parent;
    while (up) |u| : (up = p.doc.get(u).parent) if (p.doc.isElement(u, .svg, "svg")) return p.wrapValue(u);
    return Value.null_;
}

/// An SVGAnimatedLength: `baseVal` and `animVal` (no animation runs
/// here, so the same), each an SVGLength read from the attribute as a
/// user-unit number.
fn svgLength(vm: *Vm, this: Value, name: []const u8) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const raw = std.mem.trim(u8, p.doc.getAttr(id, name) orelse "0", " \t\r\n");
    var end: usize = 0;
    while (end < raw.len and (std.ascii.isDigit(raw[end]) or raw[end] == '.' or raw[end] == '-' or raw[end] == '+' or raw[end] == 'e' or raw[end] == 'E')) end += 1;
    const value = std.fmt.parseFloat(f64, raw[0..end]) catch 0;
    const unit_type: i32 = if (end == raw.len) 1 else if (std.mem.eql(u8, raw[end..], "px")) 5 else if (std.mem.eql(u8, raw[end..], "%")) 2 else 0;
    const animated = try vm.newObject();
    const mark = vm.heap.tempMark();
    defer vm.heap.tempRelease(mark);
    vm.heap.tempPush(animated.cell());
    for ([_][]const u8{ "baseVal", "animVal" }) |k| {
        const len = try vm.newObject();
        vm.heap.tempPush(len.cell());
        try vm.defineValue(len, "value", Value.fromF64(value), .default);
        try vm.defineValue(len, "valueInSpecifiedUnits", Value.fromF64(value), .default);
        try vm.defineValue(len, "unitType", Value.fromInt(unit_type), .default);
        try vm.defineValue(len, "valueAsString", try jsStr(vm, raw), .default);
        try vm.defineValue(animated, k, len.asValue(), .default);
    }
    return animated.asValue();
}
fn svgLengthX(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return svgLength(vm, this, "x");
}
fn svgLengthY(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return svgLength(vm, this, "y");
}
fn svgLengthWidth(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return svgLength(vm, this, "width");
}
fn svgLengthHeight(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return svgLength(vm, this, "height");
}

/// The characters of a text element (UTF-16 units, as the DOM counts).
fn svgNumberOfChars(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const text = p.doc.textContent(id, sc.a()) catch return error.OutOfMemory;
    return Value.fromInt(@intCast(utf16Len(text)));
}

/// No SVG text is laid out here: the length is the characters' count at
/// the font size, the plainest estimate.
fn svgComputedTextLength(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const text = p.doc.textContent(id, sc.a()) catch return error.OutOfMemory;
    const size = std.fmt.parseFloat(f64, std.mem.trim(u8, p.doc.getAttr(id, "font-size") orelse "16", " ")) catch 16;
    return Value.fromF64(@as(f64, @floatFromInt(utf16Len(text))) * size * 0.5);
}

// ------------------------------------------------------------- images

/// An image's rendered size: its box in the page; in a frame, which is
/// not laid out, the cascade's `width`/`height` when they are lengths,
/// else the attributes.
fn imageSize(vm: *Vm, this: Value, axis: u8) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const name: []const u8 = if (axis == 0) "width" else "height";
    if (p.cur == 0 or p.host.frames) {
        if (p.host.rect) |f| if (f(p.host.ctx, id)) |r| return Value.fromF64(@round(r[2 + axis]));
    } else {
        var buf: [64]u8 = undefined;
        if (try frameComputed(p, id, name, &buf)) |text| if (std.mem.endsWith(u8, text, "px")) {
            if (std.fmt.parseFloat(f64, text[0 .. text.len - 2])) |px| return Value.fromF64(@round(px)) else |_| {}
        };
    }
    const attr = p.doc.getAttr(id, name) orelse return Value.fromInt(0);
    return Value.fromInt(std.fmt.parseInt(i32, std.mem.trim(u8, attr, " "), 10) catch 0);
}
fn imageWidth(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return imageSize(vm, this, 0);
}
/// `naturalWidth` / `naturalHeight` (HTML §4.8.4.3): the picture's own
/// size, which needs neither style nor layout — the host's decoded size.
/// Until 2026-12-19 it was the box's (`width`), which forced a style and
/// a layout whenever anything was dirty: 8 reads were 57 ms of a feed's
/// load on the host. A picture the host has not decoded (or does not
/// know: just inserted) has no image available, and reads 0. A frame's
/// document, or a host without the hook, reads as before.
fn naturalSize(vm: *Vm, this: Value, axis: u8) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    // A host that lays frames out answers for the current document, a
    // frame's included (its pictures are kept by document and node).
    if (p.cur == 0 or p.host.frames) if (p.host.natural) |f| {
        const s = f(p.host.ctx, id) orelse return Value.fromInt(0);
        return Value.fromF64(@round(s[axis]));
    };
    return imageSize(vm, this, axis);
}
fn naturalWidth(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return naturalSize(vm, this, 0);
}
/// `complete` (HTML §4.8.4.3): false while the host is fetching or
/// decoding the picture; true otherwise — decoded, broken, no `src`, or
/// one the host has not asked for (it fetches what is near the view; a
/// picture far from it reads complete, as it did before the hook).
fn imageComplete(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if (p.doc.getAttr(id, "src") == null) return Value.true_;
    if (p.cur == 0 or p.host.frames) if (p.host.picture_state) |f| return Value.fromBool(f(p.host.ctx, id) != .pending);
    return Value.true_;
}
fn naturalHeight(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return naturalSize(vm, this, 1);
}
fn imageHeight(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return imageSize(vm, this, 1);
}
fn canvasSize(vm: *Vm, this: Value, name: []const u8, default: i32) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const v = p.doc.getAttr(id, name) orelse return Value.fromInt(default);
    const n = std.fmt.parseInt(i32, std.mem.trim(u8, v, " \t\r\n"), 10) catch return Value.fromInt(default);
    return Value.fromInt(if (n < 0) default else n);
}
fn canvasWidth(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return canvasSize(vm, this, "width", 300);
}
fn canvasHeight(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return canvasSize(vm, this, "height", 150);
}
fn canvasToDataURL(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    _ = try thisElement(vm, this);
    return jsStr(vm, "data:,");
}
fn setWidthAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "width", try vm.toStringValue(arg(args, 0)));
}
fn setHeightAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "height", try vm.toStringValue(arg(args, 0)));
}

// -------------------------------------------------------------- forms

fn getActionAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return attrGetter(vm, this, "action");
}
fn setActionAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "action", arg(args, 0));
}
fn getMethodAttr(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const id = try thisElement(vm, this);
    const m = pageOf(vm).doc.getAttr(id, "method") orelse "get";
    return jsStr(vm, if (std.ascii.eqlIgnoreCase(m, "post")) "post" else "get");
}
fn setMethodAttr(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return attrSetter(vm, this, "method", arg(args, 0));
}

fn isControl(p: *Page, id: NodeId) bool {
    return p.doc.isHtml(id, "input") or p.doc.isHtml(id, "select") or p.doc.isHtml(id, "textarea") or p.doc.isHtml(id, "button");
}

fn getFormElements(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var ids: std.ArrayList(NodeId) = .empty;
    var w = p.doc.walk(id);
    while (w.next()) |c| if (isControl(p, c)) try ids.append(sc.a(), c);
    return namedCollection(vm, ids.items);
}

fn getFormLength(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var n: i32 = 0;
    var w = p.doc.walk(id);
    while (w.next()) |c| if (isControl(p, c)) {
        n += 1;
    };
    return Value.fromInt(n);
}

fn formSubmit(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    // A frame's form is its host's only when it lays frames out (it then
    // reads `cur`); else no host can tell it from the page's own.
    if (p.cur != 0 and !p.host.frames) {
        p.log(.warn, "script: a frame's form.submit() is not submitted (its host does not show frames)");
        return Value.undefined_;
    }
    if (p.host.submit) |f| f(p.host.ctx, id) else p.log(.warn, "script: form.submit() has no host");
    return Value.undefined_;
}

fn formRequestSubmit(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if (!p.submitHere(id)) return Value.undefined_;
    if (p.cur == 0 or p.host.frames) if (p.host.submit) |f| f(p.host.ctx, id);
    return Value.undefined_;
}

fn formReset(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const target = try p.wrapValue(id);
    if (!p.fireSimple(target, "reset", true, true)) return Value.undefined_;
    var w = p.doc.walk(id);
    while (w.next()) |c| if (isControl(p, c)) {
        // Back to the defaults: what the user typed goes.
        p.doc.resetControlValue(c);
    };
    p.touchAt(.form_reset, id, "");
    return Value.undefined_;
}

fn getOwnerForm(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var cur = p.doc.get(id).parent;
    while (cur) |c| : (cur = p.doc.get(c).parent) if (p.doc.isHtml(c, "form")) return p.wrapValue(c);
    return Value.null_;
}

fn getSelectedIndex(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    var i: i32 = 0;
    var w = p.doc.walk(id);
    while (w.next()) |c| if (p.doc.isHtml(c, "option")) {
        if (p.doc.hasAttr(c, "selected")) return Value.fromInt(i);
        i += 1;
    };
    return Value.fromInt(if (i > 0) 0 else -1);
}

fn getOptions(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return collectByTag(vm, this, &.{"option"});
}

fn timerArgs(vm: *Vm, args: []const Value, interval: bool) Error!Value {
    const p = pageOf(vm);
    const func = arg(args, 0);
    if (!vm.isCallable(func)) return Value.fromInt(0); // a string handler: not run
    const delay = if (args.len > 1) (vm.toNumber(args[1]) catch 0) else 0;
    const d = if (std.math.isNan(delay)) 0 else delay;
    return p.addTimer(func, if (args.len > 2) args[2..] else &.{}, d, interval, false);
}

fn setTimeout(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    return timerArgs(vm, args, false);
}

fn setInterval(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    return timerArgs(vm, args, true);
}

fn clearTimer(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const v = arg(args, 0);
    if (!v.isNumber()) return Value.undefined_;
    const id = v.asNumber();
    if (id < 1 or id > 4294967295.0) return Value.undefined_;
    p.removeTimer(@intFromFloat(id));
    return Value.undefined_;
}

fn requestAnimationFrame(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const func = arg(args, 0);
    if (!vm.isCallable(func)) return vm.throwTypeError("requestAnimationFrame needs a function");
    return p.addTimer(func, &.{}, 0, false, true);
}

/// `reportError(e)` (HTML §8.1.4.6): `e` reported as an uncaught
/// exception is — an error event at the window, then the log.
fn reportErrorNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    vm.exception = arg(args, 0);
    pageOf(vm).reportError(error.Exception, "reportError");
    return Value.undefined_;
}

fn queueMicrotask(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const func = arg(args, 0);
    if (!vm.isCallable(func)) return vm.throwTypeError("queueMicrotask needs a function");
    try vm.jobs.append(vm.meta, .{ .func = func, .args = .{ Value.undefined_, Value.undefined_, Value.undefined_ }, .argc = 0 });
    return Value.undefined_;
}

// ---------------------------------------------------- CSSStyleDeclaration

fn getNull(_: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    return Value.null_;
}
fn getZero(_: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    return Value.fromInt(0);
}
fn setIgnored(_: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    return Value.undefined_;
}

/// `el.style`: one object per element, kept on the wrapper.
fn getStyle(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const w = Vm.asObject(this);
    if (try vm.objects.getOwn(w, .{ .symbol = p.sym_style })) |own| return own.val;
    const o = try vm.objects.create(p.protosOf()[I.style].asValue(), .dom, @sizeOf(Slot));
    o.internal(Slot).* = .{ .kind = slot_style, .id = id, .flags = 0, .doc = p.cur };
    _ = try vm.objects.defineOwn(w, .{ .symbol = p.sym_style }, o.asValue(), .hidden);
    return o.asValue();
}

const StyleRef = struct { id: NodeId, computed: bool, doc: u32, flags: u32 = 0 };

fn thisStyle(vm: *Vm, this: Value) Error!StyleRef {
    if (this.isObject()) {
        const o = Vm.asObject(this);
        if (o.class == .dom and o.internal(Slot).kind == slot_style) {
            pageOf(vm).switchTo(o.internal(Slot).doc);
            return .{ .id = o.internal(Slot).id, .computed = o.internal(Slot).flags & style_computed != 0, .doc = o.internal(Slot).doc, .flags = o.internal(Slot).flags };
        }
    }
    return vm.throwTypeError("Illegal invocation (wrong receiver for thisStyle)");
}

const Decl = struct { name: []const u8, value: []const u8, important: bool };

/// The element's `style` attribute as declarations (in `a`).
fn declarationsOf(p: *Page, id: NodeId, a: std.mem.Allocator) Error![]Decl {
    var list: std.ArrayList(Decl) = .empty;
    const text = p.doc.getAttr(id, "style") orelse return list.items;
    var parser = css.Parser.init(a, text, false) catch return error.OutOfMemory;
    const items = parser.parseBlockContents() catch return error.OutOfMemory;
    for (items) |item| if (item == .declaration) {
        const d = item.declaration;
        const name = try a.dupe(u8, d.name);
        for (name) |*c| c.* = std.ascii.toLower(c.*);
        const value = css.valuesText(a, d.value) catch return error.OutOfMemory;
        // A later declaration of the same name replaces the earlier.
        var replaced = false;
        for (list.items) |*x| if (std.mem.eql(u8, x.name, name)) {
            x.* = .{ .name = name, .value = value, .important = d.important };
            replaced = true;
        };
        if (!replaced) try list.append(a, .{ .name = name, .value = value, .important = d.important });
    };
    return list.items;
}

/// Write declarations back as the `style` attribute.
fn writeDeclarations(p: *Page, id: NodeId, decls: []const Decl) Error!void {
    var out: std.ArrayList(u8) = .empty;
    for (decls, 0..) |d, i| {
        if (i > 0) try out.append(p.doc.a, ' ');
        try out.appendSlice(p.doc.a, d.name);
        try out.appendSlice(p.doc.a, ": ");
        try out.appendSlice(p.doc.a, d.value);
        if (d.important) try out.appendSlice(p.doc.a, " !important");
        try out.append(p.doc.a, ';');
    }
    if (out.items.len == 0) p.removeAttr(id, "style") else try p.setAttr(id, "style", out.items);
}

fn stylePropertyGet(vm: *Vm, this: Value, name: []const u8) Error!Value {
    const p = pageOf(vm);
    const ref = try thisStyle(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    if (ref.computed and ref.flags & (style_before | style_after) != 0) {
        // A generated box has no `style` attribute to fall back on.
        const f = p.host.computed_pseudo orelse return jsStr(vm, "");
        if (ref.doc != 0 and !p.host.frames) return jsStr(vm, "");
        p.switchTo(ref.doc);
        var buf: [256]u8 = undefined;
        const pe: u8 = if (ref.flags & style_before != 0) 0 else 1;
        return jsStr(vm, f(p.host.ctx, ref.id, pe, name, &buf) orelse "");
    }
    if (ref.computed) {
        if (ref.doc != 0 and p.host.frames) {
            // The host lays the frame out: its cascade, as for the page's.
            p.switchTo(ref.doc);
            if (p.host.computed) |f| {
                var buf: [256]u8 = undefined;
                if (f(p.host.ctx, ref.id, name, &buf)) |text| return jsStr(vm, text);
            }
        } else if (ref.doc != 0) {
            var buf: [256]u8 = undefined;
            if (try frameComputed(p, ref.id, name, &buf)) |text| return jsStr(vm, text);
        } else if (p.host.computed) |f| {
            var buf: [256]u8 = undefined;
            if (f(p.host.ctx, ref.id, name, &buf)) |text| return jsStr(vm, text);
        }
    }
    const decls = try declarationsOf(p, ref.id, sc.a());
    for (decls) |d| if (std.mem.eql(u8, d.name, name)) return jsStr(vm, d.value);
    return jsStr(vm, "");
}

/// A computed property in the current document when it is not the
/// page's: the cascade run here, in scratch, with the host's user-agent
/// sheet, for the frame's viewport — the box its owner has in the page
/// (none: 0×0, as a frame the page hides), or a nominal one.
fn frameComputed(p: *Page, id: NodeId, name: []const u8, buf: []u8) Error!?[]const u8 {
    const ua = p.host.ua_sheet orelse return null;
    var arena = std.heap.ArenaAllocator.init(p.scratchBase());
    defer arena.deinit();
    const a = arena.allocator();
    const env = frameEnv(p);
    const sheets = stylelib.collectDocumentSheetsWith(a, p.doc, env, ua.*) catch return error.OutOfMemory;
    const styles = stylelib.compute(a, p.doc, sheets, env) catch return error.OutOfMemory;
    if (id >= styles.computed.len) return null;
    return stylelib.propertyText(styles.get(id), name, buf);
}

fn frameEnv(p: *Page) stylelib.Env {
    const owner = p.docs.items[p.cur].owner orelse return .{ .width = 1024, .height = 768 };
    if (owner.doc != 0) return .{ .width = 1024, .height = 768 };
    const rect = p.host.rect orelse return .{ .width = 1024, .height = 768 };
    const r = rect(p.host.ctx, owner.id) orelse return .{ .width = 0, .height = 0 };
    return .{ .width = r[2], .height = r[3] };
}

fn stylePropertySet(vm: *Vm, this: Value, name: []const u8, v: Value, important: bool) Error!Value {
    const p = pageOf(vm);
    const ref = try thisStyle(vm, this);
    if (ref.computed) return throwDom(vm, .NoModificationAllowedError, "a computed style is read-only");
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const raw = if (v.isNullish()) "" else try strArg(vm, v, sc.a());
    const value = std.mem.trim(u8, raw, " \t\r\n");
    var decls = std.ArrayList(Decl).fromOwnedSlice(try declarationsOf(p, ref.id, sc.a()));
    var i: usize = 0;
    var found = false;
    while (i < decls.items.len) {
        if (std.mem.eql(u8, decls.items[i].name, name)) {
            if (value.len == 0) {
                _ = decls.orderedRemove(i);
                continue;
            }
            decls.items[i].value = try p.doc.a.dupe(u8, value);
            decls.items[i].important = important;
            found = true;
        }
        i += 1;
    }
    if (!found and value.len > 0) try decls.append(sc.a(), .{ .name = try p.doc.a.dupe(u8, name), .value = try p.doc.a.dupe(u8, value), .important = important });
    try writeDeclarations(p, ref.id, decls.items);
    return Value.undefined_;
}

fn propertyNameArg(vm: *Vm, v: Value, a: std.mem.Allocator) Error![]u8 {
    const s = try strArg(vm, v, a);
    for (s) |*c| c.* = std.ascii.toLower(c.*);
    return @constCast(std.mem.trim(u8, s, " \t\r\n"));
}

fn styleGetPropertyValue(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name = try propertyNameArg(vm, arg(args, 0), sc.a());
    return stylePropertyGet(vm, this, name);
}

fn styleGetPropertyPriority(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const ref = try thisStyle(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name = try propertyNameArg(vm, arg(args, 0), sc.a());
    const decls = try declarationsOf(p, ref.id, sc.a());
    for (decls) |d| if (std.mem.eql(u8, d.name, name)) return jsStr(vm, if (d.important) "important" else "");
    return jsStr(vm, "");
}

fn styleSetProperty(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name = try propertyNameArg(vm, arg(args, 0), sc.a());
    if (name.len == 0) return Value.undefined_;
    const prio = arg(args, 2);
    const important = !prio.isNullish() and std.ascii.eqlIgnoreCase(try strArg(vm, prio, sc.a()), "important");
    return stylePropertySet(vm, this, name, arg(args, 1), important);
}

fn styleRemoveProperty(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name = try propertyNameArg(vm, arg(args, 0), sc.a());
    const old = try stylePropertyGet(vm, this, name);
    _ = try stylePropertySet(vm, this, name, Value.undefined_, false);
    return old;
}

fn styleItem(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const ref = try thisStyle(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const decls = try declarationsOf(p, ref.id, sc.a());
    const i = try vm.toIntegerOrInfinity(arg(args, 0));
    if (i < 0 or i >= @as(f64, @floatFromInt(decls.len))) return jsStr(vm, "");
    return jsStr(vm, decls[@intFromFloat(i)].name);
}

fn styleLength(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const ref = try thisStyle(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const decls = try declarationsOf(p, ref.id, sc.a());
    return Value.fromInt(@intCast(decls.len));
}

fn styleCssText(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const ref = try thisStyle(vm, this);
    if (ref.computed) return jsStr(vm, "");
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const decls = try declarationsOf(p, ref.id, sc.a());
    var out: std.ArrayList(u8) = .empty;
    for (decls, 0..) |d, i| {
        if (i > 0) try out.append(sc.a(), ' ');
        try out.appendSlice(sc.a(), d.name);
        try out.appendSlice(sc.a(), ": ");
        try out.appendSlice(sc.a(), d.value);
        if (d.important) try out.appendSlice(sc.a(), " !important");
        try out.append(sc.a(), ';');
    }
    return jsStr(vm, out.items);
}

fn styleSetCssText(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const ref = try thisStyle(vm, this);
    if (ref.computed) return throwDom(vm, .NoModificationAllowedError, "a computed style is read-only");
    const v = arg(args, 0);
    const text = if (v.isNullish()) "" else try docStr(vm, v);
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) p.removeAttr(ref.id, "style") else try p.setAttr(ref.id, "style", text);
    return Value.undefined_;
}

// ------------------------------------------------------------- geometry

fn rectOf(p: *Page, id: NodeId) ?[4]f64 {
    const f = p.host.rect orelse return null;
    // A frame's node is not the page's: only a host that lays frames out
    // can say where it is (else it read the page's node of that number).
    if (p.cur != 0 and !p.host.frames) return null;
    return f(p.host.ctx, id);
}

/// Whether `clientWidth`/`clientHeight` of `id` are the viewport's
/// (CSSOM View §6.1): the root element's in a document not in quirks
/// mode, the body's in one that is. Reddit sizes its sticky rail from
/// the root's clientHeight / 100; it read the document's height, 1378
/// px, or 60 px before the first layout.
fn clientIsViewport(p: *const Page, id: NodeId) bool {
    const parent = p.doc.get(id).parent orelse return false;
    if (p.doc.quirks == .quirks) return p.doc.isHtml(id, "body") and p.doc.get(parent).parent == dom.document_id;
    return parent == dom.document_id;
}

fn getClientWidth(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if (clientIsViewport(p, id)) return Value.fromF64(p.viewportOf(p.cur)[0]);
    const r = rectOf(p, id) orelse return Value.fromInt(0);
    return Value.fromF64(@round(r[2]));
}

fn getScrollTop(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const f = p.host.element_scroll orelse return Value.fromInt(0);
    return Value.fromF64(f(p.host.ctx, id, null));
}

fn setScrollTop(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const f = p.host.element_scroll orelse return Value.undefined_;
    const v = if (args.len > 0) (vm.toNumber(args[0]) catch 0) else 0;
    scrollElementTo(p, id, f, if (std.math.isNan(v)) 0 else v);
    return Value.undefined_;
}

/// Move an element's scroll offset through the host; a move owes it a
/// `scroll` (`Page.elementScrolled`).
fn scrollElementTo(p: *Page, id: NodeId, f: *const fn (ctx: *anyopaque, id: NodeId, set: ?f64) f64, top: f64) void {
    const before = f(p.host.ctx, id, null);
    const after = f(p.host.ctx, id, top);
    if (after != before and p.doc == p.main_doc) p.elementScrolled(id);
}

fn getScrollLeft(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const f = p.host.element_scroll_x orelse return Value.fromInt(0);
    return Value.fromF64(f(p.host.ctx, id, null));
}

fn setScrollLeft(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const f = p.host.element_scroll_x orelse return Value.undefined_;
    const v = if (args.len > 0) (vm.toNumber(args[0]) catch 0) else 0;
    scrollElementTo(p, id, f, if (std.math.isNan(v)) 0 else v);
    return Value.undefined_;
}

fn getScrollWidth(vm: *Vm, this: Value, args: []const Value, nt: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if (!clientIsViewport(p, id)) if (p.host.scroll_size) |f| if (f(p.host.ctx, id)) |sz| return Value.fromF64(@round(sz[0]));
    return getClientWidth(vm, this, args, nt);
}

fn getScrollHeight(vm: *Vm, this: Value, args: []const Value, nt: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if (!clientIsViewport(p, id)) if (p.host.scroll_size) |f| if (f(p.host.ctx, id)) |sz| return Value.fromF64(@round(sz[1]));
    return getClientHeight(vm, this, args, nt);
}

/// CSSOM View §7 `element.scroll(x, y)` / `scroll({ left, top,
/// behavior })` and `scrollTo`, `scrollBy`: each axis given moves the
/// element's own scroll offset on it (the host's, snapped as the
/// container says); `behavior` is taken as instant.
fn elementScrollArgs(vm: *Vm, args: []const Value) Error![2]?f64 {
    const a0 = arg(args, 0);
    var out: [2]?f64 = .{ null, null };
    if (a0.isObject()) {
        for ([_][]const u8{ "left", "top" }, 0..) |name, k| {
            const v = try vm.get(Vm.asObject(a0), .{ .atom = try vm.atom(name) }, a0);
            if (v.isUndefined()) continue;
            const t = try vm.toNumber(v);
            out[k] = if (std.math.isNan(t)) 0 else t;
        }
        return out;
    }
    if (args.len < 2) return out;
    for (0..2) |k| {
        const t = try vm.toNumber(args[k]);
        out[k] = if (std.math.isNan(t)) 0 else t;
    }
    return out;
}

fn elementScrollTo(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const want = try elementScrollArgs(vm, args);
    if (want[0]) |left| if (p.host.element_scroll_x) |f| scrollElementTo(p, id, f, left);
    if (want[1]) |top| if (p.host.element_scroll) |f| scrollElementTo(p, id, f, top);
    return Value.undefined_;
}

fn elementScrollBy(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const want = try elementScrollArgs(vm, args);
    if (want[0]) |dx| if (p.host.element_scroll_x) |f| scrollElementTo(p, id, f, f(p.host.ctx, id, null) + dx);
    if (want[1]) |dy| if (p.host.element_scroll) |f| scrollElementTo(p, id, f, f(p.host.ctx, id, null) + dy);
    return Value.undefined_;
}

fn getClientHeight(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    if (clientIsViewport(p, id)) return Value.fromF64(p.viewportOf(p.cur)[1]);
    const r = rectOf(p, id) orelse return Value.fromInt(0);
    return Value.fromF64(@round(r[3]));
}

fn getOffsetTop(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const r = rectOf(p, id) orelse return Value.fromInt(0);
    return Value.fromF64(@round(r[1] + p.scrollOf(p.cur)[1]));
}

fn getOffsetLeft(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const r = rectOf(p, id) orelse return Value.fromInt(0);
    return Value.fromF64(@round(r[0] + p.scrollOf(p.cur)[0]));
}

fn rectObject(vm: *Vm, r: [4]f64) Error!Value {
    const o = try vm.newObject();
    const mark = vm.heap.tempMark();
    defer vm.heap.tempRelease(mark);
    vm.heap.tempPush(o.cell());
    try vm.defineValue(o, "x", Value.fromF64(r[0]), .default);
    try vm.defineValue(o, "y", Value.fromF64(r[1]), .default);
    try vm.defineValue(o, "width", Value.fromF64(r[2]), .default);
    try vm.defineValue(o, "height", Value.fromF64(r[3]), .default);
    try vm.defineValue(o, "top", Value.fromF64(r[1]), .default);
    try vm.defineValue(o, "left", Value.fromF64(r[0]), .default);
    try vm.defineValue(o, "right", Value.fromF64(r[0] + r[2]), .default);
    try vm.defineValue(o, "bottom", Value.fromF64(r[1] + r[3]), .default);
    return o.asValue();
}

fn getBoundingClientRect(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    return rectObject(vm, rectOf(p, id) orelse .{ 0, 0, 0, 0 });
}

fn getClientRects(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const arr = try vm.newArray(0);
    if (rectOf(p, id)) |r| {
        const mark = vm.heap.tempMark();
        defer vm.heap.tempRelease(mark);
        vm.heap.tempPush(arr.cell());
        try vm.arrayPush(arr, try rectObject(vm, r));
    }
    return arr.asValue();
}

/// CSSOM View §7.1 `scrollIntoView(arg)`: each scroll container the
/// element is in (an ancestor whose `overflow` on that axis is not
/// `visible` or `clip`) moves so the element is where `inline` and
/// `block` say (`start`, `center`, `end`, `nearest`; a boolean
/// `false` is block `end`) — across through `scrollLeft`, down through
/// `scrollTop`, each snapped as its container says — and then the
/// viewport down. A carousel's "next" scrolls a slide into view this way.
fn scrollIntoView(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, this);
    const Align = enum { start, center, end, nearest };
    var al: [2]Align = .{ .nearest, .start }; // inline, block
    const a0 = arg(args, 0);
    if (a0.isObject()) {
        for ([_][]const u8{ "inline", "block" }, 0..) |name, k| {
            const v = try vm.get(Vm.asObject(a0), .{ .atom = try vm.atom(name) }, a0);
            if (!v.isString()) continue;
            const w = try docStr(vm, v);
            defer pageOf(vm).doc.a.free(w);
            inline for (@typeInfo(Align).@"enum".fields) |fd| if (std.mem.eql(u8, w, fd.name)) {
                al[k] = @enumFromInt(fd.value);
            };
        }
    } else if (a0.isBool() and !a0.asBool()) al[1] = .end;
    var cur = p.doc.flatParent(id);
    var depth: usize = 0;
    while (cur) |anc| : (cur = p.doc.flatParent(anc)) {
        depth += 1;
        if (depth > 256 or anc == dom.document_id or clientIsViewport(p, anc)) break;
        if (p.doc.get(anc).kind != .element) continue;
        inline for (.{ 0, 1 }) |axis| {
            const hook = if (axis == 0) p.host.element_scroll_x else p.host.element_scroll;
            if (hook) |f| if (scrollsAxis(p, anc, axis)) {
                const ra = rectOf(p, anc);
                const rt = rectOf(p, id);
                if (ra != null and rt != null) {
                    const a = ra.?;
                    const t = rt.?;
                    const a0p = a[axis];
                    const a1p = a[axis] + a[axis + 2];
                    const t0 = t[axis];
                    const t1 = t[axis] + t[axis + 2];
                    const delta: f64 = switch (al[axis]) {
                        .start => t0 - a0p,
                        .end => t1 - a1p,
                        .center => (t0 + t1) / 2 - (a0p + a1p) / 2,
                        .nearest => if (t0 < a0p) t0 - a0p else if (t1 > a1p) @min(t1 - a1p, t0 - a0p) else 0,
                    };
                    if (delta != 0) scrollElementTo(p, anc, f, f(p.host.ctx, anc, null) + delta);
                }
            };
        }
    }
    const r = rectOf(p, id) orelse return Value.undefined_;
    const vh_: f64 = p.viewportOf(p.cur)[1];
    const by: f64 = switch (al[1]) {
        .start => r[1],
        .end => r[1] + r[3] - vh_,
        .center => r[1] + r[3] / 2 - vh_ / 2,
        .nearest => if (r[1] < 0) r[1] else if (r[1] + r[3] > vh_) @min(r[1] + r[3] - vh_, r[1]) else 0,
    };
    if (p.cur != 0 and !p.host.frames) return Value.undefined_;
    const sc0 = p.scrollOf(p.cur);
    if (p.host.scroll) |f| f(p.host.ctx, sc0[0], sc0[1] + by);
    return Value.undefined_;
}

/// Whether an element's `overflow` on an axis (0 across, 1 down) makes
/// it a scroll container a script may move (`hidden`, `scroll`, `auto`).
fn scrollsAxis(p: *Page, id: NodeId, axis: u1) bool {
    const f = p.host.computed orelse return false;
    var buf: [64]u8 = undefined;
    const v = f(p.host.ctx, id, if (axis == 0) "overflow-x" else "overflow-y", &buf) orelse return false;
    return std.mem.eql(u8, v, "hidden") or std.mem.eql(u8, v, "scroll") or std.mem.eql(u8, v, "auto");
}

// ------------------------------------------------------------ requests

/// A request's URL resolved against the document, and the document's
/// origin when the request crosses it ("" when same-origin).
const Resolved = struct { url: []const u8, origin: []const u8 };

fn resolveRequest(p: *Page, raw: []const u8, a: std.mem.Allocator) ?Resolved {
    const base = url.parse(a, p.docUrlOf(p.realmDocument()), null) catch return null;
    const u = url.parse(a, raw, &base) catch return null;
    const o1 = base.origin(a) catch return null;
    const o2 = u.origin(a) catch return null;
    if (std.mem.eql(u8, o1, "null")) return null;
    return .{ .url = u.href(a) catch return null, .origin = if (std.mem.eql(u8, o1, o2)) "" else o1 };
}

/// The absolute URL of a request, resolved against the document, when
/// it is same-origin; null otherwise.
fn sameOriginUrl(p: *Page, raw: []const u8, a: std.mem.Allocator) ?[]const u8 {
    const base = url.parse(a, p.docUrlOf(p.realmDocument()), null) catch return null;
    const u = url.parse(a, raw, &base) catch return null;
    const o1 = base.origin(a) catch return null;
    const o2 = u.origin(a) catch return null;
    if (std.mem.eql(u8, o1, "null") or !std.mem.eql(u8, o1, o2)) return null;
    return u.href(a) catch null;
}

fn rejectedPromise(vm: *Vm, kind: js.vm.ErrorKind, msg: []const u8) Error!Value {
    const cap = try js.builtins.promise.newCapability(vm, vm.intrinsics.promise_ctor.asValue());
    const err = try vm.newError(kind, msg);
    _ = try vm.call(cap.reject, Value.undefined_, &.{err.asValue()});
    return cap.promise;
}

const Request = struct { url: []const u8, post: bool, body: []const u8, origin: []const u8 = "" };

/// `fetch`'s and XHR's arguments read: the URL (resolved, same-origin),
/// the method, the body.
fn readRequest(vm: *Vm, url_v: Value, method_v: Value, body_v: Value, a: std.mem.Allocator) Error!union(enum) { ok: Request, bad: []const u8 } {
    const p = pageOf(vm);
    var raw_url: []const u8 = "";
    if (url_v.isObject()) {
        const uo = Vm.asObject(url_v);
        const inner = try vm.get(uo, .{ .atom = try vm.atom("url") }, url_v);
        raw_url = try strArg(vm, if (inner.isUndefined()) url_v else inner, a);
    } else raw_url = try strArg(vm, url_v, a);
    const r = resolveRequest(p, raw_url, a) orelse return .{ .bad = "not a URL a page can request" };
    var post = false;
    if (!method_v.isNullish()) {
        const m = try strArg(vm, method_v, a);
        if (std.ascii.eqlIgnoreCase(m, "POST")) post = true else if (!std.ascii.eqlIgnoreCase(m, "GET") and !std.ascii.eqlIgnoreCase(m, "HEAD")) return .{ .bad = "only GET and POST are allowed from a page yet" };
    }
    var body: []const u8 = "";
    if (!body_v.isNullish()) body = try strArg(vm, body_v, a);
    return .{ .ok = .{ .url = r.url, .post = post, .body = body, .origin = r.origin } };
}

fn doRequest(p: *Page, req: Request, a: std.mem.Allocator, out: *Response) bool {
    const f = p.host.request orelse {
        out.refused = "this page has no network";
        return false;
    };
    return f(p.host.ctx, a, req.url, req.post, req.body, req.origin, out);
}


// ------------------------------------------------------------- frames

/// The page's frame slots: 1..14 a frame's document as the host
/// recorded it; 15 a document with none (opaque: a sandbox, a data: URL,
/// a refused navigation, a torn-down frame's left-over code).
const max_frame_slots = 14;
/// How deep frames nest and still load (the page's are 1).
const max_frame_depth = 8;
const no_document_slot: u4 = 15;

/// HTML §7.6.5's sandboxing flags this engine keeps: each refused
/// unless its `allow-` token is there.
pub const Sandbox = struct {
    on: bool = false,
    scripts: bool = false,
    same_origin: bool = false,
    forms: bool = false,
    popups: bool = false,
    top_nav: bool = false,
};

const PendingLoad = struct { doc: u32, id: NodeId };

/// A window's view of another of another origin (`Page.windowFor`).
const XoEntry = struct { viewer: u32, target: u32, proxy: Value, pm: Value = Value.undefined_, loc: Value = Value.undefined_, how: []const u8 = "a window reference" };

/// A window message on its way (`Page.postTo`).
const Message = struct { id: u32, target: u32, source: u32, data: Value, ports: Value, origin: []u8 };

/// A posted window message's turn (`Page.postTo` queued this native).
fn deliverQueuedMessage(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id: u32 = @intCast(nativeData(vm).asInt());
    for (p.messages.items, 0..) |m, i| if (m.id == id) {
        _ = p.messages.orderedRemove(i);
        p.deliverMessage(m);
        break;
    };
    return Value.undefined_;
}

/// A frame's navigation waiting for the loop (`Page.queueFrameNav`).
/// A frame navigation queued for the next turn; `body`: a POST's
/// (form-urlencoded), null for a GET.
const FrameNav = struct { doc: u32, url: []u8, body: ?[]u8 = null };

/// A URL's origin, serialized ("null" when it has none).
fn originText(a: std.mem.Allocator, u_text: []const u8) []const u8 {
    const u = url.parse(a, u_text, null) catch return "null";
    return u.origin(a) catch "null";
}

/// The realm a callback was made in (a timer's, a posted task's).
fn funcRealm(v: Value) ?*js.vm.Realm {
    if (!v.isObject()) return null;
    const o = Vm.asObject(v);
    if (o.class != .function) return null;
    return Vm.functionData(o).realm;
}

/// The document of the window `this` is (a frame's getter is called on
/// its global, by any window that may); null for the global of a frame
/// torn down (its window is closed: no parent, no frames).
fn thisWindowDoc(p: *Page, this: Value) ?u32 {
    if (p.docOfGlobal(this)) |d| return d;
    if (this.isObject()) return null;
    return p.realmDocument();
}

/// `window.closed` (HTML §7.2.2.1): true once the frame was torn down.
fn windowClosed(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return Value.fromBool(thisWindowDoc(pageOf(vm), this) == null);
}

/// `window[k]`: the `k`th of the window's frames.
fn windowIndexGet(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const k: u32 = @intCast(nativeData(vm).asInt());
    const d = thisWindowDoc(p, this) orelse return Value.undefined_;
    const c = p.childFrame(d, k) orelse return Value.undefined_;
    p.xo_how = "a frame index (window[k])";
    return p.windowFor(p.incumbent(), c);
}

/// `window.length`: how many frames the window has.
fn windowLength(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    return Value.fromInt(@intCast(p.childCount(thisWindowDoc(p, this) orelse return Value.fromInt(0))));
}

fn windowParentGet(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const d = thisWindowDoc(p, this) orelse return Value.null_;
    if (d != 0 and p.docs.items[d].gone) return Value.null_;
    p.xo_how = "parent";
    return p.windowFor(p.incumbent(), p.parentDoc(d));
}

fn windowTopGet(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const d = thisWindowDoc(p, this) orelse return Value.null_;
    if (d != 0 and p.docs.items[d].gone) return Value.null_;
    p.xo_how = "top";
    return p.windowFor(p.incumbent(), 0);
}

/// `window.frameElement` (HTML §7.2.4): the frame's element, or null
/// when the caller is not of the element's document's origin.
fn frameElementGet(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const d = thisWindowDoc(p, this) orelse return Value.null_;
    if (d == 0 or d >= p.docs.items.len or p.docs.items[d].gone) return Value.null_;
    const o = p.docs.items[d].owner orelse return Value.null_;
    if (!p.sameOriginDocs(p.incumbent(), o.doc)) return Value.null_;
    const saved = p.cur;
    defer p.switchTo(saved);
    p.switchTo(o.doc);
    return p.wrapValue(o.id);
}

/// `window.postMessage(message, targetOrigin | options, transfer)` on a
/// window of the caller's own origin (the cross-origin one is
/// `xoPostMessage`).
fn windowPostMessage(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const target = p.docOfGlobal(this) orelse p.realmDocument();
    if (args.len == 0) return vm.throwTypeError("Failed to execute 'postMessage' on 'Window': 1 argument required, but only 0 present.");
    return p.postTo(target, p.incumbent(), args);
}

fn xoPostMessage(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const target: u32 = @intCast(nativeData(vm).asInt());
    if (args.len == 0) return vm.throwTypeError("Failed to execute 'postMessage' on 'Window': 1 argument required, but only 0 present.");
    return p.postTo(target, p.incumbent(), args);
}

fn xoDenied(vm: *Vm, p: *Page, target: u32, what: []const u8) Error {
    // For the log (not the message a script sees, which is the one
    // browsers give): the member, the window as the viewer stands to it,
    // how the script reached it, and where it was read.
    const viewer = p.realmDocument();
    var how: []const u8 = "a window reference";
    for (p.xo.items) |e| if (e.viewer == viewer and e.target == target) {
        how = e.how;
    };
    const rel: []const u8 = if (target == 0) "the top window" else if (viewer < p.docs.items.len and p.parentDoc(viewer) == target) "its parent" else if (p.parentDoc(target) == viewer) "a frame of its own" else "another frame";
    var site_buf: [300]u8 = undefined;
    var site: []const u8 = "";
    // The page's own code that read it: the innermost frame that is not
    // the engine's prelude (the cross-origin proxy's trap is).
    // When the engine's own code made the read for the page (a prelude
    // function under the trap), that is said too.
    var fi = vm.frames.items.len;
    var skipped: usize = 0;
    var engine_buf: [300]u8 = undefined;
    var engine_site: []const u8 = "";
    while (fi > 0) {
        fi -= 1;
        const f = vm.frames.items[fi];
        const src = f.code.data.source orelse continue;
        if (std.mem.indexOf(u8, src.name, "prelude") != null) {
            skipped += 1;
            if (skipped == 2) engine_site = Page.siteText(f.code, f.code.data.posOf(f.pc), &engine_buf) orelse "";
            continue;
        }
        site = Page.siteText(f.code, f.code.data.posOf(f.pc), &site_buf) orelse "";
        break;
    }
    const detail = std.fmt.bufPrint(&p.xo_detail, "the read was '{s}' of {s} (document {d}, cross-origin); the Window was reached as: {s}{s}{s}{s}", .{ what, rel, target, how, site, if (engine_site.len > 0) "; through the engine's own code" else "", engine_site }) catch "";
    p.xo_detail_len = detail.len;
    var b: [400]u8 = undefined;
    const msg = std.fmt.bufPrint(&b, "Blocked a frame with origin \"{s}\" from accessing a cross-origin frame ({s} of a window of \"{s}\").", .{ p.originOf(p.realmDocument()), what, p.originOf(target) }) catch "Blocked a frame from accessing a cross-origin frame.";
    return throwDom(vm, .SecurityError, msg);
}

/// The cross-origin WindowProxy's [[Get]], [[HasProperty]] and
/// [[GetOwnProperty]] (HTML §7.2.3.3 CrossOriginGetOwnPropertyHelper and
/// CrossOriginPropertyFallback), called by the proxy the viewer's realm
/// made (`__xoMake` in the prelude): `__xoGet(target, key, proxy, mode)`,
/// mode 0 get, 1 has. The checks are here, not in the proxy: a script
/// that reached this native directly is held to the same rules, the
/// viewer being the realm that called it.
fn xoGet(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const target: u32 = @intFromFloat(std.math.clamp(try vm.toIntegerOrInfinity(arg(args, 0)), 0, 4096));
    const key = arg(args, 1);
    const proxy = arg(args, 2);
    const has = vm.toBoolean(arg(args, 3));
    const viewer = p.realmDocument();
    if (target >= p.docs.items.len) return Value.undefined_;
    const gone = target != 0 and (p.docs.items[target].gone or p.docs.items[target].realm == null);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name: []const u8 = if (key.isString()) try strArg(vm, key, sc.a()) else "";
    if (gone) {
        if (std.mem.eql(u8, name, "closed")) return if (has) Value.true_ else Value.true_;
        return if (has) Value.false_ else Value.undefined_;
    }
    if (p.sameOriginDocs(viewer, target)) {
        const real = try p.viewOf(target);
        const k = try vm.toPropertyKey(key);
        if (has) return Value.fromBool(try vm.hasProperty(Vm.asObject(real), k));
        return vm.get(Vm.asObject(real), k, real);
    }
    if (key.isSymbol()) {
        // `then`, @@toStringTag, @@hasInstance, @@isConcatSpreadable read
        // as undefined (CrossOriginPropertyFallback); others are denied.
        const sym = js.vm.Vm.asSymbol(key);
        if (sym == vm.symbols.to_string_tag or sym == vm.symbols.has_instance or sym == vm.symbols.is_concat_spreadable) return if (has) Value.false_ else Value.undefined_;
        return xoDenied(vm, p, target, "a symbol property");
    }
    const entry: *XoEntry = blk: {
        for (p.xo.items) |*e| if (e.viewer == viewer and e.target == target) break :blk e;
        return xoDenied(vm, p, target, name);
    };
    const safe = [_][]const u8{ "window", "self", "frames", "top", "parent", "opener", "closed", "length", "postMessage", "close", "focus", "blur", "location" };
    for (safe) |s| if (std.mem.eql(u8, s, name)) {
        if (has) return Value.true_;
        if (std.mem.eql(u8, name, "window") or std.mem.eql(u8, name, "self") or std.mem.eql(u8, name, "frames")) return proxy;
        if (std.mem.eql(u8, name, "top")) {
            p.xo_how = "top (of another cross-origin window)";
            return p.windowFor(viewer, 0);
        }
        if (std.mem.eql(u8, name, "parent")) {
            p.xo_how = "parent (of another cross-origin window)";
            return p.windowFor(viewer, p.parentDoc(target));
        }
        if (std.mem.eql(u8, name, "opener")) return Value.null_;
        if (std.mem.eql(u8, name, "closed")) return Value.false_;
        if (std.mem.eql(u8, name, "length")) return Value.fromInt(@intCast(p.childCount(target)));
        if (std.mem.eql(u8, name, "postMessage")) {
            if (!entry.pm.isObject()) entry.pm = (try vm.newNative("postMessage", 1, xoPostMessage, Value.fromInt(@intCast(target)))).asValue();
            return entry.pm;
        }
        if (std.mem.eql(u8, name, "location")) {
            if (!entry.loc.isObject()) entry.loc = (try xoLocation(vm, target)).asValue();
            return entry.loc;
        }
        return (try vm.newNative(name, 0, noopNative, Value.undefined_)).asValue();
    };
    if (name.len > 0 and name.len < 6 and std.ascii.isDigit(name[0])) if (std.fmt.parseInt(u32, name, 10)) |k| {
        const c = p.childFrame(target, k) orelse return if (has) Value.false_ else Value.undefined_;
        if (has) return Value.true_;
        p.xo_how = "a frame index of another cross-origin window";
        return p.windowFor(viewer, c);
    } else |_| {};
    if (std.mem.eql(u8, name, "then")) return if (has) Value.false_ else Value.undefined_;
    return xoDenied(vm, p, target, name);
}

/// The cross-origin WindowProxy's [[Set]]: only `location` (a
/// navigation of the frame); `__xoSet(target, key, value)`.
fn xoSet(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const target: u32 = @intFromFloat(std.math.clamp(try vm.toIntegerOrInfinity(arg(args, 0)), 0, 4096));
    const key = arg(args, 1);
    const viewer = p.realmDocument();
    if (target >= p.docs.items.len) return Value.false_;
    if (p.sameOriginDocs(viewer, target) and !(target != 0 and p.docs.items[target].gone)) {
        const real = try p.viewOf(target);
        if (!real.isObject()) return Value.false_;
        return Value.fromBool(try vm.set(Vm.asObject(real), try vm.toPropertyKey(key), arg(args, 2), real));
    }
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name: []const u8 = if (key.isString()) try strArg(vm, key, sc.a()) else "";
    if (std.mem.eql(u8, name, "location")) {
        try p.navigateOther(viewer, target, try strArg(vm, arg(args, 2), sc.a()));
        return Value.true_;
    }
    return xoDenied(vm, p, target, name);
}

/// `__xoDeny(target, what)`: a defineProperty, deleteProperty or the
/// like on a cross-origin window.
fn xoDeny(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const target: u32 = @intFromFloat(std.math.clamp(try vm.toIntegerOrInfinity(arg(args, 0)), 0, 4096));
    if (target < p.docs.items.len and p.sameOriginDocs(p.realmDocument(), target)) return Value.true_;
    return xoDenied(vm, p, target, "defining or deleting a property");
}

/// The cross-origin window's own keys (HTML §7.2.3.6
/// CrossOriginOwnPropertyKeys): the safe names and its frames' indices.
fn xoKeys(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const target: u32 = @intFromFloat(std.math.clamp(try vm.toIntegerOrInfinity(arg(args, 0)), 0, 4096));
    var list: [32]Value = undefined;
    var n: usize = 0;
    if (target < p.docs.items.len) {
        const c = @min(p.childCount(target), 16);
        var k: u32 = 0;
        while (k < c) : (k += 1) {
            var b: [8]u8 = undefined;
            list[n] = try vm.str(std.fmt.bufPrint(&b, "{d}", .{k}) catch "0");
            n += 1;
        }
    }
    for ([_][]const u8{ "window", "self", "location", "close", "closed", "focus", "blur", "frames", "length", "top", "opener", "parent", "postMessage" }) |s| {
        list[n] = try vm.str(s);
        n += 1;
    }
    return (try vm.arrayFromList(list[0..n])).asValue();
}

/// A cross-origin window's `location` (HTML §7.10.5's cross-origin
/// Location: `href` may be set, never read; `replace` may be called).
fn xoLocation(vm: *Vm, target: u32) Error!*Object {
    const o = try vm.newObject();
    const data = Value.fromInt(@intCast(target));
    const g = try vm.newNative("get href", 0, xoLocGetHref, data);
    const s = try vm.newNative("set href", 1, xoLocSetHref, data);
    try vm.defineAccessor(o, .{ .atom = try vm.atom("href") }, g, s, .{ .enumerable = false, .configurable = false });
    const r = try vm.newNative("replace", 1, xoLocSetHref, data);
    try vm.defineValue(o, "replace", r.asValue(), .frozen);
    o.extensible = false;
    return o;
}

fn xoLocGetHref(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    return xoDenied(vm, p, @intCast(nativeData(vm).asInt()), "location.href");
}

fn xoLocSetHref(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    try p.navigateOther(p.realmDocument(), @intCast(nativeData(vm).asInt()), try strArg(vm, arg(args, 0), sc.a()));
    return Value.undefined_;
}

/// `document.referrer` (HTML §3.1.3): the frame's, as its navigation
/// set it by the referrer policy; the page's own as the host said.
fn getReferrer(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    return jsStr(vm, if (p.cur == 0) p.referrer else p.docs.items[p.cur].referrer);
}

/// `document.domain` (HTML §7.1.2): the origin's host, or "" for an
/// opaque one. Setting it changes nothing here: documents are
/// origin-keyed, as Chrome has made them by default (2023); a value that
/// is not the host or a registrable suffix of it is a SecurityError.
fn getDomain(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    const o = p.originOf(p.cur);
    const sep = std.mem.indexOf(u8, o, "://") orelse return jsStr(vm, "");
    var host = o[sep + 3 ..];
    if (host.len > 0 and host[0] == '[') {
        if (std.mem.indexOfScalar(u8, host, ']')) |i| host = host[0 .. i + 1];
    } else if (std.mem.lastIndexOfScalar(u8, host, ':')) |i| host = host[0..i];
    return jsStr(vm, host);
}

fn setDomain(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    _ = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const want = try strArg(vm, arg(args, 0), sc.a());
    const cur_v = try getDomain(vm, this, &.{}, Value.undefined_);
    const cur = try strArg(vm, cur_v, sc.a());
    const ok = cur.len > 0 and (std.ascii.eqlIgnoreCase(want, cur) or (cur.len > want.len + 1 and std.ascii.endsWithIgnoreCase(cur, want) and cur[cur.len - want.len - 1] == '.' and std.mem.indexOfScalar(u8, want, '.') != null));
    if (!ok) return throwDom(vm, .SecurityError, "document.domain: not the document's host or a suffix of it");
    return Value.undefined_;
}

/// A DOMStringList's `item(i)` over an array.
fn stringListItem(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    if (!this.isObject()) return Value.null_;
    const i = try vm.toIntegerOrInfinity(arg(args, 0));
    if (i < 0 or i > 1e6) return Value.null_;
    const v = try vm.get(Vm.asObject(this), .{ .index = @intFromFloat(i) }, this);
    return if (v.isUndefined()) Value.null_ else v;
}

fn stringListContains(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    if (!this.isObject()) return Value.false_;
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const want = try strArg(vm, arg(args, 0), sc.a());
    const n = Vm.arrayLength(Vm.asObject(this));
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const v = try vm.get(Vm.asObject(this), .{ .index = i }, this);
        if (v.isString() and std.mem.eql(u8, try strArg(vm, v, sc.a()), want)) return Value.true_;
    }
    return Value.false_;
}

/// Assigning `window.length` replaces it (a [Replaceable] attribute): a
/// script's own global `length` keeps its value.
fn windowLengthSet(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    if (this.isObject()) try vm.defineValue(Vm.asObject(this), "length", arg(args, 0), .default);
    return Value.undefined_;
}

/// A native that closes over a string: `text()` and `json()` on a
/// Response read their body from the function's data slot.
fn nativeData(vm: *Vm) Value {
    const fo = vm.current_native orelse return Value.undefined_;
    return Vm.functionData(fo).data;
}

fn statusText(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        301 => "Moved Permanently",
        302 => "Found",
        304 => "Not Modified",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        500 => "Internal Server Error",
        else => "",
    };
}

/// What came back, for the prelude's `fetch` to make a Response of:
/// status, the final URL, whether a redirect led there, the content
/// type, and the body as a byte string (one unit per byte; `__utf8`
/// decodes it, `__u8` makes it a Uint8Array).
fn responseRecord(vm: *Vm, asked: []const u8, r: *const Response) Error!Value {
    const o = try vm.newObject();
    const mark = vm.heap.tempMark();
    defer vm.heap.tempRelease(mark);
    vm.heap.tempPush(o.cell());
    try vm.defineValue(o, "status", Value.fromInt(r.status), .default);
    try vm.defineValue(o, "statusText", try vm.str(statusText(r.status)), .default);
    try vm.defineValue(o, "url", try vm.str(r.url), .default);
    try vm.defineValue(o, "redirected", Value.fromBool(r.url.len > 0 and !std.mem.eql(u8, r.url, asked)), .default);
    try vm.defineValue(o, "type", try vm.str(r.content_type), .default);
    try vm.defineValue(o, "bytes", Value.fromCell((try vm.strings.fromLatin1(r.body)).cell()), .default);
    return o.asValue();
}

/// `fetch(url, { method, body })`: the whole resource through the host,
/// same-origin, as a promise of a Response. The page waits on the
/// host while it comes (one resource at a time is what the page's
/// channel carries), so a slow server is a slow script — the price of
/// a page with one capability, paid once per request.
fn fetchNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const req = switch (try readRequest(vm, arg(args, 0), arg(args, 1), arg(args, 2), sc.a())) {
        .ok => |r| r,
        .bad => |why| return vm.throwTypeError(why),
    };
    var out: Response = .{};
    if (!doRequest(p, req, sc.a(), &out)) return vm.throwTypeErrorFmt("Failed to fetch: {s}", .{out.refused});
    return responseRecord(vm, req.url, &out);
}

/// `__netStart(url, method, body, flags)`: a script's request started
/// without waiting (Fetch §4.1 "main fetch" runs in parallel with the
/// script; here, at the page's host): its id, or -1 when the host makes
/// requests whole (the caller then goes through `__fetch`). `flags` bit
/// 0 `keepalive`, bit 1 a beacon (no answer taken).
fn netStartNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const start = p.host.start orelse return Value.fromInt(-1);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const req = switch (try readRequest(vm, arg(args, 0), arg(args, 1), arg(args, 2), sc.a())) {
        .ok => |r| r,
        .bad => |why| return vm.throwTypeError(why),
    };
    const f = arg(args, 3);
    const flags: i32 = if (f.isNumber()) @intFromFloat(f.asNumber()) else 0;
    const headers = if (arg(args, 4).isString()) try strArg(vm, arg(args, 4), sc.a()) else "";
    // Bits 2 and 3: `credentials: 'omit'` and `'include'` (or an XHR's
    // `withCredentials`).
    const creds: Creds = if (flags & 4 != 0) .omit else if (flags & 8 != 0) .include else .same_origin;
    // Bit 4: `mode: "no-cors"` (a cross-origin answer comes opaque).
    const id = start(p.host.ctx, req.url, req.post, req.body, req.origin, headers, flags & 1 != 0, flags & 2 != 0, creds, flags & 16 != 0) orelse return Value.fromInt(-1);
    // Its answer goes to the realm that asked (a frame's `fetch` is the
    // frame's: HTML §8.1.3.4's relevant settings object of the `fetch`
    // called), not to whichever realm the loop happens to be in. A
    // beacon's answer goes nowhere.
    if (flags & 2 == 0) p.net_realms.put(p.a, id, p.realmDocument()) catch {};
    return Value.fromInt(@intCast(id));
}

fn netIdArg(v: Value) ?u32 {
    if (!v.isNumber()) return null;
    const n = v.asNumber();
    if (!(n >= 0 and n < 1 << 24)) return null;
    return @intFromFloat(n);
}

fn netAbortNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = netIdArg(arg(args, 0)) orelse return Value.undefined_;
    if (p.host.abort) |f| f(p.host.ctx, id);
    return Value.undefined_;
}

/// A synchronous XMLHttpRequest's wait (XHR §3.5.6 step 12): the page
/// takes this request alone, to its end, inside the script. Deprecated,
/// and said once a page.
fn netWaitNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = netIdArg(arg(args, 0)) orelse return Value.undefined_;
    if (!p.sync_xhr_said) {
        p.sync_xhr_said = true;
        p.log(.warn, "script: the page used a synchronous XMLHttpRequest: the page waits for its answer, input too");
    }
    if (p.host.wait) |f| f(p.host.ctx, id);
    return Value.undefined_;
}

fn netNoteNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = netIdArg(arg(args, 0)) orelse return Value.undefined_;
    const f = p.host.note orelse return Value.undefined_;
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const what = try strArg(vm, arg(args, 1), sc.a());
    f(p.host.ctx, id, what);
    return Value.undefined_;
}

/// What the host delivers of a script's request (`Page.netDeliver`).
pub const NetDelivery = union(enum) {
    /// `headers`: the answer's headers the host lets the script read,
    /// "name: value" lines (`netqueue.exposedHeaders`).
    head: struct { status: u16, url: []const u8, ct: []const u8, redirected: bool, headers: []const u8 = "", @"opaque": bool = false },
    chunk: []const u8,
    /// The end: null when the body is all in, else why it failed.
    end: ?[]const u8,
};

// ------------------------------------------------------- CSSStyleSheet

fn isSheetElement(p: *Page, id: NodeId) bool {
    if (p.doc.isHtml(id, "style")) return true;
    if (!p.doc.isHtml(id, "link")) return false;
    const rel = p.doc.getAttr(id, "rel") orelse return false;
    var it = std.mem.tokenizeAny(u8, rel, " \t\r\n");
    while (it.next()) |tok| if (std.ascii.eqlIgnoreCase(tok, "stylesheet")) return true;
    return false;
}

fn sheetObject(p: *Page, id: NodeId) Error!Value {
    const vm = p.vm;
    const o = try vm.objects.create(p.protosOf()[I.sheet].asValue(), .dom, @sizeOf(Slot));
    o.internal(Slot).* = .{ .kind = slot_sheet, .id = id, .doc = p.cur };
    return o.asValue();
}

/// `document.styleSheets`: the `<style>` and `<link rel=stylesheet>`
/// elements, in document order (a snapshot, as the other lists are).
fn getStyleSheets(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    _ = try thisNode(vm, this);
    const arr = try vm.newArray(0);
    const mark = vm.heap.tempMark();
    defer vm.heap.tempRelease(mark);
    vm.heap.tempPush(arr.cell());
    var w = p.doc.walk(dom.document_id);
    while (w.next()) |id| if (p.doc.get(id).kind == .element and isSheetElement(p, id)) try vm.arrayPush(arr, try sheetObject(p, id));
    return arr.asValue();
}

fn thisSheet(vm: *Vm, this: Value) Error!NodeId {
    if (this.isObject()) {
        const o = Vm.asObject(this);
        if (o.class == .dom and o.internal(Slot).kind == slot_sheet) {
            pageOf(vm).switchTo(o.internal(Slot).doc);
            return o.internal(Slot).id;
        }
    }
    return vm.throwTypeError("Illegal invocation (wrong receiver for thisSheet)");
}

/// Whether the sheet `this` names is a constructed one (no element).
fn isConstructedSheet(this: Value) bool {
    return Vm.asObject(this).internal(Slot).flags & sheet_constructed != 0;
}

fn sheetHref(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisSheet(vm, this);
    if (isConstructedSheet(this)) return Value.null_;
    if (!p.doc.isHtml(id, "link")) return Value.null_;
    const raw = p.doc.getAttr(id, "href") orelse return Value.null_;
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const base = url.parse(sc.a(), p.nodeBase(), null) catch null;
    const u = url.parse(sc.a(), raw, if (base) |*b| b else null) catch return jsStr(vm, raw);
    return jsStr(vm, try u.href(sc.a()));
}

fn sheetOwnerNode(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisSheet(vm, this);
    if (isConstructedSheet(this)) return Value.null_;
    return p.wrapValue(id);
}

fn sheetType(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    _ = try thisSheet(vm, this);
    return jsStr(vm, "text/css");
}

fn sheetMedia(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisSheet(vm, this);
    if (isConstructedSheet(this)) return jsStr(vm, "");
    return jsStr(vm, p.doc.getAttr(id, "media") orelse "");
}

fn sheetTitle(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisSheet(vm, this);
    if (isConstructedSheet(this)) return Value.null_;
    if (p.doc.getAttr(id, "title")) |t| return jsStr(vm, t);
    return Value.null_;
}

fn sheetDisabled(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisSheet(vm, this);
    if (isConstructedSheet(this)) return Value.false_;
    return Value.fromBool(p.doc.hasAttr(id, "disabled"));
}

fn sheetSetDisabled(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisSheet(vm, this);
    if (isConstructedSheet(this)) return Value.undefined_;
    if (vm.toBoolean(arg(args, 0))) try p.setAttr(id, "disabled", "") else p.removeAttr(id, "disabled");
    return Value.undefined_;
}

/// A `<style>`'s text (a `<link>`'s is the page's, not here), or a
/// constructed sheet's.
fn sheetText(p: *Page, id: NodeId, a: std.mem.Allocator) Error![]const u8 {
    if (id & sheet_constructed != 0) return constructedText(p, id & ~sheet_constructed) orelse "";
    if (!p.doc.isHtml(id, "style")) return "";
    return p.doc.textContent(id, a);
}

/// The rules of a sheet's text, as plain rule objects (a snapshot).
fn rulesOf(vm: *Vm, text: []const u8, a: std.mem.Allocator) Error!Value {
    const arr = try vm.newArray(0);
    const mark = vm.heap.tempMark();
    defer vm.heap.tempRelease(mark);
    vm.heap.tempPush(arr.cell());
    var parser = css.Parser.init(a, text, false) catch return error.OutOfMemory;
    const rules = parser.parseStylesheet() catch return error.OutOfMemory;
    for (rules) |r| {
        const o = try vm.newObject();
        try vm.arrayPush(arr, o.asValue());
        switch (r) {
            .err => continue,
            .qualified => |q| {
                const sel = css.valuesText(a, q.prelude) catch return error.OutOfMemory;
                const block = css.valuesText(a, q.block) catch return error.OutOfMemory;
                try vm.defineValue(o, "type", Value.fromInt(1), .default);
                try vm.defineValue(o, "selectorText", try vm.str(sel), .default);
                try vm.defineValue(o, "cssText", try vm.str(try std.fmt.allocPrint(a, "{s} {{ {s} }}", .{ sel, block })), .default);
                const style = try vm.newObject();
                try vm.defineValue(style, "cssText", try vm.str(block), .default);
                try vm.defineValue(o, "style", style.asValue(), .default);
            },
            .at => |at| {
                const prelude = css.valuesText(a, at.prelude) catch return error.OutOfMemory;
                const kind: i32 = if (std.ascii.eqlIgnoreCase(at.name, "media")) 4 else if (std.ascii.eqlIgnoreCase(at.name, "import")) 3 else if (std.ascii.eqlIgnoreCase(at.name, "font-face")) 5 else if (std.ascii.eqlIgnoreCase(at.name, "keyframes")) 7 else if (std.ascii.eqlIgnoreCase(at.name, "supports")) 12 else 0;
                try vm.defineValue(o, "type", Value.fromInt(kind), .default);
                const body = if (at.block) |b| (css.valuesText(a, b) catch return error.OutOfMemory) else null;
                const rule_text = if (body) |b| try std.fmt.allocPrint(a, "@{s} {s} {{ {s} }}", .{ at.name, prelude, b }) else try std.fmt.allocPrint(a, "@{s} {s};", .{ at.name, prelude });
                try vm.defineValue(o, "cssText", try vm.str(rule_text), .default);
                try vm.defineValue(o, "conditionText", try vm.str(prelude), .default);
            },
        }
    }
    return arr.asValue();
}

fn sheetRules(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var id = try thisSheet(vm, this);
    if (isConstructedSheet(this)) id |= sheet_constructed;
    var sc = Scratch.init(vm);
    defer sc.deinit();
    return rulesOf(vm, try sheetText(p, id, sc.a()), sc.a());
}

/// The sheet's rules as text again, one per line, with `text` put in at
/// `index` (or a rule taken out): a `<style>`'s content rewritten.
fn rewriteSheet(vm: *Vm, id: NodeId, insert: ?[]const u8, index: usize, remove: bool) Error!void {
    const p = pageOf(vm);
    if (id & sheet_constructed == 0 and !p.doc.isHtml(id, "style")) return throwDom(vm, .NotAllowedError, "only a <style> sheet can be changed here");
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const a = sc.a();
    const text = try sheetText(p, id, a);
    var parser = css.Parser.init(a, text, false) catch return error.OutOfMemory;
    const rules = parser.parseStylesheet() catch return error.OutOfMemory;
    var texts: std.ArrayList([]const u8) = .empty;
    for (rules) |r| switch (r) {
        .err => {},
        .qualified => |q| try texts.append(a, try std.fmt.allocPrint(a, "{s} {{ {s} }}", .{ css.valuesText(a, q.prelude) catch return error.OutOfMemory, css.valuesText(a, q.block) catch return error.OutOfMemory })),
        .at => |at| {
            const prelude = css.valuesText(a, at.prelude) catch return error.OutOfMemory;
            if (at.block) |b| try texts.append(a, try std.fmt.allocPrint(a, "@{s} {s} {{ {s} }}", .{ at.name, prelude, css.valuesText(a, b) catch return error.OutOfMemory })) else try texts.append(a, try std.fmt.allocPrint(a, "@{s} {s};", .{ at.name, prelude }));
        },
    };
    if (index > texts.items.len) return vm.throwError(.RangeError, "IndexSizeError: the index is past the rules");
    if (remove) {
        if (index == texts.items.len) return vm.throwError(.RangeError, "IndexSizeError: no rule at the index");
        _ = texts.orderedRemove(index);
    }
    if (insert) |t| try texts.insert(a, index, t);
    var out: std.ArrayList(u8) = .empty;
    for (texts.items) |t| {
        try out.appendSlice(a, t);
        try out.append(a, '\n');
    }
    if (id & sheet_constructed != 0) {
        const k = id & ~sheet_constructed;
        if (k >= p.doc.constructed.items.len) return;
        if (p.doc.constructed.items[k]) |old| p.doc.a.free(old);
        p.doc.constructed.items[k] = try p.doc.a.dupe(u8, out.items);
        p.touchAt(.sheet, dom.document_id, "rule");
        p.markSheets();
        return;
    }
    // The element's one text node takes the new text in place: a rule
    // inserted a thousand times over (a CSS-in-JS library's habit) costs
    // the sheet's size once, not a new node and text each time.
    const first = p.doc.get(id).first_child;
    if (first != null and p.doc.get(first.?).kind == .text and p.doc.get(first.?).next == null) {
        const n = p.doc.node(first.?);
        n.text.clearRetainingCapacity();
        try n.text.appendSlice(p.doc.a, out.items);
    } else {
        while (p.doc.get(id).first_child) |c| p.doc.detach(c);
        p.doc.appendChild(id, try p.doc.createText(out.items));
    }
    p.touchAt(.sheet, id, "rule");
    p.markSheets();
}

fn sheetInsertRule(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    var id = try thisSheet(vm, this);
    if (isConstructedSheet(this)) id |= sheet_constructed;
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const text = try strArg(vm, arg(args, 0), sc.a());
    const idx = if (arg(args, 1).isUndefined()) 0 else try vm.toIntegerOrInfinity(arg(args, 1));
    if (idx < 0 or idx > 1e6) return vm.throwError(.RangeError, "IndexSizeError: the index is past the rules");
    try rewriteSheet(vm, id, text, @intFromFloat(idx), false);
    return Value.fromF64(idx);
}

fn sheetDeleteRule(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    var id = try thisSheet(vm, this);
    if (isConstructedSheet(this)) id |= sheet_constructed;
    const idx = try vm.toIntegerOrInfinity(arg(args, 0));
    if (idx < 0 or idx > 1e6) return vm.throwError(.RangeError, "IndexSizeError: the index is past the rules");
    try rewriteSheet(vm, id, null, @intFromFloat(idx), true);
    return Value.undefined_;
}

/// Wraps `localStorage` and `sessionStorage` in Proxies so a name is
/// an item: `s.foo`, `s.foo = 1`, `delete s.foo`, `'foo' in s`,
/// `Object.keys(s)`. The interface's own members still win.
const named_storage_source =
    \\(function () {
    \\  function wrap(store) {
    \\    var own = function (k) { return typeof k === 'symbol' || k in Storage.prototype; };
    \\    return new Proxy(store, {
    \\      get: function (t, k) { if (own(k)) { var v = t[k]; return typeof v === 'function' ? v.bind(t) : v; } var r = t.getItem(String(k)); return r === null ? undefined : r; },
    \\      set: function (t, k, v) { if (own(k)) { t[k] = v; return true; } t.setItem(String(k), String(v)); return true; },
    \\      has: function (t, k) { return own(k) || t.getItem(String(k)) !== null; },
    \\      deleteProperty: function (t, k) { if (!own(k)) t.removeItem(String(k)); return true; },
    \\      ownKeys: function (t) { var ks = []; for (var i = 0; i < t.length; i++) ks.push(t.key(i)); return ks; },
    \\      getOwnPropertyDescriptor: function (t, k) { if (own(k)) return undefined; var v = t.getItem(String(k)); return v === null ? undefined : { value: v, writable: true, enumerable: true, configurable: true }; }
    \\    });
    \\  }
    \\  Object.defineProperty(window, 'localStorage', { value: wrap(window.localStorage), configurable: true, writable: true, enumerable: false });
    \\  Object.defineProperty(window, 'sessionStorage', { value: wrap(window.sessionStorage), configurable: true, writable: true, enumerable: false });
    \\})();
;

/// `sheet.cssRules` is live: a list held across an `insertRule` shows
/// the new rule. The bindings hand back a fresh array per read, so the
/// list a script keeps is a Proxy that re-reads the sheet on every access.
const live_rules_source =
    \\(function () {
    \\  var d = Object.getOwnPropertyDescriptor(CSSStyleSheet.prototype, 'cssRules');
    \\  if (!d || !d.get) return;
    \\  var raw = d.get;
    \\  Object.defineProperty(CSSStyleSheet.prototype, 'cssRules', { configurable: true, enumerable: true, get: function () {
    \\    var sheet = this;
    \\    return new Proxy({}, {
    \\      get: function (t, k) { var r = raw.call(sheet); if (k === 'item') return function (i) { var v = r[i]; return v === undefined ? null : v; }; var v = r[k]; return typeof v === 'function' ? v.bind(r) : v; },
    \\      has: function (t, k) { return k in raw.call(sheet); },
    \\      ownKeys: function () { return Reflect.ownKeys(raw.call(sheet)); },
    \\      getOwnPropertyDescriptor: function (t, k) { var dd = Object.getOwnPropertyDescriptor(raw.call(sheet), k); if (dd) dd.configurable = true; return dd; }
    \\    });
    \\  } });
    \\})();
;

// ------------------------------------------------- the prelude's natives

/// `__urlParse(input, base?)`: the URL's components as the `URL`
/// interface names them, or null when it does not parse. The base is
/// the document's when none is given.
fn urlParseNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const a = sc.a();
    const input = try strArg(vm, arg(args, 0), a);
    const base_v = arg(args, 1);
    // The base: the one given, else the document's (a relative `new
    // URL('x')` throws in browsers; here it resolves, which serves pages
    // better than an error would).
    const base_text = if (base_v.isUndefined()) p.docUrlOf(p.realmDocument()) else try strArg(vm, base_v, a);
    var base = url.parse(a, base_text, null) catch return Value.null_;
    const u = url.parse(a, input, &base) catch return Value.null_;
    const o = try vm.newObject();
    const mark = vm.heap.tempMark();
    defer vm.heap.tempRelease(mark);
    vm.heap.tempPush(o.cell());
    const protocol = try std.fmt.allocPrint(a, "{s}:", .{u.scheme});
    var hostport: []const u8 = "";
    var hostname: []const u8 = "";
    var port: []const u8 = "";
    if (u.host != null) {
        hostport = try u.hostString(a);
        hostname = hostport;
        if (u.port) |pt| {
            port = try std.fmt.allocPrint(a, "{d}", .{pt});
            if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |i| hostname = hostport[0..i];
        }
    }
    var copy = u;
    copy.query = null;
    copy.fragment = null;
    const no_qf = try copy.serialize(a, true);
    const prefix_len = protocol.len + (if (u.host != null) 2 + hostport.len + (if (u.username.len > 0) u.username.len + 1 + (if (u.password.len > 0) u.password.len + 1 else 0) else 0) else 0);
    const pathname = if (no_qf.len >= prefix_len) no_qf[prefix_len..] else "";
    const search = if (u.query) |q| (if (q.len > 0) try std.fmt.allocPrint(a, "?{s}", .{q}) else "") else "";
    const hash = if (u.fragment) |f| (if (f.len > 0) try std.fmt.allocPrint(a, "#{s}", .{f}) else "") else "";
    try vm.defineValue(o, "href", try jsStr(vm, try u.href(a)), .default);
    try vm.defineValue(o, "protocol", try jsStr(vm, protocol), .default);
    try vm.defineValue(o, "username", try jsStr(vm, u.username), .default);
    try vm.defineValue(o, "password", try jsStr(vm, u.password), .default);
    try vm.defineValue(o, "host", try jsStr(vm, hostport), .default);
    try vm.defineValue(o, "hostname", try jsStr(vm, hostname), .default);
    try vm.defineValue(o, "port", try jsStr(vm, port), .default);
    try vm.defineValue(o, "pathname", try jsStr(vm, pathname), .default);
    try vm.defineValue(o, "search", try jsStr(vm, search), .default);
    try vm.defineValue(o, "hash", try jsStr(vm, hash), .default);
    try vm.defineValue(o, "origin", try jsStr(vm, try u.origin(a)), .default);
    return o.asValue();
}

/// The prelude's `__lazy(i)`: compile and run chunk `i` of
/// `script_lazy.zig` in the realm running now and answer its completion
/// value (the chunk's install function). The prelude calls it once per
/// realm, on the first read of a name the chunk defines.
fn lazyNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const i = arg(args, 0);
    if (!i.isInt() or i.asInt() < 0 or i.asInt() >= @typeInfo(lazy.Chunk).@"enum".fields.len) return vm.throwTypeError("__lazy: no such chunk");
    const chunk: lazy.Chunk = @enumFromInt(i.asInt());
    const t0 = p.clockMs();
    const live0 = vm.heap.live_bytes + vm.heap.allocated_since;
    const code = js.compiler.compile(vm.meta, &vm.heap, &vm.strings, lazy.source(chunk), .{ .name = @tagName(chunk) }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return vm.throwError(.SyntaxError, js.compiler.last_error),
    };
    const v = try js.interp.runScript(vm, code, vm.global.asValue(), null, null, Value.undefined_);
    if (p.verbose or p.host.clock != null) p.logf(.log, "script: the {s} chunk installed on first use: {d} ms, {d} KB", .{ @tagName(chunk), p.clockMs() -| t0, ((vm.heap.live_bytes + vm.heap.allocated_since) -| live0) / 1024 });
    return v;
}

/// `CSS.supports` (CSS Conditional 3 §8.1): one argument is a condition
/// (`(display: grid) and selector(a > b)`), two a property and a value;
/// either is answered by what the style parser keeps.
fn cssSupportsNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const first = try strArg(vm, arg(args, 0), sc.a());
    if (args.len >= 2) return Value.fromBool(stylelib.supportsPropertyValue(sc.a(), first, try strArg(vm, args[1], sc.a())));
    return Value.fromBool(stylelib.supportsCondition(sc.a(), first));
}

/// The bytes a Uint8Array (or any typed array) views, in place.
fn viewBytes(vm: *Vm, v: Value) Error![]const u8 {
    const ta = js.builtins.typedarray;
    const ab = js.builtins.arraybuffer;
    if (!ta.isTypedArray(v)) return vm.throwTypeError("expected a Uint8Array");
    const d = ta.data(Vm.asObject(v));
    if (!d.buffer.isObject()) return vm.throwTypeError("a detached buffer");
    const buf = Vm.asObject(d.buffer);
    if (ab.isDetached(buf)) return vm.throwTypeError("a detached buffer");
    const all = ab.bytes(buf);
    const n = ta.length(d) * ta.elemSize(d.kind);
    if (d.byte_offset + n > all.len) return vm.throwTypeError("a view out of bounds");
    return all[@intCast(d.byte_offset)..][0..@intCast(n)];
}

fn flateContainer(vm: *Vm, v: Value) Error!std.compress.flate.Container {
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const f = try strArg(vm, v, sc.a());
    if (std.mem.eql(u8, f, "gzip")) return .gzip;
    if (std.mem.eql(u8, f, "deflate")) return .zlib;
    if (std.mem.eql(u8, f, "deflate-raw")) return .raw;
    return vm.throwTypeError("Unsupported compression format: must be gzip, deflate or deflate-raw");
}

/// DecompressionStream's native (Compression §5): the whole input in, the
/// whole output out as a byte string (`__flate(bytes, format)`; the
/// prelude makes it a Uint8Array) — std's inflate, the one the page's
/// PNG and WOFF decoders already carry. Compressing is not built: the
/// deflater is 80 KB of code the page image has no room for (its stage
/// is 5 MB), so CompressionStream is absent. Output is bounded at 16 MB,
/// the most a fetched body can be.
fn flateNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const flate = std.compress.flate;
    const input = try viewBytes(vm, arg(args, 0));
    const container = try flateContainer(vm, arg(args, 1));
    const a = vm.meta;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const limit: usize = 16 << 20;
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var in: std.Io.Reader = .fixed(input);
    var dc = flate.Decompress.init(&in, container, window);
    _ = dc.reader.streamRemaining(&out.writer) catch |e| switch (e) {
        error.WriteFailed => return error.OutOfMemory,
        error.ReadFailed => return vm.throwTypeError("The compressed data was not valid"),
    };
    if (out.written().len > limit) return vm.throwRangeError("decompressed data too large");
    return Value.fromCell((try vm.strings.fromLatin1(out.written())).cell());
}

/// The bytes of a binary string (one byte per unit, as `__fetch` gives a
/// body) or of a typed array.
fn bytesArg(vm: *Vm, v: Value) Error![]const u8 {
    if (v.isString()) {
        const s = try vm.strings.flatten(Vm.asString(v));
        return s.latin1() orelse vm.throwTypeError("not a byte string");
    }
    return viewBytes(vm, v);
}

/// `__utf8(bytes, fatal)`: UTF-8 decoded (Encoding §4: a malformed
/// sequence is U+FFFD, or with `fatal` the answer is null).
fn utf8Native(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const b = try bytesArg(vm, arg(args, 0));
    if (vm.toBoolean(arg(args, 1)) and !std.unicode.utf8ValidateSlice(b)) return Value.null_;
    return Value.fromCell((try vm.strings.fromUtf8(b)).cell());
}

/// `__utf8enc(string)`: a new Uint8Array of the string's UTF-8
/// (Encoding §9.1.2's encode: a lone surrogate is U+FFFD's bytes). The
/// prelude's encoder pushed each byte to an array: a 700 KB reply made
/// a 5.6 MB array, grown half again at a time, to learn a Blob's size.
fn utf8EncNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const sv = try vm.toString(arg(args, 0));
    const mark = vm.heap.tempMark();
    defer vm.heap.tempRelease(mark);
    var s = try vm.strings.flatten(sv);
    vm.heap.tempPush(s.cell());
    const ctor = vm.intrinsics.typed_array_ctors[@intFromEnum(js.builtins.typedarray.Kind.uint8)];
    // Sized first, filled second.
    var n: usize = 0;
    var pass: u8 = 0;
    var out: []u8 = &.{};
    while (pass < 2) : (pass += 1) {
        if (pass == 1) {
            const arr = try vm.construct(ctor.asValue(), &.{Value.fromF64(@floatFromInt(n))}, ctor.asValue());
            vm.heap.tempPush(arr.asCell());
            out = @constCast(try viewBytes(vm, arr));
            // (The construct may have collected: the string is held.)
            if (pass == 1 and n == 0) return arr;
            s = try vm.strings.flatten(sv);
            var at: usize = 0;
            if (s.latin1()) |l| {
                for (l) |c| {
                    if (c < 0x80) {
                        out[at] = c;
                        at += 1;
                    } else {
                        out[at] = 0xc0 | (c >> 6);
                        out[at + 1] = 0x80 | (c & 0x3f);
                        at += 2;
                    }
                }
                return arr;
            }
            var i: usize = 0;
            while (i < s.len) : (i += 1) {
                var cp: u21 = s.unitAt(i);
                if (cp >= 0xd800 and cp <= 0xdbff and i + 1 < s.len and s.unitAt(i + 1) >= 0xdc00 and s.unitAt(i + 1) <= 0xdfff) {
                    cp = 0x10000 + ((cp - 0xd800) << 10) + (s.unitAt(i + 1) - 0xdc00);
                    i += 1;
                } else if (cp >= 0xd800 and cp <= 0xdfff) cp = 0xfffd;
                at += std.unicode.utf8Encode(cp, out[at..]) catch unreachable;
            }
            return arr;
        }
        if (s.latin1()) |l| {
            for (l) |c| n += if (c < 0x80) 1 else 2;
            continue;
        }
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            const u = s.unitAt(i);
            if (u < 0x80) n += 1 else if (u < 0x800) n += 2 else if (u >= 0xd800 and u <= 0xdbff and i + 1 < s.len and s.unitAt(i + 1) >= 0xdc00 and s.unitAt(i + 1) <= 0xdfff) {
                n += 4;
                i += 1;
            } else n += 3;
        }
    }
    unreachable;
}

/// `__utf8tail(bytes)`: how many bytes at the end of `bytes` begin a
/// UTF-8 sequence they do not finish (0-3): what a streaming decode
/// keeps for the next call (Encoding §4.1's decoder state, carried as
/// bytes).
fn utf8TailNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const b = try bytesArg(vm, arg(args, 0));
    var k: usize = 1;
    while (k <= @min(3, b.len)) : (k += 1) {
        const c = b[b.len - k];
        if (c & 0xc0 == 0x80) continue; // a continuation: look further back
        const need: usize = if (c >= 0xf0 and c <= 0xf4) 4 else if (c >= 0xe0 and c <= 0xef) 3 else if (c >= 0xc2 and c <= 0xdf) 2 else 1;
        return Value.fromInt(if (need > k) @intCast(k) else 0);
    }
    return Value.fromInt(0);
}

/// `__u8(bytes)`: a new Uint8Array of a binary string's bytes.
fn u8Native(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const s = try bytesArg(vm, arg(args, 0));
    const len = s.len;
    const ctor = vm.intrinsics.typed_array_ctors[@intFromEnum(js.builtins.typedarray.Kind.uint8)];
    const arr = try vm.construct(ctor.asValue(), &.{Value.fromF64(@floatFromInt(len))}, ctor.asValue());
    @memcpy(@constCast(try viewBytes(vm, arr)), s);
    return arr;
}

/// Most distinct exceptions the caught-exception log says a page.
const caught_limit = 40;

/// `Vm.on_throw`: an error the engine raised. A read or call on null
/// or undefined says where that value came from, when the interpreter
/// matched it (`js.vm.NullOrigin`): "…; the null came from
/// String.prototype.match (no match) on a 37-byte string, the user
/// agent: "Mozilla/5.0 …"".
fn engineThrow(vm: *Vm, kind: js.vm.ErrorKind, msg: []const u8) void {
    const p: *Page = @ptrCast(@alignCast(vm.host_data orelse return));
    const hit = vm.null_hit;
    vm.null_hit = null;
    // A script asking whether it runs in another environment (Node's
    // `Buffer`, `process`, …) reads a global the web never has: a probe,
    // not a fault, and said nowhere.
    if (hit) |o| if (o.kind == .prop and o.key != null and o.obj.isObject() and isGlobalObject(p, Vm.asObject(o.obj))) {
        var kb: [64]u8 = undefined;
        if (nonWebGlobal(js.builtins.utf8Clip(vm, o.key.?, &kb))) return;
    };
    if (hit) |o| if (p.quiet == 0 and p.log_caught) {
        var buf: [640]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        w.writeAll(msg) catch {};
        describeNullOrigin(p, o, &w) catch {};
        p.noteCaught(@tagName(kind), w.buffered());
        return;
    };
    p.noteCaught(@tagName(kind), msg);
}

/// Globals of other JavaScript environments that scripts probe for to
/// learn where they run (Node, Deno, Bun, CommonJS and AMD loaders, web
/// workers' scope): never web APIs, so a read of one that finds nothing
/// is not this engine lacking anything.
fn nonWebGlobal(name: []const u8) bool {
    const names = [_][]const u8{ "Buffer", "process", "global", "require", "module", "exports", "define", "Deno", "Bun", "__dirname", "__filename", "setImmediate", "clearImmediate", "importScripts", "WorkerGlobalScope", "Packages", "java" };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// Whether `o` is a realm's global (the page's window or a frame's).
fn isGlobalObject(p: *Page, o: *Object) bool {
    if (o == p.vm.global) return true;
    for (p.vm.realms.items) |r| if (r.global == o) return true;
    return false;
}

/// The clause `engineThrow` adds: what produced the nullish base. Page
/// strings may hold private data, so a string is quoted (its first 60
/// bytes at most) only when it is one the engine itself supplied — the
/// user agent, the platform, a document's URL or referrer — and is
/// otherwise only measured.
fn describeNullOrigin(p: *Page, o: js.vm.NullOrigin, w: *std.Io.Writer) !void {
    const vm = p.vm;
    p.quiet += 1;
    defer p.quiet -= 1;
    try w.print("; the {s} came from ", .{if (o.is_null) "null" else "undefined"});
    var nb: [64]u8 = undefined;
    switch (o.kind) {
        .none => return,
        .call => {
            const fname: []const u8 = if (o.obj.isObject()) blk: {
                const own = (vm.objects.getOwn(Vm.asObject(o.obj), .{ .atom = vm.atoms.name }) catch null) orelse break :blk "a function";
                break :blk if (own.val.isString()) js.builtins.utf8Clip(vm, Vm.asString(own.val), &nb) else "a function";
            } else "a function";
            const is_native = o.obj.isObject() and Vm.asObject(o.obj).class == .function and Vm.asObject(o.obj).internal(js.vm.FunctionData).code == null;
            if (o.aux.isString()) {
                try w.print("String.prototype.{s}", .{fname});
                if (std.mem.eql(u8, fname, "match") or std.mem.eql(u8, fname, "exec")) try w.writeAll(" (no match)");
                try w.writeAll(" on ");
                try describeString(p, Vm.asString(o.aux), w);
            } else if (o.aux.isObject()) {
                var cb: [64]u8 = undefined;
                try w.print("{s}.{s}{s}", .{ className(p, Vm.asObject(o.aux), &cb), fname, if (is_native) "" else " (the page's own function)" });
                if (std.mem.eql(u8, fname, "exec") and Vm.asObject(o.aux).class == .regexp) try w.writeAll(" (no match)");
            } else try w.print("a call of {s}{s}", .{ fname, if (is_native) " (native)" else "" });
        },
        .prop => {
            var kb: [64]u8 = undefined;
            const name: []const u8 = if (o.key) |k| js.builtins.utf8Clip(vm, k, &kb) else "?";
            var cb: [64]u8 = undefined;
            const holder: []const u8 = if (o.obj.isObject()) className(p, Vm.asObject(o.obj), &cb) else "a primitive";
            const present = if (o.obj.isObject() and o.key != null) hasOnChain(vm, Vm.asObject(o.obj), o.key.?) else true;
            try w.print("property '{s}' of {s}{s}", .{ name, holder, if (present) "" else ", which it lacks" });
        },
        .elem => {
            var cb: [64]u8 = undefined;
            const holder: []const u8 = if (o.obj.isObject()) className(p, Vm.asObject(o.obj), &cb) else "a primitive";
            if (o.aux.isNumber()) {
                try w.print("element [{d}] of {s}", .{ o.aux.asNumber(), holder });
                if (o.obj.isObject() and Vm.asObject(o.obj).class == .array) try w.print(" of length {d}", .{Vm.arrayLength(Vm.asObject(o.obj))});
            } else if (o.aux.isString()) {
                var kb: [64]u8 = undefined;
                try w.print("element ['{s}'] of {s}", .{ js.builtins.utf8Clip(vm, Vm.asString(o.aux), &kb), holder });
            } else try w.print("an element of {s}", .{holder});
        },
    }
    if (!o.exact) try w.writeAll(" (the frame's latest; not certain)");
}

/// Whether `key` is anywhere on `o`'s chain of ordinary objects.
fn hasOnChain(vm: *Vm, o: *Object, key: *js.vm.String) bool {
    var cur = o;
    var n: u32 = 0;
    while (n < 64) : (n += 1) {
        if ((vm.objects.getOwn(cur, .{ .atom = key }) catch return true) != null) return true;
        const pr = cur.shape.proto;
        if (!pr.isObject()) return false;
        cur = Vm.asObject(pr);
    }
    return true;
}

/// An object's class for a log line: its `Symbol.toStringTag` as a data
/// property up its chain (the interfaces have one), else its kind.
fn className(p: *Page, o: *Object, buf: []u8) []const u8 {
    const vm = p.vm;
    if (o == vm.global) return "Window";
    var cur = o;
    var n: u32 = 0;
    while (n < 32) : (n += 1) {
        if (vm.objects.getOwn(cur, .{ .symbol = vm.symbols.to_string_tag }) catch null) |own| {
            if (!own.attrs.accessor and own.val.isString()) return js.builtins.utf8Clip(vm, Vm.asString(own.val), buf);
        }
        const pr = cur.shape.proto;
        if (!pr.isObject()) break;
        cur = Vm.asObject(pr);
    }
    return switch (o.class) {
        .array => "an Array",
        .function => "a function",
        .regexp => "a RegExp",
        else => "an Object",
    };
}

/// A string for a log line: its length, and its start when the engine
/// supplied it (`engineStringName`).
fn describeString(p: *Page, s: *js.vm.String, w: *std.Io.Writer) !void {
    var b: [2048]u8 = undefined;
    const text = js.builtins.utf8Clip(p.vm, s, &b);
    try w.print("a {d}-byte string", .{text.len});
    if (text.len == b.len) return;
    if (p.engineStringName(text)) |what| try w.print(", {s}: \"{s}{s}\"", .{ what, text[0..clipUtf8(text, 60)], if (text.len > 60) "…" else "" });
}

/// The longest prefix of `t` within `n` bytes that ends on a character.
fn clipUtf8(t: []const u8, n: usize) usize {
    if (t.len <= n) return t.len;
    var i = n;
    while (i > 0 and (t[i] & 0xc0) == 0x80) i -= 1;
    return i;
}

/// Web APIs a mainstream page may read that this engine does not have:
/// a script's read of one on a platform object (the window, the
/// document, the navigator, an element or an interface's prototype)
/// that finds nothing is said once (`watchedMiss`). A name the engine
/// gains comes off the list; an ordinary miss is never said.
const absent_apis = [_][]const u8{
    // the window
    "trustedTypes", "cookieStore", "navigation", "caches", "indexedDB", "launchQueue", "documentPictureInPicture", "showOpenFilePicker", "showSaveFilePicker", "showDirectoryPicker", "sharedStorage", "queryLocalFonts", "getScreenDetails", "EyeDropper", "Sanitizer", "ServiceWorker", "IDBFactory", "PaymentRequest", "Highlight", "CSSPropertyRule",
    // the document
    "fragmentDirective", "prerendering", "featurePolicy", "permissionsPolicy", "pictureInPictureElement", "pictureInPictureEnabled", "browsingTopics", "hasPrivateToken", "hasRedemptionRecord", "interestCohort", "requestStorageAccessFor", "fullscreenElement", "pointerLockElement",
    // an element
    "attachInternals", "computedStyleMap", "moveBefore", "setHTML", "requestPictureInPicture", "ariaActiveDescendantElement", "ariaControlsElements", "ariaDescribedByElements", "ariaLabelledByElements",
    // the navigator
    "userAgentData", "serviceWorker", "connection", "wakeLock", "share", "canShare", "credentials", "gpu", "xr", "bluetooth", "usb", "hid", "serial", "virtualKeyboard", "windowControlsOverlay", "mediaSession", "userActivation", "scheduling", "keyboard", "presentation", "login", "contacts", "setAppBadge", "clearAppBadge", "getGamepads", "requestMediaKeySystemAccess", "registerProtocolHandler",
};

/// `Vm.on_watched_miss`: a read of a name in `absent_apis` found nothing.
fn watchedMiss(vm: *Vm, o: *Object, name: *js.vm.String) void {
    const p: *Page = @ptrCast(@alignCast(vm.host_data orelse return));
    if (p.quiet > 0 or !p.log_caught) return;
    const who: []const u8 = if (o == vm.global) "window" else if (p.navigator_obj != null and o == p.navigator_obj.?) "navigator" else if (o.class == .dom) blk: {
        const s = o.internal(Slot);
        break :blk if (s.kind == slot_node and s.id == dom.document_id) "document" else if (s.kind == slot_node) "an element" else "a platform object";
    } else for (p.protosOf().*) |pr| {
        if (pr == o) break "an interface's prototype";
    } else return;
    var nb: [128]u8 = undefined;
    const n = js.builtins.utf8Clip(vm, name, &nb);
    var h = std.hash.Wyhash.init(1);
    h.update(n);
    const key = h.final();
    if (p.caught_seen.contains(key)) return;
    p.caught_seen.put(p.a, key, {}) catch {};
    var code: ?*js.bytecode.Code = null;
    var pos: u32 = 0;
    if (vm.frames.items.len > 0) {
        const f = vm.frames.items[vm.frames.items.len - 1];
        code = f.code;
        pos = f.code.data.posOf(f.pc);
    }
    var sb: [400]u8 = undefined;
    const site: []const u8 = if (code) |c| (Page.siteText(c, pos, &sb) orelse "") else "";
    p.logf(.log, "caught: missing: {s}.{s} is a web API this engine lacks (read as undefined){s}", .{ who, n, site });
}


/// `__attrs(el)`: whether `el` is an HTML element in an HTML document
/// (attribute names are matched lowercased there), then five entries per
/// attribute — qualified name, local name, prefix, namespace, value —
/// for the attribute-node chunk.
fn attrsNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisElement(vm, arg(args, 0));
    const n = p.doc.get(id);
    const arr = try vm.newArray(0);
    const mark = vm.heap.tempMark();
    defer vm.heap.tempRelease(mark);
    vm.heap.tempPush(arr.cell());
    try vm.arrayPush(arr, Value.fromBool(p.isHtmlDoc() and n.namespace == .html));
    var sc = Scratch.init(vm);
    defer sc.deinit();
    for (n.attrs.items) |at| {
        const q = if (at.prefix) |pre| try std.fmt.allocPrint(sc.a(), "{s}:{s}", .{ pre, at.name }) else at.name;
        try vm.arrayPush(arr, try jsStr(vm, q));
        try vm.arrayPush(arr, try jsStr(vm, at.name));
        try vm.arrayPush(arr, if (at.prefix) |pre| try jsStr(vm, pre) else Value.null_);
        const ns: ?[]const u8 = if (at.prefix) |pre|
            (if (std.mem.eql(u8, pre, "xlink")) "http://www.w3.org/1999/xlink" else if (std.mem.eql(u8, pre, "xml")) "http://www.w3.org/XML/1998/namespace" else if (std.mem.eql(u8, pre, "xmlns")) "http://www.w3.org/2000/xmlns/" else null)
        else
            null;
        try vm.arrayPush(arr, if (ns) |s| try jsStr(vm, s) else Value.null_);
        try vm.arrayPush(arr, try jsStr(vm, at.value));
    }
    return arr.asValue();
}

/// The prelude's `__postTask(f)`: `f` runs as a task of the loop's next
/// turn (what a posted message is).
fn postTaskNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const f = arg(args, 0);
    if (!vm.isCallable(f)) return vm.throwTypeError("__postTask needs a function");
    try p.posted.append(p.a, f);
    return Value.undefined_;
}

fn idleWantNative(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    pageOf(vm).idle_wanted = true;
    return Value.undefined_;
}

fn perfNowNative(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    return Value.fromF64(pageOf(vm).now());
}

fn currentScriptNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    // The document asked (the getter's receiver): another document's
    // script is not its `currentScript`.
    if (args.len > 0 and args[0].isObject()) _ = try thisNode(vm, args[0]);
    if (p.current_script_doc != p.cur) return Value.null_;
    return p.wrapValue(p.current_script);
}

// ---------------------------------------------------------- DOMException

/// The DOM's exception names and their legacy codes.
const DomError = enum { IndexSizeError, HierarchyRequestError, WrongDocumentError, InvalidCharacterError, NoModificationAllowedError, NotFoundError, NotSupportedError, InvalidStateError, SyntaxError, InvalidModificationError, NamespaceError, InvalidAccessError, TypeMismatchError, SecurityError, NetworkError, AbortError, InvalidNodeTypeError, DataCloneError, NotAllowedError, QuotaExceededError };

const DomCode = struct { name: []const u8, legacy: []const u8, code: i32 };
const dom_codes = [_]DomCode{
    .{ .name = "IndexSizeError", .legacy = "INDEX_SIZE_ERR", .code = 1 },
    .{ .name = "DOMStringSizeError", .legacy = "DOMSTRING_SIZE_ERR", .code = 2 },
    .{ .name = "HierarchyRequestError", .legacy = "HIERARCHY_REQUEST_ERR", .code = 3 },
    .{ .name = "WrongDocumentError", .legacy = "WRONG_DOCUMENT_ERR", .code = 4 },
    .{ .name = "InvalidCharacterError", .legacy = "INVALID_CHARACTER_ERR", .code = 5 },
    .{ .name = "NoDataAllowedError", .legacy = "NO_DATA_ALLOWED_ERR", .code = 6 },
    .{ .name = "NoModificationAllowedError", .legacy = "NO_MODIFICATION_ALLOWED_ERR", .code = 7 },
    .{ .name = "NotFoundError", .legacy = "NOT_FOUND_ERR", .code = 8 },
    .{ .name = "NotSupportedError", .legacy = "NOT_SUPPORTED_ERR", .code = 9 },
    .{ .name = "InUseAttributeError", .legacy = "INUSE_ATTRIBUTE_ERR", .code = 10 },
    .{ .name = "InvalidStateError", .legacy = "INVALID_STATE_ERR", .code = 11 },
    .{ .name = "SyntaxError", .legacy = "SYNTAX_ERR", .code = 12 },
    .{ .name = "InvalidModificationError", .legacy = "INVALID_MODIFICATION_ERR", .code = 13 },
    .{ .name = "NamespaceError", .legacy = "NAMESPACE_ERR", .code = 14 },
    .{ .name = "InvalidAccessError", .legacy = "INVALID_ACCESS_ERR", .code = 15 },
    .{ .name = "ValidationError", .legacy = "VALIDATION_ERR", .code = 16 },
    .{ .name = "TypeMismatchError", .legacy = "TYPE_MISMATCH_ERR", .code = 17 },
    .{ .name = "SecurityError", .legacy = "SECURITY_ERR", .code = 18 },
    .{ .name = "NetworkError", .legacy = "NETWORK_ERR", .code = 19 },
    .{ .name = "AbortError", .legacy = "ABORT_ERR", .code = 20 },
    .{ .name = "URLMismatchError", .legacy = "URL_MISMATCH_ERR", .code = 21 },
    .{ .name = "QuotaExceededError", .legacy = "QUOTA_EXCEEDED_ERR", .code = 22 },
    .{ .name = "TimeoutError", .legacy = "TIMEOUT_ERR", .code = 23 },
    .{ .name = "InvalidNodeTypeError", .legacy = "INVALID_NODE_TYPE_ERR", .code = 24 },
    .{ .name = "DataCloneError", .legacy = "DATA_CLONE_ERR", .code = 25 },
};

fn domCodeOf(name: []const u8) i32 {
    for (dom_codes) |c| if (std.mem.eql(u8, c.name, name)) return c.code;
    return 0;
}

const node_filter_consts = [_]struct { name: []const u8, value: f64 }{
    .{ .name = "FILTER_ACCEPT", .value = 1 },     .{ .name = "FILTER_REJECT", .value = 2 },                .{ .name = "FILTER_SKIP", .value = 3 },
    .{ .name = "SHOW_ALL", .value = 4294967295 }, .{ .name = "SHOW_ELEMENT", .value = 1 },                 .{ .name = "SHOW_ATTRIBUTE", .value = 2 },
    .{ .name = "SHOW_TEXT", .value = 4 },         .{ .name = "SHOW_CDATA_SECTION", .value = 8 },           .{ .name = "SHOW_ENTITY_REFERENCE", .value = 16 },
    .{ .name = "SHOW_ENTITY", .value = 32 },      .{ .name = "SHOW_PROCESSING_INSTRUCTION", .value = 64 }, .{ .name = "SHOW_COMMENT", .value = 128 },
    .{ .name = "SHOW_DOCUMENT", .value = 256 },   .{ .name = "SHOW_DOCUMENT_TYPE", .value = 512 },         .{ .name = "SHOW_DOCUMENT_FRAGMENT", .value = 1024 },
    .{ .name = "SHOW_NOTATION", .value = 2048 },
};

/// A DOMException instance: name, message and the legacy code, own.
fn domException(vm: *Vm, name: []const u8, msg: []const u8) Error!Value {
    const p = pageOf(vm);
    const here = p.realmDocument();
    const own = if (here != 0 and here < p.docs.items.len) p.docs.items[here].dom_exc else p.dom_exception_proto;
    const proto = if (own.isObject()) own else if (p.dom_exception_proto.isObject()) p.dom_exception_proto else vm.intrinsics.error_prototype.asValue();
    // An error object has its ErrorData (no stack is captured: none was
    // before). Made without it, the collector read the throw site's code
    // past the cell's end — zeros only while a size class rounded the
    // cell up to cover them (found by the finer classes, 2026-12-19).
    const o = try vm.objects.create(proto, .error_, @sizeOf(js.vm.ErrorData));
    o.internal(js.vm.ErrorData).* = .{ .pos = 0, .code = null };
    try vm.defineValue(o, "name", try vm.str(name), .hidden);
    try vm.defineValue(o, "message", try vm.str(msg), .hidden);
    try vm.defineValue(o, "code", Value.fromInt(domCodeOf(name)), .hidden);
    return o.asValue();
}

fn throwDom(vm: *Vm, err: DomError, msg: []const u8) Error {
    pageOf(vm).noteCaught(@tagName(err), msg);
    const v = domException(vm, @tagName(err), msg) catch |e| return e;
    return vm.throwValue(v);
}

fn domExceptionCtor(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const msg = if (arg(args, 0).isUndefined()) "" else try strArg(vm, arg(args, 0), sc.a());
    const name = if (arg(args, 1).isUndefined()) "Error" else try strArg(vm, arg(args, 1), sc.a());
    return domException(vm, name, msg);
}

// ------------------------------------------------------- CharacterData

/// UTF-16 length of UTF-8 text, and the byte offset of a UTF-16 offset.
fn utf16Len(text: []const u8) usize {
    var n: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |c| n += if (c >= 0x10000) 2 else 1;
    return n;
}

fn byteOffsetOfUtf16(text: []const u8, off: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < off) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const c = std.unicode.utf8Decode(text[i .. i + @min(len, text.len - i)]) catch 0;
        n += if (c >= 0x10000) 2 else 1;
        i += len;
    }
    return @min(i, text.len);
}

fn thisCharacterData(vm: *Vm, this: Value) Error!NodeId {
    const id = try thisNode(vm, this);
    const k = pageOf(vm).doc.get(id).kind;
    if (k != .text and k != .comment) return vm.throwTypeError("Illegal invocation (wrong receiver for thisCharacterData)");
    return id;
}

/// The `replace data` algorithm: `count` units at `offset` replaced by
/// `data`, the live ranges in the node moved as the DOM says.
fn replaceData(vm: *Vm, id: NodeId, offset_in: usize, count_in: usize, data: []const u8) Error!void {
    const p = pageOf(vm);
    const n = p.doc.node(id);
    const length = utf16Len(n.text.items);
    if (offset_in > length) return throwDom(vm, .IndexSizeError, "the offset is past the data");
    const count = @min(count_in, length - offset_in);
    const b0 = byteOffsetOfUtf16(n.text.items, offset_in);
    const b1 = byteOffsetOfUtf16(n.text.items, offset_in + count);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(sc.a(), n.text.items[0..b0]);
    try out.appendSlice(sc.a(), data);
    try out.appendSlice(sc.a(), n.text.items[b1..]);
    try p.setText(id, out.items);
    p.rangesOnReplaceData(id, offset_in, count, utf16Len(data));
}

fn cdSubstringData(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisCharacterData(vm, this);
    const text = p.doc.get(id).text.items;
    const length = utf16Len(text);
    const offset: usize = @intFromFloat(@max(0, try vm.toIntegerOrInfinity(arg(args, 0))));
    if (offset > length) return throwDom(vm, .IndexSizeError, "the offset is past the data");
    const count: usize = @intFromFloat(@max(0, @min(1e9, try vm.toIntegerOrInfinity(arg(args, 1)))));
    const end = @min(length, offset + count);
    return jsStr(vm, text[byteOffsetOfUtf16(text, offset)..byteOffsetOfUtf16(text, end)]);
}

fn cdAppendData(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisCharacterData(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const data = try strArg(vm, arg(args, 0), sc.a());
    try replaceData(vm, id, utf16Len(p.doc.get(id).text.items), 0, data);
    return Value.undefined_;
}

fn cdInsertData(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const id = try thisCharacterData(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const offset: usize = @intFromFloat(@max(0, try vm.toIntegerOrInfinity(arg(args, 0))));
    const data = try strArg(vm, arg(args, 1), sc.a());
    try replaceData(vm, id, offset, 0, data);
    return Value.undefined_;
}

fn cdDeleteData(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const id = try thisCharacterData(vm, this);
    const offset: usize = @intFromFloat(@max(0, try vm.toIntegerOrInfinity(arg(args, 0))));
    const count: usize = @intFromFloat(@max(0, @min(1e9, try vm.toIntegerOrInfinity(arg(args, 1)))));
    try replaceData(vm, id, offset, count, "");
    return Value.undefined_;
}

fn cdReplaceData(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const id = try thisCharacterData(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const offset: usize = @intFromFloat(@max(0, try vm.toIntegerOrInfinity(arg(args, 0))));
    const count: usize = @intFromFloat(@max(0, @min(1e9, try vm.toIntegerOrInfinity(arg(args, 1)))));
    const data = try strArg(vm, arg(args, 2), sc.a());
    try replaceData(vm, id, offset, count, data);
    return Value.undefined_;
}

/// `splitText(offset)`: the tail into a new text node after this one;
/// live ranges in the tail move to it.
fn splitText(vm: *Vm, id: NodeId, offset: usize) Error!NodeId {
    const p = pageOf(vm);
    const n = p.doc.node(id);
    const length = utf16Len(n.text.items);
    if (offset > length) return throwDom(vm, .IndexSizeError, "the offset is past the data");
    const b = byteOffsetOfUtf16(n.text.items, offset);
    const tail = try p.doc.createText(try p.doc.a.dupe(u8, n.text.items[b..]));
    const parent = n.parent;
    if (parent) |par| {
        try insertNode(p, par, tail, n.next);
        // Ranges: a point in the old node past the split goes to the new
        // node; a point in the parent just after the old node moves past
        // the new one.
        const ranges_mark = p.rootRanges();
        defer p.vm.heap.tempRelease(ranges_mark);
        for (p.ranges.items) |rv| {
            const r = try rangeState(vm, rv);
            var st = r;
            var changed = false;
            if (st.sc == id and st.so > offset) {
                st.sc = tail;
                st.so -= offset;
                changed = true;
            }
            if (st.ec == id and st.eo > offset) {
                st.ec = tail;
                st.eo -= offset;
                changed = true;
            }
            const idx = childIndex(p.doc, id);
            if (st.sc == par and st.so == idx + 1) {
                st.so += 1;
                changed = true;
            }
            if (st.ec == par and st.eo == idx + 1) {
                st.eo += 1;
                changed = true;
            }
            if (changed) try setRangeState(vm, rv, st);
        }
    }
    try replaceData(vm, id, offset, length - offset, "");
    return tail;
}

fn textSplit(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const id = try thisCharacterData(vm, this);
    const offset: usize = @intFromFloat(@max(0, try vm.toIntegerOrInfinity(arg(args, 0))));
    return p.wrapValue(try splitText(vm, id, offset));
}

fn isSameNode(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const id = try thisNode(vm, this);
    const p = pageOf(vm);
    const other = arg(args, 0);
    if (Page.docOfValue(other)) |d| if (d == p.cur) if (p.nodeOfValue(other)) |o| return Value.fromBool(o == id);
    return Value.false_;
}

fn isEqualNode(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const id = try thisNode(vm, this);
    const p = pageOf(vm);
    const other = p.nodeOfValue(arg(args, 0)) orelse return Value.false_;
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var a: std.ArrayList(u8) = .empty;
    var b: std.ArrayList(u8) = .empty;
    try html.serializeOuter(sc.a(), p.doc, id, &a);
    try html.serializeOuter(sc.a(), p.doc, other, &b);
    return Value.fromBool(std.mem.eql(u8, a.items, b.items));
}

/// `normalize()`: adjacent text nodes merged, empty ones removed.
fn normalizeNode(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const root = try thisNode(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var ids: std.ArrayList(NodeId) = .empty;
    var w = p.doc.walk(root);
    while (w.step()) |id| if (p.doc.get(id).kind == .text) try ids.append(sc.a(), id);
    for (ids.items) |id| {
        if (p.doc.get(id).parent == null) continue;
        if (p.doc.get(id).text.items.len == 0) {
            p.detachNode(id);
            continue;
        }
        while (p.doc.get(id).next) |nx| {
            if (p.doc.get(nx).kind != .text) break;
            const tail = try sc.a().dupe(u8, p.doc.get(nx).text.items);
            try replaceData(vm, id, utf16Len(p.doc.get(id).text.items), 0, tail);
            p.detachNode(nx);
        }
    }
    return Value.undefined_;
}

// ------------------------------------------------------------ traversal

fn nodeTypeBit(kind: dom.Kind) u32 {
    return switch (kind) {
        .element => 1,
        .text => 4,
        .comment => 128,
        .document => 256,
        .doctype => 512,
        .fragment => 1024,
    };
}

const TravKind = enum { iterator, walker };

fn newTraversal(vm: *Vm, kind: TravKind, args: []const Value) Error!Value {
    const p = pageOf(vm);
    const root = p.nodeSwitching(arg(args, 0)) orelse return vm.throwTypeError("a root node is needed");
    const what: f64 = if (arg(args, 1).isUndefined()) 4294967295 else (vm.toNumber(arg(args, 1)) catch 4294967295);
    const filter = arg(args, 2);
    const o = try vm.objects.create(p.protosOf()[if (kind == .iterator) I.node_iterator else I.tree_walker].asValue(), .dom, @sizeOf(Slot));
    o.internal(Slot).* = .{ .kind = slot_traversal, .id = root, .flags = if (kind == .iterator) 0 else 1, .doc = p.cur };
    try vm.defineValue(o, "__what", Value.fromF64(what), .hidden);
    try vm.defineValue(o, "__filter", if (filter.isNullish()) Value.null_ else filter, .hidden);
    try vm.defineValue(o, "__ref", try p.wrapValue(root), .hidden);
    try vm.defineValue(o, "__before", Value.true_, .hidden);
    try vm.defineValue(o, "__active", Value.false_, .hidden);
    if (kind == .iterator) try p.iterators.append(p.a, o.asValue());
    return o.asValue();
}

fn createNodeIterator(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    _ = try thisNode(vm, this);
    return newTraversal(vm, .iterator, args);
}

fn createTreeWalker(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    _ = try thisNode(vm, this);
    return newTraversal(vm, .walker, args);
}

fn thisTraversal(vm: *Vm, this: Value) Error!*Object {
    if (this.isObject()) {
        const o = Vm.asObject(this);
        if (o.class == .dom and o.internal(Slot).kind == slot_traversal) {
            pageOf(vm).switchTo(o.internal(Slot).doc);
            return o;
        }
    }
    return vm.throwTypeError("Illegal invocation (wrong receiver for thisTraversal)");
}

fn slotGet(vm: *Vm, o: *Object, name: []const u8) Error!Value {
    return vm.get(o, .{ .atom = try vm.atom(name) }, o.asValue());
}

fn slotSet(vm: *Vm, o: *Object, name: []const u8, v: Value) Error!void {
    try vm.defineValue(o, name, v, .hidden);
}

/// The filter's verdict on a node: 1 accept, 2 reject, 3 skip.
fn filterNode(vm: *Vm, o: *Object, id: NodeId) Error!u32 {
    const p = pageOf(vm);
    if (vm.toBoolean(try slotGet(vm, o, "__active"))) return throwDom(vm, .InvalidStateError, "the filter is already running");
    const what: u64 = @intFromFloat(@max(0, try vm.toNumber(try slotGet(vm, o, "__what"))));
    if (what & nodeTypeBit(p.doc.get(id).kind) == 0) return 3;
    const filter = try slotGet(vm, o, "__filter");
    if (filter.isNullish()) return 1;
    var callee = filter;
    if (!vm.isCallable(filter)) {
        if (!filter.isObject()) return 1;
        callee = try vm.get(Vm.asObject(filter), .{ .atom = try vm.atom("acceptNode") }, filter);
        if (!vm.isCallable(callee)) return vm.throwTypeError("the filter has no acceptNode");
    }
    try slotSet(vm, o, "__active", Value.true_);
    const saved = p.cur;
    const r = vm.call(callee, filter, &.{try p.wrapValue(id)});
    p.switchTo(saved);
    slotSet(vm, o, "__active", Value.false_) catch {};
    const v = try r;
    const n = try vm.toNumber(v);
    if (std.math.isNan(n)) return 0;
    return @intFromFloat(@max(0, @min(3, @floor(n))));
}

fn travRoot(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const o = try thisTraversal(vm, this);
    return pageOf(vm).wrapValue(o.internal(Slot).id);
}
fn travWhatToShow(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return slotGet(vm, try thisTraversal(vm, this), "__what");
}
fn travFilter(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return slotGet(vm, try thisTraversal(vm, this), "__filter");
}
fn iterReferenceNode(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return slotGet(vm, try thisTraversal(vm, this), "__ref");
}
fn iterPointerBefore(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return slotGet(vm, try thisTraversal(vm, this), "__before");
}

/// The node after `id` in tree order, within `root`, or null.
fn followingIn(doc: *const dom.Document, id: NodeId, root: NodeId) ?NodeId {
    if (doc.get(id).first_child) |c| return c;
    var cur = id;
    while (cur != root) {
        if (doc.get(cur).next) |n| return n;
        cur = doc.get(cur).parent orelse return null;
    }
    return null;
}

fn lastDescendant(doc: *const dom.Document, id: NodeId) NodeId {
    var cur = id;
    while (doc.get(cur).last_child) |c| cur = c;
    return cur;
}

/// The node before `id` in tree order, within `root`, or null.
fn precedingIn(doc: *const dom.Document, id: NodeId, root: NodeId) ?NodeId {
    if (id == root) return null;
    if (doc.get(id).prev) |s| return lastDescendant(doc, s);
    return doc.get(id).parent;
}

fn iterTraverse(vm: *Vm, this: Value, forward: bool) Error!Value {
    const p = pageOf(vm);
    const o = try thisTraversal(vm, this);
    const root = o.internal(Slot).id;
    var node = p.nodeOfValue(try slotGet(vm, o, "__ref")) orelse root;
    var before = vm.toBoolean(try slotGet(vm, o, "__before"));
    while (true) {
        if (forward) {
            if (!before) node = followingIn(p.doc, node, root) orelse return Value.null_;
            before = false;
        } else {
            if (before) node = precedingIn(p.doc, node, root) orelse return Value.null_;
            before = true;
        }
        const ref_was = try slotGet(vm, o, "__ref");
        const result = try filterNode(vm, o, node);
        // The filter removed nodes: the pre-removing steps moved the
        // iterator's reference, and the traversal goes on from there.
        const ref_now = try slotGet(vm, o, "__ref");
        const moved = !vm.isStrictlyEqual(ref_was, ref_now);
        if (result == 1) {
            // A node removed by its own filter is still returned, but the
            // iterator stays where the removal left it.
            if (rootOf(p.doc, node) == rootOf(p.doc, root)) {
                try slotSet(vm, o, "__ref", try p.wrapValue(node));
                try slotSet(vm, o, "__before", Value.fromBool(before));
            }
            return p.wrapValue(node);
        }
        if (moved) {
            node = p.nodeOfValue(ref_now) orelse root;
            before = vm.toBoolean(try slotGet(vm, o, "__before"));
        }
    }
}

fn iterNextNode(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return iterTraverse(vm, this, true);
}
fn iterPreviousNode(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return iterTraverse(vm, this, false);
}

fn walkerCurrent(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return slotGet(vm, try thisTraversal(vm, this), "__ref");
}
fn walkerSetCurrent(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const o = try thisTraversal(vm, this);
    if (Page.docOfValue(arg(args, 0)) == null) return vm.throwTypeError("currentNode must be a node");
    try slotSet(vm, o, "__ref", arg(args, 0));
    return Value.undefined_;
}

fn walkerSet(vm: *Vm, o: *Object, id: NodeId) Error!Value {
    const v = try pageOf(vm).wrapValue(id);
    try slotSet(vm, o, "__ref", v);
    return v;
}

fn walkerParentNode(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisTraversal(vm, this);
    const root = o.internal(Slot).id;
    var node: ?NodeId = p.nodeOfValue(try slotGet(vm, o, "__ref"));
    while (node) |n| {
        if (n == root) return Value.null_;
        node = p.doc.get(n).parent;
        if (node) |pn| if (try filterNode(vm, o, pn) == 1) return walkerSet(vm, o, pn);
    }
    return Value.null_;
}

/// TreeWalker's "traverse children".
fn walkerChildren(vm: *Vm, this: Value, first: bool) Error!Value {
    const p = pageOf(vm);
    const o = try thisTraversal(vm, this);
    const root = o.internal(Slot).id;
    const current = p.nodeOfValue(try slotGet(vm, o, "__ref")) orelse root;
    var node: ?NodeId = if (first) p.doc.get(current).first_child else p.doc.get(current).last_child;
    while (node) |n| {
        const result = try filterNode(vm, o, n);
        if (result == 1) return walkerSet(vm, o, n);
        if (result == 3) {
            const child = if (first) p.doc.get(n).first_child else p.doc.get(n).last_child;
            if (child) |c| {
                node = c;
                continue;
            }
        }
        var cur = n;
        while (true) {
            const sibling = if (first) p.doc.get(cur).next else p.doc.get(cur).prev;
            if (sibling) |sib| {
                node = sib;
                break;
            }
            const parent = p.doc.get(cur).parent orelse return Value.null_;
            if (parent == root or parent == current) return Value.null_;
            cur = parent;
        }
    }
    return Value.null_;
}

fn walkerFirstChild(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return walkerChildren(vm, this, true);
}
fn walkerLastChild(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return walkerChildren(vm, this, false);
}

/// TreeWalker's "traverse siblings".
fn walkerSiblings(vm: *Vm, this: Value, next: bool) Error!Value {
    const p = pageOf(vm);
    const o = try thisTraversal(vm, this);
    const root = o.internal(Slot).id;
    var node = p.nodeOfValue(try slotGet(vm, o, "__ref")) orelse root;
    if (node == root) return Value.null_;
    while (true) {
        var sibling: ?NodeId = if (next) p.doc.get(node).next else p.doc.get(node).prev;
        while (sibling) |sib| {
            node = sib;
            const result = try filterNode(vm, o, node);
            if (result == 1) return walkerSet(vm, o, node);
            sibling = if (next) p.doc.get(node).first_child else p.doc.get(node).last_child;
            if (result == 2 or sibling == null) sibling = if (next) p.doc.get(node).next else p.doc.get(node).prev;
        }
        node = p.doc.get(node).parent orelse return Value.null_;
        if (node == root) return Value.null_;
        if (try filterNode(vm, o, node) == 1) return Value.null_;
    }
}

fn walkerNextSibling(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return walkerSiblings(vm, this, true);
}
fn walkerPreviousSibling(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return walkerSiblings(vm, this, false);
}

fn walkerNextNode(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisTraversal(vm, this);
    const root = o.internal(Slot).id;
    var node = p.nodeOfValue(try slotGet(vm, o, "__ref")) orelse root;
    var result: u32 = 1;
    while (true) {
        while (result != 2 and p.doc.get(node).first_child != null) {
            node = p.doc.get(node).first_child.?;
            result = try filterNode(vm, o, node);
            if (result == 1) return walkerSet(vm, o, node);
        }
        var sibling: ?NodeId = null;
        var temp: ?NodeId = node;
        while (temp) |t| {
            if (t == root) return Value.null_;
            sibling = p.doc.get(t).next;
            if (sibling != null) break;
            temp = p.doc.get(t).parent;
        }
        node = sibling orelse return Value.null_;
        result = try filterNode(vm, o, node);
        if (result == 1) return walkerSet(vm, o, node);
    }
}

fn walkerPreviousNode(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisTraversal(vm, this);
    const root = o.internal(Slot).id;
    var node = p.nodeOfValue(try slotGet(vm, o, "__ref")) orelse root;
    while (node != root) {
        var sibling = p.doc.get(node).prev;
        while (sibling) |sib| {
            node = sib;
            var result = try filterNode(vm, o, node);
            while (result != 2 and p.doc.get(node).last_child != null) {
                node = p.doc.get(node).last_child.?;
                result = try filterNode(vm, o, node);
            }
            if (result == 1) return walkerSet(vm, o, node);
            sibling = p.doc.get(node).prev;
        }
        if (node == root) return Value.null_;
        node = p.doc.get(node).parent orelse return Value.null_;
        if (try filterNode(vm, o, node) == 1) return walkerSet(vm, o, node);
    }
    return Value.null_;
}

// ---------------------------------------------------------------- Range

const RangeState = struct { sc: NodeId, so: usize, ec: NodeId, eo: usize };

fn thisRange(vm: *Vm, this: Value) Error!*Object {
    if (this.isObject()) {
        const o = Vm.asObject(this);
        if (o.class == .dom and o.internal(Slot).kind == slot_range) {
            pageOf(vm).switchTo(o.internal(Slot).doc);
            return o;
        }
    }
    return vm.throwTypeError("Illegal invocation (wrong receiver for thisRange)");
}

fn rangeState(vm: *Vm, rv: Value) Error!RangeState {
    const o = Vm.asObject(rv);
    const p = pageOf(vm);
    const sc = p.nodeOfValue(try slotGet(vm, o, "__sc")) orelse dom.document_id;
    const ec = p.nodeOfValue(try slotGet(vm, o, "__ec")) orelse dom.document_id;
    const so: usize = @intFromFloat(@max(0, try vm.toNumber(try slotGet(vm, o, "__so"))));
    const eo: usize = @intFromFloat(@max(0, try vm.toNumber(try slotGet(vm, o, "__eo"))));
    return .{ .sc = sc, .so = so, .ec = ec, .eo = eo };
}

fn setRangeState(vm: *Vm, rv: Value, st: RangeState) Error!void {
    const o = Vm.asObject(rv);
    const p = pageOf(vm);
    try slotSet(vm, o, "__sc", try p.wrapValue(st.sc));
    try slotSet(vm, o, "__so", Value.fromF64(@floatFromInt(st.so)));
    try slotSet(vm, o, "__ec", try p.wrapValue(st.ec));
    try slotSet(vm, o, "__eo", Value.fromF64(@floatFromInt(st.eo)));
}

fn newRange(vm: *Vm) Error!Value {
    const p = pageOf(vm);
    const o = try vm.objects.create(p.protosOf()[I.range].asValue(), .dom, @sizeOf(Slot));
    o.internal(Slot).* = .{ .kind = slot_range, .id = 0, .doc = p.cur };
    try setRangeState(vm, o.asValue(), .{ .sc = dom.document_id, .so = 0, .ec = dom.document_id, .eo = 0 });
    try p.ranges.append(p.a, o.asValue());
    return o.asValue();
}

fn createRange(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    _ = try thisNode(vm, this);
    return newRange(vm);
}

/// A node's length: its data in UTF-16 units, or its child count.
fn nodeLength(doc: *const dom.Document, id: NodeId) usize {
    const n = doc.get(id);
    return switch (n.kind) {
        .text, .comment => utf16Len(n.text.items),
        .doctype => 0,
        else => doc.childCount(id),
    };
}

fn childIndex(doc: *const dom.Document, id: NodeId) usize {
    var i: usize = 0;
    var cur = doc.get(id).prev;
    while (cur) |c| : (cur = doc.get(c).prev) i += 1;
    return i;
}

fn childAt(doc: *const dom.Document, parent: NodeId, index: usize) ?NodeId {
    var i: usize = 0;
    var c = doc.get(parent).first_child;
    while (c) |cid| : (c = doc.get(cid).next) {
        if (i == index) return cid;
        i += 1;
    }
    return null;
}

fn rootOf(doc: *const dom.Document, id: NodeId) NodeId {
    var cur = id;
    while (doc.get(cur).parent) |par| cur = par;
    return cur;
}

/// Tree order: -1 when `a` comes before `b`, 1 after, 0 the same.
fn treeOrder(doc: *const dom.Document, a: NodeId, b: NodeId) i8 {
    if (a == b) return 0;
    if (isAncestor(doc, a, b)) return -1;
    if (isAncestor(doc, b, a)) return 1;
    var w = doc.walk(rootOf(doc, a));
    while (w.step()) |n| {
        if (n == a) return -1;
        if (n == b) return 1;
    }
    return 0;
}

/// The position of boundary point (a, ao) relative to (b, bo): -1
/// before, 0 equal, 1 after — the DOM's algorithm.
fn bpCompare(doc: *const dom.Document, a: NodeId, ao: usize, b: NodeId, bo: usize) i8 {
    if (a == b) return if (ao == bo) 0 else if (ao < bo) -1 else 1;
    if (isAncestor(doc, a, b)) {
        // The child of a that holds b.
        var child = b;
        while (doc.get(child).parent) |par| {
            if (par == a) break;
            child = par;
        }
        return if (childIndex(doc, child) < ao) 1 else -1;
    }
    if (isAncestor(doc, b, a)) return -@as(i8, bpCompare(doc, b, bo, a, ao));
    return treeOrder(doc, a, b);
}

/// DOM Parsing §7.1 `createContextualFragment(markup)`: the markup
/// parsed as a fragment in the context of the range's start (its
/// element, or a text's parent; the body for the document). Unlike
/// `innerHTML`'s, its scripts are not marked started: inserted, they run.
fn rangeCreateContextualFragment(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisRange(vm, this);
    const st = try rangeState(vm, o.asValue());
    var ctx: NodeId = st.sc;
    const k = p.doc.get(ctx).kind;
    if (k != .element) ctx = if (k == .document or k == .fragment) bodyOrDocument(p) else (p.doc.get(ctx).parent orelse bodyOrDocument(p));
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const markup = try strArg(vm, arg(args, 0), sc.a());
    const frag = try parseInto(p, markup, ctx);
    var w = p.doc.walk(frag);
    while (w.next()) |id| if (p.doc.isHtml(id, "script")) {
        p.doc.node(id).flags.script_started = false;
    };
    return p.wrapValue(frag);
}

fn rangeStartContainer(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return slotGet(vm, try thisRange(vm, this), "__sc");
}
fn rangeStartOffset(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return slotGet(vm, try thisRange(vm, this), "__so");
}
fn rangeEndContainer(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return slotGet(vm, try thisRange(vm, this), "__ec");
}
fn rangeEndOffset(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    return slotGet(vm, try thisRange(vm, this), "__eo");
}
fn rangeCollapsed(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const o = try thisRange(vm, this);
    const st = try rangeState(vm, o.asValue());
    return Value.fromBool(st.sc == st.ec and st.so == st.eo);
}
fn rangeCommonAncestor(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisRange(vm, this);
    const st = try rangeState(vm, o.asValue());
    return p.wrapValue(commonAncestor(p.doc, st.sc, st.ec));
}

fn commonAncestor(doc: *const dom.Document, a: NodeId, b: NodeId) NodeId {
    var cur: ?NodeId = a;
    while (cur) |c| : (cur = doc.get(c).parent) if (isAncestor(doc, c, b)) return c;
    return rootOf(doc, a);
}

/// A boundary point argument: the node and offset checked.
fn rangePoint(vm: *Vm, node_v: Value, offset_v: Value) Error!struct { node: NodeId, offset: usize } {
    const p = pageOf(vm);
    const node = p.nodeSwitching(node_v) orelse return vm.throwTypeError("a node is needed");
    if (p.doc.get(node).kind == .doctype) return throwDom(vm, .InvalidNodeTypeError, "a doctype cannot be a boundary point");
    // An `unsigned long` (WebIDL §3.2.4.5): -1 is 4294967295, past any
    // node's length, not 0.
    const offset: usize = try vm.toUint32(offset_v);
    if (offset > nodeLength(p.doc, node)) return throwDom(vm, .IndexSizeError, "the offset is past the node's length");
    return .{ .node = node, .offset = offset };
}

/// Set the start (or end) of a range: the other end collapses to it
/// when it would come before (after), or lie in another tree.
fn rangeSetPoint(vm: *Vm, rv: Value, node: NodeId, offset: usize, start: bool) Error!void {
    const p = pageOf(vm);
    const ro = Vm.asObject(rv);
    // A point in another of the page's documents moves the range there.
    const same_doc = ro.internal(Slot).doc == p.cur;
    if (!same_doc) {
        ro.internal(Slot).doc = p.cur;
        try setRangeState(vm, rv, .{ .sc = node, .so = offset, .ec = node, .eo = offset });
        return;
    }
    var st = try rangeState(vm, rv);
    const same_root = rootOf(p.doc, node) == rootOf(p.doc, st.sc);
    if (start) {
        st.sc = node;
        st.so = offset;
        if (!same_root or bpCompare(p.doc, node, offset, st.ec, st.eo) > 0) {
            st.ec = node;
            st.eo = offset;
        }
    } else {
        st.ec = node;
        st.eo = offset;
        if (!same_root or bpCompare(p.doc, node, offset, st.sc, st.so) < 0) {
            st.sc = node;
            st.so = offset;
        }
    }
    try setRangeState(vm, rv, st);
}

fn rangeSetStart(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const o = try thisRange(vm, this);
    const pt = try rangePoint(vm, arg(args, 0), arg(args, 1));
    try rangeSetPoint(vm, o.asValue(), pt.node, pt.offset, true);
    return Value.undefined_;
}
fn rangeSetEnd(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const o = try thisRange(vm, this);
    const pt = try rangePoint(vm, arg(args, 0), arg(args, 1));
    try rangeSetPoint(vm, o.asValue(), pt.node, pt.offset, false);
    return Value.undefined_;
}

fn rangeBeside(vm: *Vm, this: Value, args: []const Value, start: bool, after: bool) Error!Value {
    const p = pageOf(vm);
    const o = try thisRange(vm, this);
    const node = p.nodeSwitching(arg(args, 0)) orelse return vm.throwTypeError("a node is needed");
    const parent = p.doc.get(node).parent orelse return throwDom(vm, .InvalidNodeTypeError, "the node has no parent");
    const idx = childIndex(p.doc, node) + @as(usize, if (after) 1 else 0);
    try rangeSetPoint(vm, o.asValue(), parent, idx, start);
    return Value.undefined_;
}
fn rangeSetStartBefore(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return rangeBeside(vm, this, args, true, false);
}
fn rangeSetStartAfter(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return rangeBeside(vm, this, args, true, true);
}
fn rangeSetEndBefore(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return rangeBeside(vm, this, args, false, false);
}
fn rangeSetEndAfter(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return rangeBeside(vm, this, args, false, true);
}

fn rangeCollapse(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const o = try thisRange(vm, this);
    var st = try rangeState(vm, o.asValue());
    if (vm.toBoolean(arg(args, 0))) {
        st.ec = st.sc;
        st.eo = st.so;
    } else {
        st.sc = st.ec;
        st.so = st.eo;
    }
    try setRangeState(vm, o.asValue(), st);
    return Value.undefined_;
}

fn rangeSelectNode(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisRange(vm, this);
    const node = p.nodeSwitching(arg(args, 0)) orelse return vm.throwTypeError("a node is needed");
    const parent = p.doc.get(node).parent orelse return throwDom(vm, .InvalidNodeTypeError, "the node has no parent");
    const idx = childIndex(p.doc, node);
    o.internal(Slot).doc = p.cur;
    try setRangeState(vm, o.asValue(), .{ .sc = parent, .so = idx, .ec = parent, .eo = idx + 1 });
    return Value.undefined_;
}

fn rangeSelectNodeContents(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisRange(vm, this);
    const node = p.nodeSwitching(arg(args, 0)) orelse return vm.throwTypeError("a node is needed");
    if (p.doc.get(node).kind == .doctype) return throwDom(vm, .InvalidNodeTypeError, "a doctype has no contents");
    o.internal(Slot).doc = p.cur;
    try setRangeState(vm, o.asValue(), .{ .sc = node, .so = 0, .ec = node, .eo = nodeLength(p.doc, node) });
    return Value.undefined_;
}

fn rangeCompareBoundaryPoints(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisRange(vm, this);
    const how = try vm.toIntegerOrInfinity(arg(args, 0));
    const other_v = arg(args, 1);
    if (!other_v.isObject() or Vm.asObject(other_v).class != .dom or Vm.asObject(other_v).internal(Slot).kind != slot_range) return vm.throwTypeError("a Range is needed");
    if (how < 0 or how > 3) return throwDom(vm, .NotSupportedError, "not a comparison");
    const a = try rangeState(vm, o.asValue());
    const b = try rangeState(vm, other_v);
    if (rootOf(p.doc, a.sc) != rootOf(p.doc, b.sc)) return throwDom(vm, .WrongDocumentError, "the ranges are in different trees");
    const r: i8 = switch (@as(u8, @intFromFloat(how))) {
        0 => bpCompare(p.doc, a.sc, a.so, b.sc, b.so),
        1 => bpCompare(p.doc, a.ec, a.eo, b.sc, b.so),
        2 => bpCompare(p.doc, a.ec, a.eo, b.ec, b.eo),
        else => bpCompare(p.doc, a.sc, a.so, b.ec, b.eo),
    };
    return Value.fromInt(r);
}

/// Whether `node` is contained (wholly) or partially contained by the range.
fn rangeContains(doc: *const dom.Document, st: RangeState, node: NodeId) bool {
    if (rootOf(doc, node) != rootOf(doc, st.sc)) return false;
    return bpCompare(doc, node, 0, st.sc, st.so) > 0 and bpCompare(doc, node, nodeLength(doc, node), st.ec, st.eo) < 0;
}

fn partiallyContains(doc: *const dom.Document, st: RangeState, node: NodeId) bool {
    const a = isAncestor(doc, node, st.sc) and node != st.sc or node == st.sc;
    const b = isAncestor(doc, node, st.ec) and node != st.ec or node == st.ec;
    return (a and !b) or (b and !a);
}

const ContentsOp = enum { delete, extract, clone };

/// The heart of deleteContents, extractContents and cloneContents: the
/// DOM's algorithm with `op` deciding what becomes of the nodes.
fn rangeContents(vm: *Vm, rv: Value, op: ContentsOp) Error!?NodeId {
    const p = pageOf(vm);
    const doc = p.doc;
    const st = try rangeState(vm, rv);
    const frag: ?NodeId = if (op == .delete) null else try doc.createFragment();
    if (st.sc == st.ec and st.so == st.eo) return frag;
    const kind_s = doc.get(st.sc).kind;
    // One character data node: a substring.
    if (st.sc == st.ec and (kind_s == .text or kind_s == .comment)) {
        if (frag) |f| {
            const text = doc.get(st.sc).text.items;
            const b0 = byteOffsetOfUtf16(text, st.so);
            const b1 = byteOffsetOfUtf16(text, st.eo);
            const c = if (kind_s == .text) try doc.createText(try doc.a.dupe(u8, text[b0..b1])) else try doc.createComment(try doc.a.dupe(u8, text[b0..b1]));
            doc.appendChild(f, c);
        }
        if (op != .clone) try replaceData(vm, st.sc, st.so, st.eo - st.so, "");
        return frag;
    }
    const common = commonAncestor(doc, st.sc, st.ec);
    // First and last partially contained children of the common ancestor.
    var first_partial: ?NodeId = null;
    var last_partial: ?NodeId = null;
    if (!(isAncestor(doc, st.sc, st.ec))) {
        var c = doc.get(common).first_child;
        while (c) |cid| : (c = doc.get(cid).next) if (partiallyContains(doc, st, cid)) {
            first_partial = cid;
            break;
        };
    }
    if (!(isAncestor(doc, st.ec, st.sc))) {
        var c = doc.get(common).last_child;
        while (c) |cid| : (c = doc.get(cid).prev) if (partiallyContains(doc, st, cid)) {
            last_partial = cid;
            break;
        };
    }
    // The contained children, gathered before anything moves.
    var sc_list = Scratch.init(vm);
    defer sc_list.deinit();
    var contained: std.ArrayList(NodeId) = .empty;
    {
        var c = doc.get(common).first_child;
        while (c) |cid| : (c = doc.get(cid).next) if (rangeContains(doc, st, cid)) try contained.append(sc_list.a(), cid);
    }
    for (contained.items) |cid| if (doc.get(cid).kind == .doctype) return throwDom(vm, .HierarchyRequestError, "a doctype cannot be moved");
    // Where the range ends up (delete/extract): the start, or just after
    // the start's ancestor under the common ancestor.
    var new_node = st.sc;
    var new_offset = st.so;
    if (!isAncestor(doc, st.sc, st.ec) and st.sc != st.ec) {
        var ref = st.sc;
        while (doc.get(ref).parent) |par| {
            if (par == common) break;
            ref = par;
        }
        if (doc.get(ref).parent) |par| {
            new_node = par;
            new_offset = childIndex(doc, ref) + 1;
        }
    }
    // The first partially contained child.
    if (first_partial) |fp| {
        const fk = doc.get(fp).kind;
        if (fk == .text or fk == .comment) {
            if (frag) |f| {
                const text = doc.get(fp).text.items;
                const b0 = byteOffsetOfUtf16(text, st.so);
                const c = if (fk == .text) try doc.createText(try doc.a.dupe(u8, text[b0..])) else try doc.createComment(try doc.a.dupe(u8, text[b0..]));
                doc.appendChild(f, c);
            }
            if (op != .clone) try replaceData(vm, fp, st.so, nodeLength(doc, fp) - st.so, "");
        } else {
            const clone: ?NodeId = if (frag != null) try cloneSubtree(p, fp, false) else null;
            if (frag) |f| doc.appendChild(f, clone.?);
            const sub = try newRange(vm);
            try setRangeState(vm, sub, .{ .sc = st.sc, .so = st.so, .ec = fp, .eo = nodeLength(doc, fp) });
            const sub_frag = try rangeContents(vm, sub, op);
            if (clone) |cl| if (sub_frag) |sf| {
                while (doc.get(sf).first_child) |c| {
                    doc.detach(c);
                    doc.appendChild(cl, c);
                }
            };
        }
    }
    // The contained children.
    for (contained.items) |cid| {
        switch (op) {
            .clone => if (frag) |f| doc.appendChild(f, try cloneSubtree(p, cid, true)),
            .extract => {
                p.detachNode(cid);
                if (frag) |f| doc.appendChild(f, cid);
            },
            .delete => p.detachNode(cid),
        }
    }
    // The last partially contained child.
    if (last_partial) |lp| {
        const lk = doc.get(lp).kind;
        if (lk == .text or lk == .comment) {
            if (frag) |f| {
                const text = doc.get(lp).text.items;
                const b1 = byteOffsetOfUtf16(text, st.eo);
                const c = if (lk == .text) try doc.createText(try doc.a.dupe(u8, text[0..b1])) else try doc.createComment(try doc.a.dupe(u8, text[0..b1]));
                doc.appendChild(f, c);
            }
            if (op != .clone) try replaceData(vm, lp, 0, st.eo, "");
        } else {
            const clone: ?NodeId = if (frag != null) try cloneSubtree(p, lp, false) else null;
            if (frag) |f| doc.appendChild(f, clone.?);
            const sub = try newRange(vm);
            try setRangeState(vm, sub, .{ .sc = lp, .so = 0, .ec = st.ec, .eo = st.eo });
            const sub_frag = try rangeContents(vm, sub, op);
            if (clone) |cl| if (sub_frag) |sf| {
                while (doc.get(sf).first_child) |c| {
                    doc.detach(c);
                    doc.appendChild(cl, c);
                }
            };
        }
    }
    if (op != .clone) try setRangeState(vm, rv, .{ .sc = new_node, .so = new_offset, .ec = new_node, .eo = new_offset });
    return frag;
}

fn rangeDeleteContents(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const o = try thisRange(vm, this);
    _ = try rangeContents(vm, o.asValue(), .delete);
    return Value.undefined_;
}
fn rangeExtractContents(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisRange(vm, this);
    const f = (try rangeContents(vm, o.asValue(), .extract)).?;
    return p.wrapValue(f);
}
fn rangeCloneContents(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisRange(vm, this);
    const f = (try rangeContents(vm, o.asValue(), .clone)).?;
    return p.wrapValue(f);
}

fn rangeInsertNode(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisRange(vm, this);
    const node = p.adoptArg(arg(args, 0)) orelse return vm.throwTypeError("a node is needed");
    const st = try rangeState(vm, o.asValue());
    const sk = p.doc.get(st.sc).kind;
    if (sk == .comment or (sk == .text and p.doc.get(st.sc).parent == null)) return throwDom(vm, .HierarchyRequestError, "cannot insert here");
    if (sk == .text and st.sc == node) return throwDom(vm, .HierarchyRequestError, "cannot insert a node into itself");
    var reference: ?NodeId = null;
    var parent: NodeId = st.sc;
    if (sk == .text) {
        parent = p.doc.get(st.sc).parent.?;
        reference = try splitText(vm, st.sc, st.so);
    } else {
        reference = childAt(p.doc, st.sc, st.so);
    }
    if (reference == node) reference = p.doc.get(node).next;
    const collapsed = st.sc == st.ec and st.so == st.eo;
    if (p.doc.get(node).parent != null) p.detachNode(node);
    var new_offset = if (reference) |r| childIndex(p.doc, r) else p.doc.childCount(parent);
    new_offset += if (p.doc.get(node).kind == .fragment) p.doc.childCount(node) else 1;
    try insertNode(p, parent, node, reference);
    if (collapsed) {
        var st2 = try rangeState(vm, o.asValue());
        st2.ec = parent;
        st2.eo = new_offset;
        try setRangeState(vm, o.asValue(), st2);
    }
    return Value.undefined_;
}

fn rangeSurroundContents(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisRange(vm, this);
    const new_parent = p.adoptArg(arg(args, 0)) orelse return vm.throwTypeError("a node is needed");
    const npk = p.doc.get(new_parent).kind;
    if (npk == .document or npk == .doctype or npk == .fragment) return throwDom(vm, .InvalidNodeTypeError, "cannot surround with that");
    const st = try rangeState(vm, o.asValue());
    // A partially contained non-text node cannot be surrounded.
    var w = p.doc.walk(commonAncestor(p.doc, st.sc, st.ec));
    while (w.step()) |n| if (partiallyContains(p.doc, st, n) and p.doc.get(n).kind != .text) return throwDom(vm, .InvalidStateError, "the range partially selects a node");
    const frag = (try rangeContents(vm, o.asValue(), .extract)).?;
    while (p.doc.get(new_parent).first_child) |c| p.detachNode(c);
    _ = try rangeInsertNode(vm, this, &.{try p.wrapValue(new_parent)}, Value.undefined_);
    try insertNode(p, new_parent, frag, null);
    return rangeSelectNode(vm, this, &.{try p.wrapValue(new_parent)}, Value.undefined_);
}

fn rangeCloneRange(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const o = try thisRange(vm, this);
    const st = try rangeState(vm, o.asValue());
    const r = try newRange(vm);
    try setRangeState(vm, r, st);
    return r;
}

fn rangeToString(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisRange(vm, this);
    const st = try rangeState(vm, o.asValue());
    var sc = Scratch.init(vm);
    defer sc.deinit();
    var out: std.ArrayList(u8) = .empty;
    const sk = p.doc.get(st.sc).kind;
    if (st.sc == st.ec and sk == .text) {
        const text = p.doc.get(st.sc).text.items;
        return jsStr(vm, text[byteOffsetOfUtf16(text, st.so)..byteOffsetOfUtf16(text, st.eo)]);
    }
    if (sk == .text) {
        const text = p.doc.get(st.sc).text.items;
        try out.appendSlice(sc.a(), text[byteOffsetOfUtf16(text, st.so)..]);
    }
    var w = p.doc.walk(rootOf(p.doc, st.sc));
    while (w.step()) |n| if (p.doc.get(n).kind == .text and rangeContains(p.doc, st, n)) try out.appendSlice(sc.a(), p.doc.get(n).text.items);
    if (p.doc.get(st.ec).kind == .text and st.ec != st.sc) {
        const text = p.doc.get(st.ec).text.items;
        try out.appendSlice(sc.a(), text[0..byteOffsetOfUtf16(text, st.eo)]);
    }
    return jsStr(vm, out.items);
}

/// Where a point lies against a range (DOM §5.5): before, in, after,
/// or in another tree — which the caller answers (false, or
/// WrongDocumentError). The root is checked before the doctype and the
/// offset, as the standard orders them; a node of another of the page's
/// documents is in another tree (its ids are not this one's).
const PointPlace = enum { before, inside, after, other_root };

fn rangeComparePointInner(vm: *Vm, this: Value, args: []const Value) Error!PointPlace {
    const p = pageOf(vm);
    const o = try thisRange(vm, this);
    const range_doc = o.internal(Slot).doc;
    const node = p.nodeSwitching(arg(args, 0)) orelse return vm.throwTypeError("a node is needed");
    if (p.cur != range_doc) return .other_root;
    const st = try rangeState(vm, o.asValue());
    if (rootOf(p.doc, node) != rootOf(p.doc, st.sc)) return .other_root;
    const pt = try rangePoint(vm, arg(args, 0), arg(args, 1));
    if (bpCompare(p.doc, pt.node, pt.offset, st.sc, st.so) < 0) return .before;
    if (bpCompare(p.doc, pt.node, pt.offset, st.ec, st.eo) > 0) return .after;
    return .inside;
}

fn rangeIsPointInRange(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return Value.fromBool(try rangeComparePointInner(vm, this, args) == .inside);
}

fn rangeComparePoint(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    return Value.fromInt(switch (try rangeComparePointInner(vm, this, args)) {
        .before => -1,
        .inside => 0,
        .after => 1,
        .other_root => return throwDom(vm, .WrongDocumentError, "the node is in another tree"),
    });
}

fn rangeIntersectsNode(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisRange(vm, this);
    const range_doc = o.internal(Slot).doc;
    const node = p.nodeSwitching(arg(args, 0)) orelse return vm.throwTypeError("a node is needed");
    if (p.cur != range_doc) return Value.false_;
    const st = try rangeState(vm, o.asValue());
    if (rootOf(p.doc, node) != rootOf(p.doc, st.sc)) return Value.false_;
    const parent = p.doc.get(node).parent orelse return Value.true_;
    const idx = childIndex(p.doc, node);
    return Value.fromBool(bpCompare(p.doc, parent, idx, st.ec, st.eo) < 0 and bpCompare(p.doc, parent, idx + 1, st.sc, st.so) > 0);
}

// ------------------------------------------------------------- Storage

fn thisStorage(vm: *Vm, this: Value) Error!bool {
    if (this.isObject()) {
        const o = Vm.asObject(this);
        if (o.class == .dom and o.internal(Slot).kind == slot_storage) return o.internal(Slot).flags & storage_session != 0;
    }
    return vm.throwTypeError("Illegal invocation (wrong receiver for thisStorage)");
}

/// One storage operation on either store, both the host's (HTML
/// §12.2: `localStorage` the origin's, `sessionStorage` the tab's);
/// a page with no host has none.
fn storageOp(vm: *Vm, session: bool, op: StorageOp, key: []const u8, value: []const u8, buf: []u8) Error!StorageResult {
    const p = pageOf(vm);
    const f = p.host.storage orelse return .none;
    return f(p.host.ctx, op, session, key, value, buf);
}

/// `__cookie()`: `document.cookie` as the host reads it for the
/// document it served (never an HttpOnly cookie).
fn cookieGetNative(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    var buf: [8192]u8 = undefined;
    return switch (try storageOp(vm, false, .cookie_get, "", "", &buf)) {
        .text => |t| jsStr(vm, t),
        else => vm.str(""),
    };
}

/// `__cookieSet(text)`: one `document.cookie` assignment, parsed and
/// kept (or refused) by the host's jar.
fn cookieSetNative(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const v = try strArg(vm, arg(args, 0), sc.a());
    var buf: [16]u8 = undefined;
    _ = try storageOp(vm, false, .cookie_set, "", v, &buf);
    return Value.undefined_;
}

/// `__storageUsage()`: the origin's bytes of keys and values, for
/// `navigator.storage.estimate()`.
fn storageUsageNative(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    var buf: [16]u8 = undefined;
    return switch (try storageOp(vm, false, .usage, "", "", &buf)) {
        .count => |n| Value.fromInt(@intCast(@min(n, std.math.maxInt(i32)))),
        else => Value.fromInt(0),
    };
}

fn storageGetItem(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const session = try thisStorage(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const key = try strArg(vm, arg(args, 0), sc.a());
    var buf: [4096]u8 = undefined;
    return switch (try storageOp(vm, session, .get, key, "", &buf)) {
        .text => |t| jsStr(vm, t),
        else => Value.null_,
    };
}

fn storageSetItem(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const session = try thisStorage(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const key = try strArg(vm, arg(args, 0), sc.a());
    const value = try strArg(vm, arg(args, 1), sc.a());
    var buf: [16]u8 = undefined;
    return switch (try storageOp(vm, session, .set, key, value, &buf)) {
        // HTML §12.2.1: a DOMException named QuotaExceededError (code 22).
        .quota => throwDom(vm, .QuotaExceededError, "Failed to execute 'setItem' on 'Storage': Setting the value exceeded the quota."),
        else => Value.undefined_,
    };
}

fn storageRemoveItem(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const session = try thisStorage(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const key = try strArg(vm, arg(args, 0), sc.a());
    var buf: [16]u8 = undefined;
    _ = try storageOp(vm, session, .remove, key, "", &buf);
    return Value.undefined_;
}

fn storageClear(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const session = try thisStorage(vm, this);
    var buf: [16]u8 = undefined;
    _ = try storageOp(vm, session, .clear, "", "", &buf);
    return Value.undefined_;
}

fn storageKey(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const session = try thisStorage(vm, this);
    const n = try vm.toIntegerOrInfinity(arg(args, 0));
    if (n < 0 or n > 1e9) return Value.null_;
    var nbuf: [24]u8 = undefined;
    const ntext = std.fmt.bufPrint(&nbuf, "{d}", .{@as(u64, @intFromFloat(n))}) catch return Value.null_;
    var buf: [4096]u8 = undefined;
    return switch (try storageOp(vm, session, .key_at, ntext, "", &buf)) {
        .text => |t| jsStr(vm, t),
        else => Value.null_,
    };
}

fn storageLength(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const session = try thisStorage(vm, this);
    var buf: [16]u8 = undefined;
    return switch (try storageOp(vm, session, .length, "", "", &buf)) {
        .count => |n| Value.fromInt(@intCast(n)),
        else => Value.fromInt(0),
    };
}

// ------------------------------------------------------- XMLHttpRequest

fn xhrReset(vm: *Vm, o: *Object, ready: i32) Error!void {
    try vm.defineValue(o, "readyState", Value.fromInt(ready), .default);
    try vm.defineValue(o, "status", Value.fromInt(0), .default);
    try vm.defineValue(o, "statusText", try vm.str(""), .default);
    try vm.defineValue(o, "responseText", try vm.str(""), .default);
    try vm.defineValue(o, "response", try vm.str(""), .default);
    try vm.defineValue(o, "responseURL", try vm.str(""), .default);
}

fn thisXhr(vm: *Vm, this: Value) Error!*Object {
    if (!this.isObject()) return vm.throwTypeError("Illegal invocation (wrong receiver for thisXhr)");
    return Vm.asObject(this);
}

fn xhrOpen(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisXhr(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const method = try strArg(vm, arg(args, 0), sc.a());
    const raw = try strArg(vm, arg(args, 1), sc.a());
    if (!std.ascii.eqlIgnoreCase(method, "GET") and !std.ascii.eqlIgnoreCase(method, "POST") and !std.ascii.eqlIgnoreCase(method, "HEAD")) return vm.throwError(.SyntaxError, "XMLHttpRequest: only GET and POST are allowed from a page yet");
    const r = resolveRequest(p, raw, sc.a()) orelse return vm.throwError(.SyntaxError, "XMLHttpRequest: not a URL a page can request");
    try vm.defineValue(o, "__method", try vm.str(method), .hidden);
    try vm.defineValue(o, "__url", try vm.str(r.url), .hidden);
    try vm.defineValue(o, "__origin", try vm.str(r.origin), .hidden);
    try vm.defineValue(o, "__ctype", try vm.str(""), .hidden);
    // `open(method, url, async)`: async unless the third says otherwise.
    try vm.defineValue(o, "__async", Value.fromBool(args.len < 3 or vm.toBoolean(args[2])), .hidden);
    try xhrReset(vm, o, 1);
    try xhrHandler(vm, o, "onreadystatechange", "readystatechange");
    return Value.undefined_;
}

/// An XHR event fired at the request object (its `on…` property is
/// called by the dispatch, like any handler property).
fn xhrHandler(vm: *Vm, o: *Object, attr: []const u8, event_name: []const u8) Error!void {
    _ = attr;
    const p = pageOf(vm);
    const ev = try p.newEvent(I.event, event_name, false, false, true);
    _ = p.dispatch(o.asValue(), ev) catch |e| p.reportError(e, event_name);
}

fn xhrSend(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const p = pageOf(vm);
    const o = try thisXhr(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const method_v = try vm.get(o, .{ .atom = try vm.atom("__method") }, this);
    const url_v = try vm.get(o, .{ .atom = try vm.atom("__url") }, this);
    if (!url_v.isString()) return throwDom(vm, .InvalidStateError, "send() before open()");
    // Without waiting when the host can (`__xhrSend`, the prelude's: the
    // states and events as the answer comes); a synchronous one there
    // too, taking its own request alone. Else whole, as below.
    if (p.host.start != null) {
        const xs = try vm.get(vm.global, .{ .atom = try vm.atom("__xhrSend") }, vm.global.asValue());
        if (vm.isCallable(xs)) {
            const async_v = try vm.get(o, .{ .atom = try vm.atom("__async") }, this);
            const sync = async_v.isBool() and !async_v.asBool();
            const went = try vm.call(xs, vm.global.asValue(), &.{ this, method_v, url_v, arg(args, 0), Value.fromBool(sync) });
            if (went.isBool() and went.asBool()) return Value.undefined_;
        }
    }
    const origin_v = try vm.get(o, .{ .atom = try vm.atom("__origin") }, this);
    const req: Request = .{ .url = try strArg(vm, url_v, sc.a()), .post = std.ascii.eqlIgnoreCase(try strArg(vm, method_v, sc.a()), "POST"), .body = if (arg(args, 0).isNullish()) "" else try strArg(vm, arg(args, 0), sc.a()), .origin = if (origin_v.isString()) try strArg(vm, origin_v, sc.a()) else "" };
    var out: Response = .{};
    const ok = doRequest(p, req, sc.a(), &out);
    try vm.defineValue(o, "readyState", Value.fromInt(4), .default);
    if (ok) {
        try vm.defineValue(o, "status", Value.fromInt(out.status), .default);
        try vm.defineValue(o, "statusText", try vm.str(statusText(out.status)), .default);
        try vm.defineValue(o, "responseText", try vm.str(out.body), .default);
        try vm.defineValue(o, "responseURL", try vm.str(out.url), .default);
        try vm.defineValue(o, "__ctype", try vm.str(out.content_type), .hidden);
        // `responseType` "json" parses; anything else is the text.
        const rt = try vm.get(o, .{ .atom = try vm.atom("responseType") }, this);
        var response = try vm.str(out.body);
        if (rt.isString() and std.mem.eql(u8, try strArg(vm, rt, sc.a()), "json")) {
            const json = try vm.get(vm.global, .{ .atom = try vm.atom("JSON") }, vm.global.asValue());
            const parse = try vm.get(Vm.asObject(json), .{ .atom = try vm.atom("parse") }, json);
            response = vm.call(parse, json, &.{response}) catch |e| switch (e) {
                error.OutOfMemory => return e,
                error.Exception => blk: {
                    vm.exception = Value.undefined_;
                    break :blk Value.null_;
                },
            };
        }
        try vm.defineValue(o, "response", response, .default);
        try xhrHandler(vm, o, "onreadystatechange", "readystatechange");
        try xhrHandler(vm, o, "onload", "load");
    } else {
        p.logf(.err, "script: XMLHttpRequest {s}: {s}", .{ req.url, out.refused });
        try xhrHandler(vm, o, "onreadystatechange", "readystatechange");
        try xhrHandler(vm, o, "onerror", "error");
    }
    try xhrHandler(vm, o, "onloadend", "loadend");
    return Value.undefined_;
}

/// `abort()`: a request on its way is let go, with its `abort` events
/// (the prelude's `__xhrAbort`); one made whole is over already.
fn xhrAbort(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    _ = try thisXhr(vm, this);
    const xa = try vm.get(vm.global, .{ .atom = try vm.atom("__xhrAbort") }, vm.global.asValue());
    if (vm.isCallable(xa)) _ = try vm.call(xa, vm.global.asValue(), &.{this});
    return Value.undefined_;
}

/// The headers the host let a request's script read (`__hdrs`, "name:
/// value" lines from the head), or null from a host that sends none.
fn xhrHeaderLines(vm: *Vm, o: *Object, this: Value, a: std.mem.Allocator) Error!?[]const u8 {
    const v = try vm.get(o, .{ .atom = try vm.atom("__hdrs") }, this);
    if (!v.isString() or Vm.asString(v).len == 0) return null;
    return try strArg(vm, v, a);
}

/// XHR §3.6.5: the named header's values, joined by ", "; null when the
/// answer has none (or the host did not let the script see it).
fn xhrGetResponseHeader(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    const o = try thisXhr(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    const name = try strArg(vm, arg(args, 0), sc.a());
    if (try xhrHeaderLines(vm, o, this, sc.a())) |lines| {
        var out: std.ArrayList(u8) = .empty;
        var found = false;
        var it = std.mem.splitSequence(u8, lines, "\r\n");
        while (it.next()) |l| {
            const c = std.mem.indexOfScalar(u8, l, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, l[0..c], " "), name)) continue;
            if (found) try out.appendSlice(sc.a(), ", ");
            found = true;
            try out.appendSlice(sc.a(), std.mem.trim(u8, l[c + 1 ..], " \t"));
        }
        return if (found) jsStr(vm, out.items) else Value.null_;
    }
    if (!std.ascii.eqlIgnoreCase(name, "content-type")) return Value.null_;
    const ct = try vm.get(o, .{ .atom = try vm.atom("__ctype") }, this);
    return if (ct.isString() and Vm.asString(ct).len > 0) ct else Value.null_;
}

/// XHR §3.6.5: every header the script may see, "name: value" lines.
fn xhrGetAllResponseHeaders(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    const o = try thisXhr(vm, this);
    var sc = Scratch.init(vm);
    defer sc.deinit();
    if (try xhrHeaderLines(vm, o, this, sc.a())) |lines| return jsStr(vm, lines);
    const ct = try vm.get(o, .{ .atom = try vm.atom("__ctype") }, this);
    if (!ct.isString() or Vm.asString(ct).len == 0) return jsStr(vm, "");
    return jsStr(vm, try std.fmt.allocPrint(sc.a(), "content-type: {s}\r\n", .{try strArg(vm, ct, sc.a())}));
}

// ----------------------------------------------------------------- tests

const TestHost = struct {
    lines: std.ArrayList(u8) = .empty,
    a: std.mem.Allocator,
    scrolled_to: [2]f64 = .{ 0, 0 },
    navigated: std.ArrayList(u8) = .empty,
    changes: std.ArrayList(u8) = .empty,
    /// The page, for how a URL changed (`url_change`, `history_index`).
    page: ?*const Page = null,
    submitted: ?NodeId = null,
    activated: ?NodeId = null,
    /// A tiny in-memory store: key/value pairs per test host.
    store: std.ArrayList([2][]u8) = .empty,
    session_store: std.ArrayList([2][]u8) = .empty,
    cookie: std.ArrayList(u8) = .empty,
    /// A directory whose files answer fetches and requests by the URL's
    /// last segment (the Acid3 support files), and what was read.
    dir: ?[]const u8 = null,
    served: std.ArrayList([]u8) = .empty,
    /// The page's document and the user-agent sheet: `computed` runs
    /// the cascade over them, as the page's layout would.
    doc: ?*dom.Document = null,
    ua: ?*const stylelib.Sheet = null,
    /// Requests a script started without waiting (`start`), by id, as
    /// "METHOD url body"; the test delivers their answers itself
    /// (`Page.netDeliver`). What was aborted, and the notes.
    started: std.ArrayList(u8) = .empty,
    /// Each started request's document slot (`Page.requestDoc`), and
    /// "n" when it is no-cors.
    start_docs: std.ArrayList(u8) = .empty,
    n_started: u32 = 0,
    aborted: std.ArrayList(u8) = .empty,
    notes: std.ArrayList(u8) = .empty,
    mpage: ?*Page = null,
    /// Frames: what was navigated (`frameLoad`), and the markup another
    /// origin's frame document has.
    frames_asked: std.ArrayList(u8) = .empty,
    frame_doc: ?[]const u8 = null,
    /// The frame slot each storage operation was asked for.
    storage_docs: std.ArrayList(u8) = .empty,
    fn start(ctx: *anyopaque, abs_url: []const u8, post: bool, body_text: []const u8, _: []const u8, headers: []const u8, keepalive: bool, detached: bool, _: Creds, no_cors: bool) ?u32 {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        // The document the request is for, as the host would be told.
        if (h.mpage) |mp| {
            var db: [8]u8 = undefined;
            h.start_docs.appendSlice(h.a, std.fmt.bufPrint(&db, "{d}{s};", .{ mp.requestDoc(), if (no_cors) "n" else "" }) catch "") catch {};
        }
        const line = std.fmt.allocPrint(h.a, "{d}:{s} {s} {s}{s}{s}{s}{s};", .{ h.n_started, if (post) "POST" else "GET", abs_url, body_text, if (keepalive) " keepalive" else "", if (detached) " beacon" else "", if (headers.len > 0) " | " else "", headers }) catch return null;
        defer h.a.free(line);
        h.started.appendSlice(h.a, line) catch return null;
        h.n_started += 1;
        return h.n_started - 1;
    }
    fn abortReq(ctx: *anyopaque, id: u32) void {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        const line = std.fmt.allocPrint(h.a, "{d};", .{id}) catch return;
        defer h.a.free(line);
        h.aborted.appendSlice(h.a, line) catch {};
    }
    fn noteReq(ctx: *anyopaque, id: u32, what: []const u8) void {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        const line = std.fmt.allocPrint(h.a, "{d}:{s};", .{ id, what }) catch return;
        defer h.a.free(line);
        h.notes.appendSlice(h.a, line) catch {};
    }
    /// A synchronous request: its whole answer, delivered inside the wait.
    fn waitReq(ctx: *anyopaque, id: u32) void {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        const p = h.mpage orelse return;
        p.netDeliver(id, .{ .head = .{ .status = 200, .url = "http://example.test:8080/sync", .ct = "text/plain", .redirected = false } }, true);
        p.netDeliver(id, .{ .chunk = "sync " }, true);
        p.netDeliver(id, .{ .chunk = "body" }, true);
        p.netDeliver(id, .{ .end = null }, true);
    }
    fn serveFile(h: *TestHost, abs_url: []const u8) ?[]const u8 {
        const dir = h.dir orelse return null;
        const path_end = std.mem.indexOfAny(u8, abs_url, "?#") orelse abs_url.len;
        const path = abs_url[0..path_end];
        const name = path[(std.mem.lastIndexOfScalar(u8, path, '/') orelse return null) + 1 ..];
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '.') == null) return null;
        var pbuf: [512]u8 = undefined;
        const full = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ dir, name }) catch return null;
        const text = std.Io.Dir.cwd().readFileAlloc(std.testing.io, full, h.a, .limited(4 << 20)) catch return null;
        h.served.append(h.a, text) catch {
            h.a.free(text);
            return null;
        };
        return text;
    }
    fn log(ctx: *anyopaque, level: Level, text: []const u8) void {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        h.lines.appendSlice(h.a, @tagName(level)) catch {};
        h.lines.append(h.a, ':') catch {};
        h.lines.appendSlice(h.a, text) catch {};
        h.lines.append(h.a, '\n') catch {};
    }
    /// Every element is a 100×20 box at (8, 8 + 30·id).
    fn rect(ctx: *anyopaque, id: NodeId) ?[4]f64 {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        // A frame is as big as its style attribute says, else 0×0 (the
        // page hides its frames); anything else a nominal box.
        if (h.doc) |doc| if (doc.isHtml(id, "iframe")) {
            var w: f64 = 0;
            var ht: f64 = 0;
            if (doc.getAttr(id, "style")) |st| {
                var it = std.mem.splitScalar(u8, st, ';');
                while (it.next()) |decl| {
                    const colon = std.mem.indexOfScalar(u8, decl, ':') orelse continue;
                    const k = std.mem.trim(u8, decl[0..colon], " ");
                    const v = std.mem.trim(u8, decl[colon + 1 ..], " ");
                    const px = if (std.mem.endsWith(u8, v, "px")) std.fmt.parseFloat(f64, v[0 .. v.len - 2]) catch 0 else 0;
                    if (std.mem.eql(u8, k, "width")) w = px else if (std.mem.eql(u8, k, "height")) ht = px;
                }
            }
            return .{ 0, 0, w, ht };
        };
        return .{ 8, 8 + 30 * @as(f64, @floatFromInt(id)), 100, 20 };
    }
    fn computed(ctx: *anyopaque, id: NodeId, name: []const u8, buf: []u8) ?[]const u8 {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        if (h.doc) |doc| if (h.ua) |ua| {
            var arena = std.heap.ArenaAllocator.init(h.a);
            defer arena.deinit();
            const a = arena.allocator();
            const env: stylelib.Env = .{ .width = 1024, .height = 768 };
            const sheets = stylelib.collectDocumentSheetsWith(a, doc, env, ua.*) catch return null;
            const styles = stylelib.compute(a, doc, sheets, env) catch return null;
            if (id < styles.computed.len) if (stylelib.propertyText(styles.get(id), name, buf)) |t| return t;
        };
        if (std.mem.eql(u8, name, "display")) return std.fmt.bufPrint(buf, "block", .{}) catch null;
        if (std.mem.eql(u8, name, "color")) return std.fmt.bufPrint(buf, "rgb(0, 0, 0)", .{}) catch null;
        return null;
    }
    fn computedPseudo(ctx: *anyopaque, id: NodeId, pe: u8, name: []const u8, buf: []u8) ?[]const u8 {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        const doc = h.doc orelse return null;
        const ua = h.ua orelse return null;
        var arena = std.heap.ArenaAllocator.init(h.a);
        defer arena.deinit();
        const a = arena.allocator();
        const env: stylelib.Env = .{ .width = 1024, .height = 768 };
        const sheets = stylelib.collectDocumentSheetsWith(a, doc, env, ua.*) catch return null;
        const styles = stylelib.compute(a, doc, sheets, env) catch return null;
        if (id >= styles.computed.len) return null;
        return stylelib.pseudoPropertyText(&styles, id, @enumFromInt(pe), name, buf);
    }
    fn scroll(ctx: *anyopaque, x: f64, y: f64) void {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        h.scrolled_to = .{ x, y };
    }
    fn fetch(ctx: *anyopaque, abs_url: []const u8) ?[]const u8 {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        if (h.dir != null) return h.serveFile(abs_url);
        if (std.mem.endsWith(u8, abs_url, "/lib/greet.js")) return "import { name } from './name.js'; export function greet() { return 'hi ' + name; } export default 42;";
        if (std.mem.endsWith(u8, abs_url, "/lib/name.js")) return "export const name = 'moss';";
        if (std.mem.endsWith(u8, abs_url, "/late.js")) return "export const late = 'late';";
        if (std.mem.endsWith(u8, abs_url, "/hole/b.js")) return "import './gone.js'; export const b = 1;";
        if (std.mem.endsWith(u8, abs_url, "/classic.js")) return "var fromClassic = 'classic';";
        if (std.mem.endsWith(u8, abs_url, "/defer1.js")) return "order.push('defer:' + document.readyState);";
        if (std.mem.endsWith(u8, abs_url, "/async1.js")) return "order.push('async');";
        if (std.mem.endsWith(u8, abs_url, "/frame.html")) return "<html><body><p id='fp'>in the frame</p><script>parent.got = (typeof top.marker) + ':' + (Array === parent.Array ? 'same' : 'own') + ':' + (frameElement.tagName) + ':' + document.getElementById('fp').textContent; parent.count = (parent.count || 0) + 1; window.fromFrame = 7;</script></body></html>";
        return null;
    }
    /// A frame's navigation, as a page host answers it: documents of
    /// two origins (`other.test` is cross-origin to the page's
    /// `example.test`), one that forbids framing, and the rest as
    /// `fetch` has them. What was asked is kept in `frames_asked`.
    fn frameLoad(ctx: *anyopaque, a: std.mem.Allocator, abs_url: []const u8, parent: u4, slot: u4, policy: u3, out: *Response) bool {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        const line = std.fmt.allocPrint(h.a, "{s} from {d} as {d} policy {d};", .{ abs_url, parent, slot, policy }) catch return false;
        defer h.a.free(line);
        h.frames_asked.appendSlice(h.a, line) catch {};
        if (std.mem.indexOf(u8, abs_url, "/deny") != null) {
            out.refused = "framing";
            return false;
        }
        const body: []const u8 = if (h.frame_doc) |d| (if (std.mem.indexOf(u8, abs_url, "other.test") != null) d else null) orelse "" else "";
        out.body = if (body.len > 0) body else (fetch(ctx, abs_url) orelse "");
        out.url = a.dupe(u8, abs_url) catch return false;
        out.status = 200;
        out.content_type = "text/html";
        return true;
    }
    fn navigate(ctx: *anyopaque, abs_url: []const u8) void {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        h.navigated.appendSlice(h.a, abs_url) catch {};
        h.navigated.append(h.a, ';') catch {};
    }
    fn changed(ctx: *anyopaque, what: Changed, text: []const u8) void {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        h.changes.appendSlice(h.a, @tagName(what)) catch {};
        if (what == .url) if (h.page) |p| {
            const how = std.fmt.allocPrint(h.a, "({s} {d})", .{ @tagName(p.url_change), p.history_index }) catch "";
            defer h.a.free(how);
            h.changes.appendSlice(h.a, how) catch {};
        };
        h.changes.append(h.a, '=') catch {};
        h.changes.appendSlice(h.a, text) catch {};
        h.changes.append(h.a, ';') catch {};
    }
    fn submit(ctx: *anyopaque, form: NodeId) void {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        h.submitted = form;
    }
    fn activate(ctx: *anyopaque, id: NodeId) void {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        h.activated = id;
    }
    /// Canned answers: /data.json is JSON, /missing is a 404, /refuse is
    /// refused by policy, anything else echoes its URL and body.
    fn storage(ctx: *anyopaque, op: StorageOp, session: bool, key: []const u8, value: []const u8, buf: []u8) StorageResult {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        const store = if (session) &h.session_store else &h.store;
        if (h.page) |pg| h.storage_docs.append(h.a, "0123456789abcdef"[pg.requestDoc()]) catch {};
        switch (op) {
            .cookie_enabled => return .{ .count = 1 },
            .cookie_get => {
                @memcpy(buf[0..h.cookie.items.len], h.cookie.items);
                return .{ .text = buf[0..h.cookie.items.len] };
            },
            .cookie_set => {
                h.cookie.clearRetainingCapacity();
                h.cookie.appendSlice(h.a, value) catch {};
                return .ok;
            },
            .usage => {
                var n: u32 = 0;
                for (store.items) |kv| n += @intCast(kv[0].len + kv[1].len);
                return .{ .count = n };
            },
            else => {},
        }
        var found: ?usize = null;
        for (store.items, 0..) |kv, i| if (std.mem.eql(u8, kv[0], key)) {
            found = i;
        };
        switch (op) {
            .get => {
                const i = found orelse return .none;
                const v = store.items[i][1];
                const n = @min(v.len, buf.len);
                @memcpy(buf[0..n], v[0..n]);
                return .{ .text = buf[0..n] };
            },
            .set => {
                if (key.len + value.len > 64) return .quota;
                const v = h.a.dupe(u8, value) catch return .quota;
                if (found) |i| {
                    h.a.free(store.items[i][1]);
                    store.items[i][1] = v;
                } else {
                    const k = h.a.dupe(u8, key) catch return .quota;
                    store.append(h.a, .{ k, v }) catch return .quota;
                }
                return .ok;
            },
            .remove => {
                if (found) |i| {
                    const kv = store.orderedRemove(i);
                    h.a.free(kv[0]);
                    h.a.free(kv[1]);
                }
                return .ok;
            },
            .clear => {
                for (store.items) |kv| {
                    h.a.free(kv[0]);
                    h.a.free(kv[1]);
                }
                store.clearRetainingCapacity();
                return .ok;
            },
            .key_at => {
                const n = std.fmt.parseInt(usize, key, 10) catch return .none;
                if (n >= store.items.len) return .none;
                const k = store.items[n][0];
                @memcpy(buf[0..k.len], k);
                return .{ .text = buf[0..k.len] };
            },
            .length => return .{ .count = @intCast(store.items.len) },
            else => return .none,
        }
    }
    fn request(ctx: *anyopaque, a: std.mem.Allocator, abs_url: []const u8, post: bool, body: []const u8, origin: []const u8, out: *Response) bool {
        out.url = abs_url;
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        if (h.dir != null) {
            const text = h.serveFile(abs_url) orelse {
                out.status = 404;
                out.content_type = "text/plain";
                out.body = "no such file";
                return true;
            };
            out.status = 200;
            out.content_type = if (std.mem.endsWith(u8, abs_url, ".xml")) "text/xml" else if (std.mem.endsWith(u8, abs_url, ".css")) "text/css" else if (std.mem.endsWith(u8, abs_url, ".html")) "text/html" else if (std.mem.endsWith(u8, abs_url, ".png")) "image/png" else "application/octet-stream";
            out.body = text;
            return true;
        }
        // Another origin: allowed only with the origin sent (the broker
        // would check the answer's header); this one answers by echo.
        if (std.mem.indexOf(u8, abs_url, "elsewhere.test") != null) {
            if (origin.len == 0) {
                out.refused = "no origin";
                return false;
            }
            out.status = 200;
            out.content_type = "text/plain";
            out.body = std.fmt.allocPrint(a, "cors from {s}", .{origin}) catch return false;
            return true;
        }
        if (std.mem.endsWith(u8, abs_url, "/data.json")) {
            out.status = 200;
            out.content_type = "application/json";
            out.body = "{\"n\": 7}";
            return true;
        }
        if (std.mem.endsWith(u8, abs_url, "/missing")) {
            out.status = 404;
            out.content_type = "text/plain";
            out.body = "no such page";
            return true;
        }
        if (std.mem.endsWith(u8, abs_url, "/refuse")) {
            out.refused = "policy";
            return false;
        }
        out.status = 200;
        out.content_type = "text/plain; charset=utf-8";
        out.body = std.fmt.allocPrint(a, "{s} {s} {s}", .{ if (post) "POST" else "GET", abs_url, body }) catch return false;
        return true;
    }
};

const heapalloc = @import("../heapalloc.zig");

const TestPage = struct {
    /// Evaluate `source`; an uncaught error fails the test with its text.
    fn evalOk(tp: *TestPage, source: []const u8) !void {
        const out = tp.page.evalText(source, std.testing.allocator) orelse return;
        defer std.testing.allocator.free(out);
        if (std.mem.startsWith(u8, out, "error:")) {
            std.debug.print("eval: {s}\n", .{out});
            return error.TestUnexpectedResult;
        }
    }

    arena: std.heap.ArenaAllocator,
    region: []u8,
    vm: *Vm,
    doc: *dom.Document,
    page: Page,
    host: *TestHost,
    ua: stylelib.Sheet,

    fn open(markup: []const u8) !*TestPage {
        return openIn(markup, true);
    }

    /// The document in a `heapalloc` heap, as the page domain keeps it:
    /// a free of what the heap never gave is a fault there, where the
    /// arena `open` uses takes any free in silence.
    fn openOnHeap(markup: []const u8) !*TestPage {
        return openIn(markup, true);
    }

    fn openIn(markup: []const u8, on_heap: bool) !*TestPage {
        return openSized(markup, on_heap, 24 << 20);
    }

    /// With a cell heap of `test_region` bytes (a memory case's small one).
    fn openSized(markup: []const u8, on_heap: bool, test_region: usize) !*TestPage {
        const ta = std.testing.allocator;
        const tp = try ta.create(TestPage);
        tp.arena = std.heap.ArenaAllocator.init(ta);
        var doc_a = tp.arena.allocator();
        if (on_heap) {
            const heap = try tp.arena.allocator().create(heapalloc.Allocator);
            heap.* = heapalloc.Allocator.init(try tp.arena.allocator().alignedAlloc(u8, .@"16", 8 << 20));
            doc_a = heap.allocator();
        }
        tp.region = try ta.alloc(u8, test_region); // the page domain's size: a frame realm costs a set of intrinsics
        tp.vm = try ta.create(Vm);
        try tp.vm.init(tp.region, ta);
        tp.doc = try html.parse(doc_a, markup, .{ .scripting = true });
        tp.host = try ta.create(TestHost);
        tp.host.* = .{ .a = ta };
        tp.ua = try stylelib.parseSheet(tp.arena.allocator(), stylelib.ua_sheet, .user_agent, .{ .width = 1024, .height = 768 });
        tp.host.doc = tp.doc;
        tp.host.ua = &tp.ua;
        tp.host.page = &tp.page;
        try tp.page.init(tp.vm, tp.doc, ta, .{ .ctx = tp.host, .log = TestHost.log, .rect = TestHost.rect, .computed = TestHost.computed, .computed_pseudo = TestHost.computedPseudo, .scroll = TestHost.scroll, .request = TestHost.request, .fetch = TestHost.fetch, .frame_load = TestHost.frameLoad, .navigate = TestHost.navigate, .changed = TestHost.changed, .submit = TestHost.submit, .activate = TestHost.activate, .storage = TestHost.storage, .ua_sheet = &tp.ua });
        try tp.page.setUrl("http://example.test:8080/dir/page.html?q=1#top");
        tp.page.log_caught = false;
        return tp;
    }

    fn close(tp: *TestPage) void {
        const ta = std.testing.allocator;
        tp.page.deinit();
        tp.vm.deinit();
        ta.destroy(tp.vm);
        ta.free(tp.region);
        tp.host.lines.deinit(ta);
        tp.host.navigated.deinit(ta);
        tp.host.changes.deinit(ta);
        for (tp.host.store.items) |kv| {
            ta.free(kv[0]);
            ta.free(kv[1]);
        }
        tp.host.store.deinit(ta);
        for (tp.host.session_store.items) |kv| {
            ta.free(kv[0]);
            ta.free(kv[1]);
        }
        tp.host.session_store.deinit(ta);
        tp.host.cookie.deinit(ta);
        for (tp.host.served.items) |t| ta.free(t);
        tp.host.served.deinit(ta);
        tp.host.started.deinit(ta);
        tp.host.start_docs.deinit(ta);
        tp.host.aborted.deinit(ta);
        tp.host.notes.deinit(ta);
        tp.host.frames_asked.deinit(ta);
        tp.host.storage_docs.deinit(ta);
        ta.destroy(tp.host);
        tp.arena.deinit();
        ta.destroy(tp);
    }

    fn body(tp: *TestPage) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        var w = tp.doc.walk(dom.document_id);
        while (w.next()) |id| if (tp.doc.isHtml(id, "body")) {
            try html.serialize(tp.arena.allocator(), tp.doc, id, &out);
            break;
        };
        return out.items;
    }
};

test "script: inline scripts run in order and change the document" {
    const tp = try TestPage.open(
        \\<!DOCTYPE html><html><head><title>  A   page </title></head><body>
        \\<div id="root" class="a b"><p>one</p></div>
        \\<script>
        \\  var root = document.getElementById('root');
        \\  var p = document.createElement('p');
        \\  p.textContent = 'two';
        \\  p.setAttribute('data-n', 2);
        \\  root.appendChild(p);
        \\  root.classList.add('c');
        \\  root.classList.remove('a');
        \\  console.log(document.title, root.children.length, root.className, root.classList.contains('c'));
        \\</script>
        \\<script>
        \\  console.log(document.querySelectorAll('#root p').length, document.querySelector('p[data-n]').textContent);
        \\  document.body.insertAdjacentHTML('beforeend', '<ul><li>x</li><li>y</li></ul>');
        \\  console.log(document.body.lastElementChild.tagName, document.body.lastElementChild.children[1].innerHTML);
        \\  document.title = 'Changed';
        \\  console.log(location.hostname, location.port, location.pathname, location.search, location.hash, document.URL === location.href);
        \\  console.log(root === document.getElementById('root'), root.parentNode === document.body, root instanceof HTMLElement, root instanceof Node, document instanceof Document);
        \\  console.log(Object.prototype.toString.call(root), root.nodeType, root.nodeName, root.firstChild.nodeName, Node.ELEMENT_NODE);
        \\</script>
        \\</body></html>
    );
    defer tp.close();
    tp.page.runScripts();
    try std.testing.expectEqualStrings(
        \\log:A page 2 b c true
        \\log:2 two
        \\log:UL y
        \\log:example.test 8080 /dir/page.html ?q=1 #top true
        \\log:true true true true true
        \\log:[object HTMLElement] 1 DIV P 1
        \\
    , tp.host.lines.items);
    try std.testing.expect(tp.page.takeDirty());
    try std.testing.expect(!tp.page.takeDirty());
    const b = try tp.body();
    try std.testing.expect(std.mem.indexOf(u8, b, "<p data-n=\"2\">two</p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, b, "class=\"b c\"") != null);
    try std.testing.expectEqual(@as(u32, 2), tp.page.scripts_run);
    try std.testing.expectEqual(@as(u32, 0), tp.page.script_errors);
    try std.testing.expectEqual(ReadyState.complete, tp.page.ready_state);
}

test "script: a change outside the document asks no relayout; one inside is named" {
    const tp = try TestPage.open(
        \\<!DOCTYPE html><html><body><div id="root" class="a"><p>one</p></div>
        \\<script>
        \\  window.root = document.getElementById('root');
        \\  window.built = document.createElement('section');
        \\</script>
        \\</body></html>
    );
    defer tp.close();
    tp.page.runScripts();
    _ = tp.page.takeDirty();
    _ = tp.page.takeKeyRoots();
    // A fragment filled before it is inserted, a template's content, the
    // same value set again: nothing laid out can see them.
    tp.page.runSource(
        \\built.className = 'x'; built.appendChild(document.createElement('b')).textContent = 't';
        \\var t = document.createElement('template'); t.innerHTML = '<i class=y>z</i>';
        \\root.setAttribute('class', 'a');
    , "outside");
    try std.testing.expect(!tp.page.takeDirty());
    try std.testing.expectEqual(@as(usize, 0), tp.page.takeKeyRoots().?.len);
    // A class on an element in the document: dirty, named, and its
    // subtree is where new keys may be.
    tp.page.runSource("root.classList.add('on');", "inside");
    try std.testing.expect(tp.page.takeDirty());
    var buf: [256]u8 = undefined;
    const said = tp.page.describeTaken(&buf);
    try std.testing.expect(std.mem.startsWith(u8, said, "attribute class <div id=root>"));
    try std.testing.expect(!tp.page.taken_unseen);
    const roots = tp.page.takeKeyRoots().?;
    try std.testing.expectEqual(@as(usize, 1), roots.len);
    // The built section inserted: its subtree is the root to read.
    tp.page.runSource("document.body.appendChild(built);", "insert");
    try std.testing.expect(tp.page.takeDirty());
    try std.testing.expectEqual(@as(usize, 1), tp.page.takeKeyRoots().?.len);
    // A picture's source paints where no box changes.
    tp.page.runSource("var im = document.createElement('img'); document.body.appendChild(im); im.src = 'x.png';", "img");
    try std.testing.expect(tp.page.takeDirty());
    try std.testing.expect(tp.page.taken_unseen);
}

test "script: events dispatch in phases, bubble, cancel, and a click reaches the page" {
    const tp = try TestPage.open(
        \\<body><div id="outer"><button id="b">Go</button></div><a id="l" href="/x">link</a>
        \\<script>
        \\  var seq = [];
        \\  var outer = document.getElementById('outer'), b = document.getElementById('b');
        \\  window.addEventListener('click', function (e) { seq.push('w-cap:' + e.eventPhase); }, true);
        \\  document.addEventListener('click', function (e) { seq.push('d:' + e.eventPhase); });
        \\  outer.addEventListener('click', function (e) { seq.push('outer:' + (e.target === b) + ':' + (e.currentTarget === outer)); });
        \\  b.addEventListener('click', function (e) { seq.push('b1'); }, { once: true });
        \\  b.addEventListener('click', function (e) { seq.push('b2:' + e.isTrusted + ':' + e.type); });
        \\  document.getElementById('l').addEventListener('click', function (e) { e.preventDefault(); });
        \\  document.addEventListener('DOMContentLoaded', function () { seq.push('dcl:' + document.readyState); });
        \\  window.addEventListener('load', function () { seq.push('load:' + document.readyState); });
        \\  var custom = 0;
        \\  outer.addEventListener('ping', function (e) { custom = e.detail.n; e.stopPropagation(); });
        \\  document.addEventListener('ping', function () { custom = -1; });
        \\  var r = b.dispatchEvent(new CustomEvent('ping', { bubbles: true, detail: { n: 7 } }));
        \\  seq.push('ping:' + custom + ':' + r);
        \\  var ev = new Event('x', { cancelable: true });
        \\  var target = new EventTarget();
        \\  target.addEventListener('x', function (e) { e.preventDefault(); });
        \\  seq.push('et:' + target.dispatchEvent(ev) + ':' + ev.defaultPrevented);
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    // The page's click on the button, then a second (the once listener gone).
    var w = tp.doc.walk(dom.document_id);
    var button: NodeId = 0;
    var link: NodeId = 0;
    while (w.next()) |id| {
        if (tp.doc.isHtml(id, "button")) button = id;
        if (tp.doc.isHtml(id, "a")) link = id;
    }
    try std.testing.expect(tp.page.click(button));
    try std.testing.expect(tp.page.click(button));
    try std.testing.expect(!tp.page.click(link));
    tp.page.runSource("console.log(seq.join(' '))", "check");
    try std.testing.expectEqualStrings(
        \\log:ping:7:true et:false:true dcl:interactive load:complete w-cap:1 b1 b2:true:click outer:true:true d:3 w-cap:1 b2:true:click outer:true:true d:3 w-cap:1 d:3
        \\
    , tp.host.lines.items);
}

test "script: errors are reported and do not stop the next script, timers run when due" {
    const tp = try TestPage.open(
        \\<body><script>throw new TypeError('boom');</script>
        \\<script>this is not js</script>
        \\<script>
        \\  var order = [];
        \\  setTimeout(function (a, b) { order.push('t2:' + a + b); }, 20, 'x', 'y');
        \\  var t = setTimeout(function () { order.push('never'); }, 5);
        \\  clearTimeout(t);
        \\  setTimeout(function () { order.push('t1'); Promise.resolve().then(function () { order.push('micro'); }); }, 10);
        \\  var n = 0; var iv = setInterval(function () { order.push('iv' + (++n)); if (n === 2) clearInterval(iv); }, 15);
        \\  requestAnimationFrame(function (ts) { order.push('raf:' + (ts >= 0)); });
        \\  queueMicrotask(function () { order.push('qm'); });
        \\  console.log('ready');
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    try std.testing.expectEqual(@as(u32, 2), tp.page.script_errors);
    try std.testing.expect(std.mem.indexOf(u8, tp.host.lines.items, "err:script: uncaught TypeError: boom") != null);
    try std.testing.expect(std.mem.indexOf(u8, tp.host.lines.items, "err:script: SyntaxError:") != null);
    try std.testing.expect(std.mem.indexOf(u8, tp.host.lines.items, "log:ready") != null);
    try std.testing.expectEqual(@as(usize, 4), tp.page.pendingTimers());
    try std.testing.expectEqual(@as(f64, 0), tp.page.nextDue().?);
    tp.page.fake_now = 12;
    try std.testing.expect(tp.page.runDue(12));
    tp.page.fake_now = 40;
    try std.testing.expect(tp.page.runDue(40));
    // The interval fired once at 40 and rescheduled from then: due at 55.
    try std.testing.expectEqual(@as(usize, 1), tp.page.pendingTimers());
    try std.testing.expect(!tp.page.runDue(50));
    tp.page.fake_now = 60;
    try std.testing.expect(tp.page.runDue(60));
    try std.testing.expectEqual(@as(usize, 0), tp.page.pendingTimers());
    tp.page.runSource("console.log(order.join(' '))", "check");
    try std.testing.expect(std.mem.endsWith(u8, tp.host.lines.items, "log:qm raf:true t1 micro iv1 t2:xy iv2\n"));
}

/// 2026-12-17T21:28:02.402Z: the wall clock for the relative-time test.
fn testWall() f64 {
    return 1797542882402;
}

test "script: an SVG element's attributes keep their case; an HTML element's are lowercased" {
    // A framework sets a bound `viewBox` by setAttribute (2026-12-19: a
    // site's icons were drawn without one, clipped to a corner).
    const tp = try TestPage.open(
        \\<body><div id=d></div><script>
        \\  var d = document.getElementById('d');
        \\  d.innerHTML = '<svg width="16" height="16"><path d="M0 0h20v20z"/></svg>';
        \\  var s = d.firstChild;
        \\  s.setAttribute('viewBox', '0 0 20 20'); s.setAttribute('preserveAspectRatio', 'none');
        \\  d.setAttribute('DATA-X', '1');
        \\  console.log(s.getAttribute('viewBox'), s.getAttribute('viewbox'), s.hasAttribute('viewBox'), d.getAttribute('data-x'), d.getAttribute('DATA-X'));
        \\  console.log(d.innerHTML.indexOf('viewBox="0 0 20 20"') > 0, d.innerHTML.indexOf('viewbox') < 0);
        \\  s.toggleAttribute('viewBox'); console.log(s.hasAttribute('viewBox')); s.removeAttribute('preserveAspectRatio'); console.log(s.attributes.length);
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    try std.testing.expectEqualStrings(
        \\log:0 0 20 20 null true 1 1
        \\log:true true
        \\log:false
        \\log:2
        \\
    , tp.host.lines.items);
}

// A site checks `Intl` before trusting compact notation (2026-12-19:
// "3.0k" where Firefox said "3K"): the option matrix, its expected lines
// node's ICU (what Chrome ships).
test "script: Intl.NumberFormat's notations, styles, units, signs and rounding as ICU's English" {
    const tp = try TestPage.open(
        \\<body><script>
        \\  // Each case: [locale, options, values], one line of formats each.
        \\  var cases = [["en",{"notation":"compact"},[684,999,3012,1234,12345,999950,1234567,-2500,7500000000000]],["en",{"notation":"compact","compactDisplay":"long"},[3012,1200000000]],["en",{"notation":"compact","maximumFractionDigits":1},[3012,12345]],["en",{"notation":"scientific"},[12345,0.000123,999950]],["en",{"notation":"engineering"},[12345,0.5]],["en",{"style":"percent","minimumFractionDigits":1},[0.256]],["en",{"style":"currency","currency":"USD","currencySign":"accounting"},[-1234.5]],["en",{"style":"currency","currency":"EUR","currencyDisplay":"code"},[12]],["en",{"style":"currency","currency":"USD","currencyDisplay":"name"},[1,2]],["en",{"style":"currency","currency":"USD","notation":"compact"},[1234567]],["en",{"style":"unit","unit":"kilometer-per-hour"},[50]],["en",{"style":"unit","unit":"day","unitDisplay":"long"},[1,3]],["en",{"style":"unit","unit":"megabyte","unitDisplay":"narrow"},[12.5]],["en",{"style":"unit","unit":"bit","unitDisplay":"long","notation":"scientific"},[10000]],["en",{"signDisplay":"exceptZero"},[0,5,-5]],["en",{"useGrouping":false,"minimumIntegerDigits":3},[12345,7]],["en",{"maximumSignificantDigits":2},[1.2345,98765]],["en",{"maximumFractionDigits":1,"maximumSignificantDigits":2,"roundingPriority":"lessPrecision"},[1.2345]]];
        \\  cases.forEach(function (c) { console.log(c[2].map(function (v) { return new Intl.NumberFormat(c[0], c[1]).format(v); }).join(' | ')); });
        \\  console.log(JSON.stringify(new Intl.NumberFormat('en', { notation: 'compact' }).formatToParts(-1234)));
        \\  console.log((3012).toLocaleString('en', { notation: 'compact', compactDisplay: 'short' }));
        \\  // A site's feature test before it trusts compact notation.
        \\  console.log(new Intl.NumberFormat('en', { style: 'unit', unit: 'bit', unitDisplay: 'long', notation: 'scientific' }).format(1e4) === '1E4 bits');
        \\  try { new Intl.NumberFormat('en', { style: 'unit', unit: 'furlong' }); } catch (e) { console.log(e instanceof RangeError); }
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    try std.testing.expectEqualStrings(
        \\log:684 | 999 | 3K | 1.2K | 12K | 1M | 1.2M | -2.5K | 7.5T
        \\log:3 thousand | 1.2 billion
        \\log:3K | 12.3K
        \\log:1.235E4 | 1.23E-4 | 1E6
        \\log:12.345E3 | 500E-3
        \\log:25.6%
        \\log:($1,234.50)
        \\log:EUR 12.00
        \\log:1.00 US dollars | 2.00 US dollars
        \\log:$1.2M
        \\log:50 km/h
        \\log:1 day | 3 days
        \\log:12.5MB
        \\log:1E4 bits
        \\log:0 | +5 | -5
        \\log:12345 | 007
        \\log:1.2 | 99,000
        \\log:1.2
        \\log:[{"type":"minusSign","value":"-"},{"type":"integer","value":"1"},{"type":"decimal","value":"."},{"type":"fraction","value":"2"},{"type":"compact","value":"K"}]
        \\log:3K
        \\log:true
        \\log:true
        \\
    , tp.host.lines.items);
}

test "script: a popover shows and hides, :popover-open says which, toggle events follow" {
    const tp = try TestPage.open(
        \\<body><div id=p popover>menu</div><div id=q>not one</div><script>
        \\  var p = document.getElementById('p'), log = [];
        \\  p.addEventListener('beforetoggle', function (e) { log.push('before:' + e.newState); });
        \\  p.addEventListener('toggle', function (e) { log.push('toggle:' + e.newState); console.log(log.join(' ')); });
        \\  console.log(p.matches(':popover-open'), getComputedStyle(p).display);
        \\  p.showPopover();
        \\  console.log(p.matches(':popover-open'), getComputedStyle(p).display);
        \\  console.log(p.togglePopover(), p.matches(':popover-open'));
        \\  try { document.getElementById('q').showPopover(); } catch (e) { console.log(e.name); }
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    _ = tp.page.runDue(10);
    try std.testing.expectEqualStrings(
        \\log:false none
        \\log:true block
        \\log:false false
        \\log:NotSupportedError
        \\log:before:open before:closed toggle:open
        \\log:before:open before:closed toggle:open toggle:closed
        \\
    , tp.host.lines.items);
}

test "script: details open by property and by its summary, toggle events, a name group shut" {
    const tp = try TestPage.open(
        \\<body><details id=a name=g><summary id=sa>A</summary>a</details><details id=b name=g><summary id=sb>B</summary><summary id=s2>second</summary>b</details><div id=d></div><script>
        \\  var a = document.getElementById('a'), b = document.getElementById('b'), log = [];
        \\  [a, b].forEach(function (el) { el.addEventListener('toggle', function (e) { log.push(el.id + ':' + e.oldState + '>' + e.newState); }); });
        \\  console.log(a.open, 'open' in a, document.getElementById('d').open);
        \\  a.open = true;
        \\  console.log(a.open, a.hasAttribute('open'));
        \\  b.open = true;
        \\  console.log(a.open, b.open);
        \\  document.getElementById('d').open = 5; console.log(document.getElementById('d').open, document.getElementById('d').hasAttribute('open'));
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    _ = tp.page.runDue(10);
    tp.page.runSource("console.log(log.join(' '))", "check");
    // A click on the first summary toggles; on a second one, nothing.
    var w = tp.doc.walk(dom.document_id);
    var sa: NodeId = 0;
    var s2: NodeId = 0;
    while (w.next()) |id| if (tp.doc.getAttr(id, "id")) |v| {
        if (std.mem.eql(u8, v, "sa")) sa = id;
        if (std.mem.eql(u8, v, "s2")) s2 = id;
    };
    _ = tp.page.click(s2);
    _ = tp.page.click(sa);
    _ = tp.page.runDue(20);
    tp.page.runSource("console.log(a.open, b.open, log.join(' '))", "check");
    try std.testing.expectEqualStrings(
        \\log:false true undefined
        \\log:true true
        \\log:false true
        \\log:5 false
        \\log:a:closed>open a:open>closed b:closed>open
        \\log:true false a:closed>open a:open>closed b:closed>open b:open>closed a:closed>open
        \\
    , tp.host.lines.items);
}

test "script: a date's age in words, from the wall clock and Intl.RelativeTimeFormat's English" {
    const tp = try TestPage.open(
        \\<body><script>
        \\  // A site's time-ago element: an API stamp ("+0000", six fraction
        \\  // digits), its age in the largest unit under the next, in the
        \\  // short style (2026-12-17: "58 years" for "5 hr. ago").
        \\  function ago(ts, style) {
        \\    var d = new Date(ts.replace('+0000', '+00:00')), n = d.getTime() - Date.now(), m = 6e4;
        \\    var u = Math.abs(n) < 60 * m ? ['minute', Math.round(n / m)] : Math.abs(n) < 24 * 60 * m ? ['hour', Math.round(n / (60 * m))] : ['day', Math.round(n / (24 * 60 * m))];
        \\    return new Intl.RelativeTimeFormat('en-US-u-nu-latn', { localeMatcher: 'lookup', numeric: 'always', style: style }).format(u[1], u[0]);
        \\  }
        \\  console.log(ago('2026-12-17T16:28:02.402000+0000', 'short'), '|', ago('2026-12-17T21:25:02.402000+0000', 'long'), '|', ago('2026-12-15T21:28:02.402000+0000', 'narrow'));
        \\  console.log(Date.now() === Date.parse('2026-12-17T21:28:02.402Z'), new Date().getFullYear(), Date.parse('2026-12-17T16:28:02.402000+0000') === Date.UTC(2026, 11, 17, 16, 28, 2, 402));
        \\  var f = function (o) { return new Intl.RelativeTimeFormat('en', o); };
        \\  var s = f({ style: 'short' }), l = f(), nw = f({ style: 'narrow' }), a = f({ numeric: 'auto' }), as = f({ numeric: 'auto', style: 'short' });
        \\  console.log(l.format(-5, 'hours'), '|', l.format(1, 'day'), '|', l.format(-1, 'year'), '|', l.format(1234, 'second'), '|', l.format(-2, 'quarter'));
        \\  console.log(s.format(-5, 'hour'), '|', s.format(-1, 'day'), '|', s.format(3, 'minute'), '|', s.format(-2, 'month'), '|', s.format(-1, 'year'), '|', s.format(2, 'week'), '|', s.format(-3, 'quarter'));
        \\  console.log(nw.format(-5, 'hour'), '|', nw.format(-3, 'day'), '|', nw.format(10, 'second'), '|', nw.format(-1, 'month'));
        \\  console.log(a.format(-1, 'day'), '|', a.format(0, 'day'), '|', a.format(1, 'day'), '|', a.format(-1, 'year'), '|', a.format(0, 'second'), '|', a.format(-2, 'day'), '|', as.format(1, 'month'));
        \\  console.log(JSON.stringify(s.formatToParts(-5, 'hour')), s.resolvedOptions().style);
        \\  try { s.format(1, 'fortnight'); } catch (e) { console.log(e instanceof RangeError); }
        \\</script></body>
    );
    defer tp.close();
    tp.vm.host_wall = testWall;
    tp.page.runScripts();
    try std.testing.expectEqualStrings(
        \\log:5 hr. ago | 3 minutes ago | 2d ago
        \\log:true 2026 true
        \\log:5 hours ago | in 1 day | 1 year ago | in 1,234 seconds | 2 quarters ago
        \\log:5 hr. ago | 1 day ago | in 3 min. | 2 mo. ago | 1 yr. ago | in 2 wk. | 3 qtrs. ago
        \\log:5h ago | 3d ago | in 10s | 1mo ago
        \\log:yesterday | today | tomorrow | last year | now | 2 days ago | next mo.
        \\log:[{"type":"integer","value":"5","unit":"hour"},{"type":"literal","value":" hr. ago"}] short
        \\log:true
        \\
    , tp.host.lines.items);
}

test "script: the style object reads and writes the attribute, computed style and geometry come from the host" {
    const tp = try TestPage.open(
        \\<body><div id="d" style="color: blue; Background-Color : rgb(1, 2, 3)">x</div><p id="q">y</p>
        \\<script>
        \\  var d = document.getElementById('d'), q = document.getElementById('q');
        \\  var out = [];
        \\  out.push(d.style.color, d.style.backgroundColor, d.style.getPropertyValue('background-color'), d.style.length, d.style.item(1), d.style === d.style);
        \\  d.style.color = 'red';
        \\  d.style.setProperty('margin-top', '4px', 'important');
        \\  d.style.cssFloat = 'left';
        \\  out.push(d.getAttribute('style'), d.style.getPropertyPriority('margin-top'), d.style.cssText);
        \\  out.push(d.style.removeProperty('color'), d.style.color, d.style.length);
        \\  d.style.cssText = '';
        \\  out.push(d.hasAttribute('style'));
        \\  q.style.display = 'none';
        \\  out.push(q.outerHTML);
        \\  var cs = getComputedStyle(q);
        \\  out.push(cs.display, cs.color, cs.getPropertyValue('display'), cs.width);
        \\  var r = q.getBoundingClientRect();
        \\  out.push(r.x, r.y, r.width, r.height, r.right, r.bottom, q.offsetWidth, q.clientHeight, q.offsetTop, q.getClientRects().length);
        \\  var threw = false; try { cs.display = 'block'; } catch (e) { threw = e.name === 'NoModificationAllowedError'; }
        \\  out.push(threw);
        \\  window.scrollTo(0, 120); q.scrollIntoView();
        \\  console.log(out.join('|'));
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    try std.testing.expectEqualStrings(
        \\log:blue|rgb(1, 2, 3)|rgb(1, 2, 3)|2|background-color|true|color: red; background-color: rgb(1, 2, 3); margin-top: 4px !important; float: left;|important|color: red; background-color: rgb(1, 2, 3); margin-top: 4px !important; float: left;|red||3|false|<p id="q" style="display: none;">y</p>|none|rgb(0, 0, 0)|none|auto|8|188|100|20|108|208|100|20|188|1|true
        \\
    , tp.host.lines.items);
    // The last scroll asked was scrollIntoView's: the element's top.
    try std.testing.expectEqual(@as(f64, 188), tp.host.scrolled_to[1]);
}

test "script: the root's clientWidth and clientHeight are the viewport's, the body's in quirks mode" {
    for ([_][]const u8{ "<!DOCTYPE html>", "" }, [_][]const u8{ "documentElement", "body" }) |doctype, who| {
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(std.testing.allocator);
        try src.print(std.testing.allocator, "{s}<body><p>y</p><script>var e = document.{s}; console.log(e.clientWidth === innerWidth, e.clientHeight === innerHeight, innerHeight > 0);</script></body>", .{ doctype, who });
        const tp = try TestPage.open(src.items);
        defer tp.close();
        tp.page.runScripts();
        try std.testing.expectEqualStrings("log:true true true\n", tp.host.lines.items);
    }
}

test "script: getComputedStyle reads a ::before and an ::after box" {
    const tp = try TestPage.open(
        \\<head><style>#q::before { content: "ab" attr(id); display: block } #q:after { color: red }</style></head>
        \\<body><p id="q">y</p>
        \\<script>
        \\  var q = document.getElementById('q');
        \\  var b = getComputedStyle(q, '::before'), a = getComputedStyle(q, ':after');
        \\  console.log([b.content, b.display, a.content, a.display, getComputedStyle(q).content].join('|'));
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    try std.testing.expectEqualStrings(
        \\log:"ab" attr(id)|block|none|inline|normal
        \\
    , tp.host.lines.items);
}

test "script: fetch and XMLHttpRequest go through the host, same-origin only" {
    const tp = try TestPage.open(
        \\<body><script>
        \\  var out = [], ps = [];
        \\  ps.push(fetch('/api/data.json').then(function (r) { out.push('f1:' + r.ok + ':' + r.status + ':' + r.url + ':' + r.headers.get('Content-Type')); return r.json(); }).then(function (j) { out.push('json:' + j.n); }));
        \\  ps.push(fetch('missing').then(function (r) { out.push('f2:' + r.ok + ':' + r.status + ':' + r.statusText); return r.text(); }).then(function (t) { out.push('text:' + t); }));
        \\  ps.push(fetch('/post', { method: 'POST', body: 'a=1' }).then(function (r) { return r.text(); }).then(function (t) { out.push('post:' + t); }));
        \\  ps.push(fetch('http://elsewhere.test/x').then(function (r) { return r.text(); }).then(function (t) { out.push('cors:' + t); }));
        \\  ps.push(fetch('/refuse').catch(function (e) { out.push('refused:' + e.message); }));
        \\  var x = new XMLHttpRequest();
        \\  var states = [];
        \\  x.onreadystatechange = function () { states.push(x.readyState); };
        \\  x.addEventListener('load', function (e) { out.push('xhr:' + x.status + ':' + x.responseText + ':' + x.getResponseHeader('content-type') + ':' + (e.target === x)); });
        \\  x.onloadend = function () { out.push('end:' + states.join(',')); };
        \\  x.open('GET', '/thing?q=1');
        \\  x.send();
        \\  var y = new XMLHttpRequest(); y.responseType = 'json'; y.open('GET', '/data.json'); y.send(); out.push('yjson:' + y.response.n);
        \\  var z = new XMLHttpRequest(); var zerr = false; z.onerror = function () { zerr = true; }; z.open('GET', '/refuse'); z.send(); out.push('zerr:' + zerr + ':' + z.status);
        \\  var threw = false; try { new XMLHttpRequest().open('GET', 'http://a b/'); } catch (e) { threw = e.name === 'SyntaxError'; } out.push('xcors:' + threw);
        \\  Promise.all(ps).then(function () { console.log(out.sort().join(' ')); });
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    // A fetch's response is delivered as a task (the network is not
    // synchronous): run the loop's turns.
    while (tp.page.nextDue()) |due| {
        tp.page.fake_now = @max(tp.page.fake_now, due);
        _ = tp.page.runDue(tp.page.fake_now);
    }
    try std.testing.expect(std.mem.indexOf(u8, tp.host.lines.items, "err:script: XMLHttpRequest http://example.test:8080/refuse: policy") != null);
    const last = std.mem.lastIndexOf(u8, tp.host.lines.items, "log:").?;
    try std.testing.expectEqualStrings(
        \\log:cors:cors from http://example.test:8080 end:1,4 f1:true:200:http://example.test:8080/api/data.json:application/json f2:false:404:Not Found json:7 post:POST http://example.test:8080/post a=1 refused:Failed to fetch: policy text:no such page xcors:true xhr:200:GET http://example.test:8080/thing?q=1 :text/plain; charset=utf-8:true yjson:7 zerr:true:0
        \\
    , tp.host.lines.items[last..]);
}

test "script: fetch resolves with the head, its body streams, XHR moves through its states, a beacon waits for nothing" {
    const tp = try TestPage.open(
        \\<body><script>
        \\  var out = [];
        \\  // A fetch resolves when the head comes, before its body.
        \\  fetch('/feed?after=7').then(function (r) { out.push('head:' + r.status + ':' + r.headers.get('content-type') + ':' + r.redirected); return r.text(); }).then(function (t) { out.push('text:' + t); });
        \\  // A body read as a stream: a chunk as each arrives; its request's
        \\  // headers go with it.
        \\  fetch('/stream', { headers: { Accept: 'text/vnd.x.partial+html, text/html;q=0.9', 'X-Retry': 'attempt=0' } }).then(function (r) { var rd = r.body.getReader(); var pump = function () { return rd.read().then(function (x) { if (x.done) { out.push('stream:done'); return; } out.push('chunk:' + x.value.length); return pump(); }); }; return pump(); });
        \\  // Aborted on its way: rejected with the signal's reason.
        \\  var ac = new AbortController();
        \\  fetch('/slow', { signal: ac.signal }).catch(function (e) { out.push('aborted:' + e.name); });
        \\  // JSON that is not: the note says so; the consumer that throws too.
        \\  fetch('/part', { keepalive: true }).then(function (r) { return r.json(); }).catch(function (e) { out.push('json:' + e.name); });
        \\  fetch('/boom').then(function (r) { throw new Error('consumer'); }).catch(function () {});
        \\  var x = new XMLHttpRequest(), states = [];
        \\  x.onreadystatechange = function () { states.push(x.readyState); };
        \\  x.onprogress = function (e) { states.push('p' + e.loaded); };
        \\  x.onload = function () { out.push('xhr:' + x.status + ':' + x.responseText + ':' + states.join(',')); };
        \\  x.open('GET', '/x'); x.setRequestHeader('Accept', 'application/json'); x.send();
        \\  var s = new XMLHttpRequest(); s.open('GET', '/sync', false); s.send(); out.push('sync:' + s.readyState + ':' + s.responseText);
        \\  out.push('beacon:' + navigator.sendBeacon('/b', 'k=v'));
        \\  window.done = function () { console.log(out.join(' ')); };
        \\  ac.abort();
        \\</script></body>
    );
    defer tp.close();
    tp.host.mpage = &tp.page;
    tp.page.host.start = TestHost.start;
    tp.page.host.abort = TestHost.abortReq;
    tp.page.host.note = TestHost.noteReq;
    tp.page.host.wait = TestHost.waitReq;
    tp.page.runScripts();
    try std.testing.expectEqualStrings("0:GET http://example.test:8080/feed?after=7 ;1:GET http://example.test:8080/stream  | accept: text/vnd.x.partial+html, text/html;q=0.9\r\nx-retry: attempt=0;2:GET http://example.test:8080/slow ;3:GET http://example.test:8080/part  keepalive;4:GET http://example.test:8080/boom ;5:GET http://example.test:8080/x  | accept: application/json;6:GET http://example.test:8080/sync ;7:POST http://example.test:8080/b k=v beacon;", tp.host.started.items);
    try std.testing.expectEqualStrings("2;", tp.host.aborted.items);
    const p = &tp.page;
    p.netDeliver(0, .{ .head = .{ .status = 200, .url = "http://example.test:8080/feed?after=7", .ct = "text/html", .redirected = false } }, false);
    p.netDeliver(1, .{ .head = .{ .status = 200, .url = "http://example.test:8080/stream", .ct = "application/octet-stream", .redirected = false } }, false);
    p.netDeliver(1, .{ .chunk = "abc" }, false);
    p.netDeliver(0, .{ .chunk = "<faceplate-partial " }, false);
    p.netDeliver(1, .{ .chunk = "de" }, false);
    p.netDeliver(0, .{ .chunk = "loading=lazy>" }, false);
    p.netDeliver(0, .{ .end = null }, false);
    p.netDeliver(1, .{ .end = null }, false);
    p.netDeliver(3, .{ .head = .{ .status = 200, .url = "http://example.test:8080/part", .ct = "text/html", .redirected = true } }, false);
    p.netDeliver(3, .{ .chunk = "<div>" }, false);
    p.netDeliver(3, .{ .end = null }, false);
    p.netDeliver(4, .{ .head = .{ .status = 500, .url = "http://example.test:8080/boom", .ct = "", .redirected = false } }, false);
    p.netDeliver(4, .{ .end = null }, false);
    p.netDeliver(5, .{ .head = .{ .status = 200, .url = "http://example.test:8080/x", .ct = "text/plain", .redirected = false } }, false);
    p.netDeliver(5, .{ .chunk = "hi" }, false);
    p.netDeliver(5, .{ .end = null }, false);
    try tp.evalOk("done()");
    const last = std.mem.lastIndexOf(u8, tp.host.lines.items, "log:").?;
    try std.testing.expectEqualStrings(
        \\log:sync:4:sync body beacon:true aborted:AbortError head:200:text/html:false chunk:3 chunk:2 text:<faceplate-partial loading=lazy> stream:done json:SyntaxError xhr:200:hi:1,2,3,p2,4
        \\
    , tp.host.lines.items[last..]);
    // How each body was read, and what went wrong with two of them.
    try std.testing.expect(std.mem.indexOf(u8, tp.host.notes.items, "6:read:text (synchronous);") != null);
    try std.testing.expect(std.mem.indexOf(u8, tp.host.notes.items, "0:read:text;") != null);
    try std.testing.expect(std.mem.indexOf(u8, tp.host.notes.items, "1:read:a stream;") != null);
    try std.testing.expect(std.mem.indexOf(u8, tp.host.notes.items, "3:json: the body (text/html, 5 bytes) is not JSON") != null);
    try std.testing.expect(std.mem.indexOf(u8, tp.host.notes.items, "4:threw: consumer;") != null);
}

test "script: a site's partial loader through its fetch wrapper: released by a response header, a large reply in many chunks, each realm's answer its own" {
    // The shape of a large site's feed loader (2026-12-19, from the
    // sequence of platform calls only): the app wraps `window.fetch` in
    // a Proxy that adds headers to a partial request and holds its
    // promise back until the app's first analytics POST comes back
    // `ok`, `type` "basic", with a header of the server's own; the
    // partial element asks through an async generator read by `for
    // await`, checks `ok` and the type, reads `text()` of ~600 KB, parses
    // it in a template, serializes and inserts it. Only the content type
    // of a response's headers reached scripts, so the header was never
    // there, nothing was released, and every partial reply completed at
    // the host and was never read. And a frame's request is answered in
    // the frame's realm, not whichever realm the loop was in.
    const tp = try TestPage.open(
        \\<body><div id=feed></div><script>
        \\  var out = [];
        \\  var held = [], open = false;
        \\  window.fetch = new Proxy(window.fetch, { apply: function (t, self, args) {
        \\    var i = args[0], a = args[1];
        \\    var h = new Headers(a && a.headers ? a.headers : (i instanceof Request ? i.headers : undefined));
        \\    var partial = (h.get('Accept') || '').includes('text/vnd.x.partial+html');
        \\    if (partial) { h.set('x-client-version', 'v1'); a = Object.assign({}, a, { headers: h }); }
        \\    if (open || !partial) return t(i, a);
        \\    var p = t(i, a);
        \\    return new Promise(function (res) { held.push([res, p]); });
        \\  } });
        \\  function release() { open = true; held.forEach(function (e) { e[0](e[1]); }); held = []; }
        \\  fetch('/svc/events', { method: 'post', body: '{}', headers: { 'Content-Type': 'text/plain' }, keepalive: true, credentials: 'same-origin' }).then(function (r) {
        \\    out.push('events:' + r.type + ':' + r.headers.has('x-verified') + ':' + r.headers.has('set-cookie'));
        \\    if (r.ok && r.type === 'basic' && r.headers.has('x-verified')) release();
        \\  });
        \\  async function* req(url, init) { yield { type: 'request' }; try { yield { type: 'response', response: await fetch(url, init) }; } catch (e) { yield { type: 'error', e: e }; } }
        \\  async function load(el) {
        \\    for await (const ev of req(location.origin + '/svc/feed', { method: 'get', headers: { 'X-Retry': 'attempt=0', Accept: 'text/vnd.x.partial+html, text/html;q=0.9' }, credentials: 'include' })) {
        \\      if (ev.type !== 'response') continue;
        \\      var r = ev.response;
        \\      if (!r.ok) return 'not ok';
        \\      var t = (r.headers.get('content-type') || '').split(';')[0];
        \\      if (t !== 'text/vnd.x.partial+html') throw new Error('type ' + t);
        \\      var text = await r.text();
        \\      var tpl = document.createElement('template'); tpl.innerHTML = text;
        \\      var frag = document.createDocumentFragment(); Array.from(tpl.content.children).forEach(function (c) { frag.appendChild(c); });
        \\      el.insertAdjacentHTML('beforeend', new XMLSerializer().serializeToString(frag).replace(/xmlns="[^"]*html[^"]*"/g, ''));
        \\      return 'loaded:' + text.length;
        \\    }
        \\  }
        \\  var f = document.createElement('iframe');
        \\  f.src = 'http://other.test:9090/w/anchor.html';
        \\  document.body.appendChild(f);
        \\  window.go = function () { load(document.getElementById('feed')).then(function (v) { out.push(v + ':' + document.querySelectorAll('#feed article').length); }, function (e) { out.push('err:' + e.message); }); };
        \\  window.done = function () { console.log('out:', out.join(' ')); };
        \\</script></body>
    );
    defer tp.close();
    tp.host.page = &tp.page;
    tp.host.mpage = &tp.page;
    tp.page.host.start = TestHost.start;
    tp.page.host.abort = TestHost.abortReq;
    tp.page.host.note = TestHost.noteReq;
    tp.host.frame_doc =
        \\<html><body><script>
        \\  fetch('/w/clr', { method: 'POST', body: 'x' }).then(function (r) { return r.text(); }).then(function (t) { parent.postMessage('frame:' + t, '*'); });
        \\</script></body></html>
    ;
    try tp.evalOk("window.addEventListener('message', function (e) { out.push(e.data); })");
    tp.page.runScripts();
    var t: f64 = 0;
    while (t < 100) : (t += 10) _ = tp.page.runDue(t);
    try tp.evalOk("go()");
    while (t < 200) : (t += 10) _ = tp.page.runDue(t);
    const p = &tp.page;
    try std.testing.expectEqualStrings("0:POST http://example.test:8080/svc/events {} keepalive | content-type: text/plain;1:POST http://other.test:9090/w/clr x | content-type: text/plain;charset=UTF-8;2:GET http://example.test:8080/svc/feed  | x-retry: attempt=0\r\naccept: text/vnd.x.partial+html, text/html;q=0.9\r\nx-client-version: v1;", tp.host.started.items);
    // The feed's answer first, the head then ~600 KB in 16 KB chunks, as
    // the page's host takes them: it is held back by the wrapper.
    p.netDeliver(2, .{ .head = .{ .status = 200, .url = "http://example.test:8080/svc/feed", .ct = "text/vnd.x.partial+html; charset=utf-8", .redirected = false, .headers = "content-type: text/vnd.x.partial+html; charset=utf-8\r\ncache-control: private\r\n" } }, false);
    var chunk: [16 * 1019]u8 = undefined;
    for (0..16) |k| {
        const one = chunk[k * 1019 ..][0..1019];
        @memcpy(one[0..9], "<article>");
        @memset(one[9..1009], 'p');
        @memcpy(one[1009..1019], "</article>");
    }
    for (0..38) |_| p.netDeliver(2, .{ .chunk = &chunk }, false);
    p.netDeliver(2, .{ .end = null }, false);
    p.netDeliver(1, .{ .head = .{ .status = 200, .url = "http://other.test:9090/w/clr", .ct = "text/plain", .redirected = false } }, false);
    p.netDeliver(1, .{ .chunk = "ok" }, false);
    p.netDeliver(1, .{ .end = null }, false);
    // Then the analytics answer, with the server's header: the wrapper
    // lets the feed's promise go.
    p.netDeliver(0, .{ .head = .{ .status = 200, .url = "http://example.test:8080/svc/events", .ct = "text/plain", .redirected = false, .headers = "content-type: text/plain\r\nx-verified: 1\r\n" } }, false);
    p.netDeliver(0, .{ .chunk = "{}" }, false);
    p.netDeliver(0, .{ .end = null }, false);
    while (t < 400) : (t += 10) _ = tp.page.runDue(t);
    try tp.evalOk("done()");
    const last = std.mem.lastIndexOf(u8, tp.host.lines.items, "out:").?;
    try std.testing.expectEqualStrings("out: events:basic:true:false loaded:619552:608 frame:ok\n", tp.host.lines.items[last..]);
    // The feed's body was read as text: its line says so.
    try std.testing.expect(std.mem.indexOf(u8, tp.host.notes.items, "2:read:text;") != null);
}

test "script: each document's requests are its own at the host, and a no-cors answer is opaque" {
    // The board (2026-12-19): a POST to a widget's origin was judged by
    // the host against the page's origin. Every way a script starts a
    // request is attributed to the realm that called it — the page's 0,
    // the cross-origin frame's 1 — and `mode: "no-cors"` and a beacon
    // go as no-cors, whose cross-origin answer the page gets opaque.
    const tp = try TestPage.open(
        \\<body><script>
        \\  var out = [];
        \\  var f = document.createElement('iframe');
        \\  f.src = 'http://other.test:9090/w/anchor.html';
        \\  document.body.appendChild(f);
        \\  fetch('/p1');
        \\  var x = new XMLHttpRequest(); x.open('POST', '/p2'); x.send('a');
        \\  navigator.sendBeacon('/p3', 'b');
        \\  fetch('http://other.test:9090/w/clr', { method: 'POST', body: 'c', mode: 'no-cors' }).then(function (r) { out.push('opaque:' + r.type + ':' + r.status + ':' + r.ok + ':' + JSON.stringify(r.url) + ':' + [...r.headers].length + ':' + (r.body === null)); });
        \\  window.done = function () { console.log('out:', out.join(' ')); };
        \\</script></body>
    );
    defer tp.close();
    tp.host.page = &tp.page;
    tp.host.mpage = &tp.page;
    tp.page.host.start = TestHost.start;
    tp.page.host.abort = TestHost.abortReq;
    tp.page.host.note = TestHost.noteReq;
    tp.host.frame_doc =
        \\<html><body><script>
        \\  fetch('/w/f1', { method: 'POST', body: 'd' });
        \\  var x = new XMLHttpRequest(); x.open('POST', '/w/f2'); x.send('e');
        \\  navigator.sendBeacon('/w/f3', 'f');
        \\  fetch('/w/f4', { mode: 'no-cors' });
        \\</script></body></html>
    ;
    tp.page.runScripts();
    var t: f64 = 0;
    while (t < 100) : (t += 10) _ = tp.page.runDue(t);
    // The page's four, then the frame's four (slot 1), each as the host
    // would hear of it; beacons and no-cors marked.
    try std.testing.expectEqualStrings("0;0;0;0n;1;1;1;1n;", tp.host.start_docs.items);
    try std.testing.expect(std.mem.indexOf(u8, tp.host.started.items, "2:POST http://example.test:8080/p3 b beacon;") != null);
    try std.testing.expect(std.mem.indexOf(u8, tp.host.started.items, "6:POST http://other.test:9090/w/f3 f beacon;") != null);
    tp.page.netDeliver(3, .{ .head = .{ .status = 0, .url = "", .ct = "", .redirected = false, .@"opaque" = true } }, false);
    tp.page.netDeliver(3, .{ .end = null }, false);
    try tp.evalOk("done()");
    const last = std.mem.lastIndexOf(u8, tp.host.lines.items, "out:").?;
    try std.testing.expectEqualStrings("out: opaque:opaque:0:false:\"\":0:true\n", tp.host.lines.items[last..]);
}

test "script: an anchor parses URLs (the hyperlink element utils), and a probe for Node's globals is no fault" {
    const tp = try TestPage.open(
        \\<body><script>
        \\  var a = document.createElement('a');
        \\  a.href = '/svc/x/y?q=1#f';
        \\  var o = [a.href, a.origin, a.protocol, a.host, a.hostname, a.port, a.pathname, a.search, a.hash, String(a), a.pathname.split('/')[1]];
        \\  a.pathname = '/other'; a.search = 'k=v'; a.hash = ''; o.push(a.getAttribute('href'));
        \\  a.href = 'https://u:p@example.org:8443/p'; o.push(a.username, a.password, a.port, a.origin);
        \\  var area = document.createElement('area'); area.href = 'rel'; o.push(area.pathname);
        \\  var none = document.createElement('a'); o.push(JSON.stringify(none.pathname), none.protocol);
        \\  try { window.Buffer.from('x'); } catch (e) { o.push('probe'); }
        \\  console.log(o.join(' '));
        \\</script></body>
    );
    defer tp.close();
    tp.page.log_caught = true;
    tp.page.runScripts();
    const last = std.mem.lastIndexOf(u8, tp.host.lines.items, "log:").?;
    try std.testing.expectEqualStrings("log:http://example.test:8080/svc/x/y?q=1#f http://example.test:8080 http: example.test:8080 example.test 8080 /svc/x/y ?q=1 #f http://example.test:8080/svc/x/y?q=1#f svc http://example.test:8080/other?k=v u p 8443 https://example.org:8443 /dir/rel \"\" : probe\n", tp.host.lines.items[last..]);
    try std.testing.expect(std.mem.indexOf(u8, tp.host.lines.items, "Buffer") == null);
}

test "script: a feed part's reply as a site's partial renders it: shadow roots in it stay templates, a redirect changes nothing" {
    // The partial parses its reply in a template's innerHTML, serializes
    // it and inserts it (HTML §8.5's fragment parsing: a declarative
    // shadow root is attached only where the caller allows it —
    // `setHTMLUnsafe`, `parseHTMLUnsafe` — never by innerHTML or
    // insertAdjacentHTML), whatever its response's `redirected`.
    const tp = try TestPage.open(
        \\<body><div id=feed><i id=part></i></div><script>
        \\  var out = [];
        \\  var t = document.createElement('template');
        \\  t.innerHTML = '<div class=post><template shadowrootmode="open"><p>inside</p></template>a post</div>';
        \\  var d = t.content.firstElementChild;
        \\  out.push('inner:' + (d.shadowRoot === null) + ':' + d.firstElementChild.tagName);
        \\  var text = new XMLSerializer().serializeToString(t.content).replace(/xmlns="[^"]*html[^"]*"/g, '');
        \\  document.getElementById('part').insertAdjacentHTML('afterend', text);
        \\  var post = document.querySelector('#feed .post');
        \\  out.push('adjacent:' + (post.shadowRoot === null) + ':' + post.firstElementChild.tagName + ':' + post.textContent);
        \\  var u = document.createElement('div'); u.setHTMLUnsafe('<div><template shadowrootmode="open"><p>x</p></template></div>');
        \\  out.push('unsafe:' + (u.firstElementChild.shadowRoot !== null));
        \\  console.log(out.join(' '));
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    const last = std.mem.lastIndexOf(u8, tp.host.lines.items, "log:").?;
    try std.testing.expectEqualStrings("log:inner:true:TEMPLATE adjacent:true:TEMPLATE:a post unsafe:true\n", tp.host.lines.items[last..]);
}

test "script: document.write into a document a script made opens it, parses at once and runs nothing" {
    // WPT execution-timing/120.html and template-for-*.html: a write into
    // another document took the running script's node id for one of that
    // document's (an index out of range: a panic). And a script inserted
    // and run inside another leaves the outer one `currentScript` after.
    const tp = try TestPage.open(
        \\<body><script id=outer>
        \\  var doc = document.implementation.createHTMLDocument('');
        \\  doc.write('<p id=w>written</p><script>window.ran = 1<\/script>');
        \\  var got = doc.getElementById('w').textContent;
        \\  document.body.appendChild(doc.querySelector('script'));
        \\  var inner = document.createElement('script');
        \\  inner.textContent = 'window.innerCurrent = document.currentScript.id + ":" + doc.currentScript;';
        \\  inner.id = 'inner';
        \\  document.body.appendChild(inner);
        \\  window.result = [got, typeof ran, innerCurrent, document.currentScript.id].join();
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    const out = tp.page.evalText("result", std.testing.allocator).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("written,undefined,inner:null,outer", out);
}

test "script: after, before and replaceWith with the node's own siblings convert the nodes first" {
    // WPT dom/nodes/ChildNode-after.html: `child.after(x, y, z)` with x,
    // y, z its next siblings inserted x before itself — a cycle in the
    // sibling list, and the next walk of it never ended.
    const tp = try TestPage.open(
        \\<body><script>
        \\  var out = [];
        \\  function run(f) { var p = document.createElement('div'); var c = document.createElement('c'); var x = document.createElement('x'); var y = document.createElement('y'); f(p, c, x, y); out.push(p.innerHTML); }
        \\  run(function (p, c, x, y) { p.append(c, x, y); c.after(x, y); });
        \\  run(function (p, c, x, y) { p.append(x, y, c); c.before(x, y); });
        \\  run(function (p, c, x, y) { p.append(c, x, y); c.after(y, x); });
        \\  run(function (p, c, x, y) { p.append(c, x); c.replaceWith(x, c); });
        \\  run(function (p, c, x, y) { p.append(c); c.replaceWith(c); });
        \\  run(function (p, c, x, y) { p.append(x, c); p.prepend(c, 't'); });
        \\  run(function (p, c, x, y) { p.append(c); p.insertBefore(c, c); });
        \\  window.result = out.join('|');
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    const out = tp.page.evalText("result", std.testing.allocator).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("<c></c><x></x><y></y>|<x></x><y></y><c></c>|<c></c><y></y><x></x>|<x></x><c></c>|<c></c>|<c></c>t<x></x>|<c></c>", out);
}

test "script: MutationObserver honours attributeFilter and gives old values and siblings" {
    // WPT shadow-dom/slotchange-event.html: an observer filtered to `id`
    // that sets `title` heard its own change for ever (no filter).
    const tp = try TestPage.open(
        \\<body><div id=t title=a>x</div><script>
        \\  var log = [];
        \\  var t = document.getElementById('t');
        \\  new MutationObserver(function (rs) { rs.forEach(function (r) { log.push(r.type + ':' + (r.attributeName || '') + ':' + r.oldValue + ':' + (r.previousSibling && r.previousSibling.nodeName) + ':' + (r.nextSibling && r.nextSibling.nodeName)); }); t.setAttribute('class', 'z'); })
        \\    .observe(t, { attributeFilter: ['title'], attributeOldValue: true, childList: true, characterData: true, characterDataOldValue: true, subtree: true });
        \\  t.title = 'b';
        \\  t.setAttribute('class', 'y');
        \\  t.firstChild.data = 'w';
        \\  var e = document.createElement('i');
        \\  t.appendChild(e);
        \\  t.removeChild(e);
        \\  var threw = '';
        \\  try { new MutationObserver(function () {}).observe(t, { attributes: false, attributeOldValue: true }); } catch (x) { threw = x.name; }
        \\  window.threw = threw;
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    const out = tp.page.evalText("log.join('|') + '/' + threw", std.testing.allocator).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("attributes:title:a:null:null|characterData::x:null:null|childList::null:#text:null|childList::null:#text:null/TypeError", out);
}

test "script: new Text, new Comment, new DocumentFragment and the null-namespace attribute methods" {
    // WPT dom/nodes/Text-constructor.html, Comment-constructor.html and
    // custom-elements' helpers (getAttributeNS in attributeChangedCallback).
    const tp = try TestPage.open(
        \\<body><script>
        \\  var t = new Text('a'), c = new Comment('b'), f = new DocumentFragment(), d = new Document();
        \\  f.append(t, c);
        \\  var e = document.createElement('p');
        \\  e.setAttributeNS(null, 'Mixed', 'v');
        \\  var ns = '';
        \\  try { e.setAttributeNS('urn:x', 'a:b', 'v'); } catch (x) { ns = x.name; }
        \\  var nul = document.createElementNS(null, 'q');
        \\  window.result = [t.data, c.data, f.childNodes.length, t.ownerDocument === document, d.childNodes.length, d instanceof Document, e.getAttributeNS(null, 'Mixed'), e.hasAttributeNS('', 'Mixed'), e.getAttributeNS(null, 'mixed'), ns, nul.namespaceURI, nul.tagName].join();
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    const out = tp.page.evalText("result", std.testing.allocator).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("a,b,2,true,0,true,v,true,,NotSupportedError,,q", out);
}

test "script: declarative shadow roots from setHTMLUnsafe and parseHTMLUnsafe, getHTML writes them back" {
    // WPT shadow-dom/declarative/gethtml.html and -attachment.html (7,500
    // subtests): getHTML, setHTMLUnsafe and parseHTMLUnsafe were missing,
    // and a shadow root's init lived on its wrapper, which a collection
    // drops while the host lives (a detached host's root came back
    // 'named', not clonable).
    const tp = try TestPage.open(
        \\<body><script>
        \\  var d = document.createElement('div');
        \\  d.setHTMLUnsafe('<p><template shadowrootmode=open shadowrootserializable><b>in</b><slot></slot></template>light</p>');
        \\  var doc = Document.parseHTMLUnsafe('<div><template shadowrootmode=closed>x</template><script>window.ran = 1<\/script></div>');
        \\  var h = document.createElement('span');
        \\  h.attachShadow({ mode: 'open', slotAssignment: 'manual', clonable: true });
        \\  var dsd = document.createElement('div');
        \\  dsd.setHTMLUnsafe('<span><template shadowrootmode=open>old</template></span>');
        \\  var host = dsd.firstChild;
        \\  var taken = host.attachShadow({ mode: 'open' });
        \\  var again = ''; try { host.attachShadow({ mode: 'open' }); } catch (e) { again = e.name; }
        \\  window.result = [d.getHTML({ serializableShadowRoots: true }), d.innerHTML, doc.body.getHTML(), typeof ran, taken.childNodes.length, again].join('|');
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    tp.vm.heap.collect();
    const out = tp.page.evalText("result + '|' + h.shadowRoot.slotAssignment + ':' + h.shadowRoot.clonable + ':' + h.getHTML({ shadowRoots: [h.shadowRoot] })", std.testing.allocator).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("<p><template shadowrootmode=\"open\" shadowrootserializable=\"\"><b>in</b><slot></slot></template>light</p>|<p>light</p>|<div><script>window.ran = 1</script></div>|undefined|0|NotSupportedError|manual:true:<template shadowrootmode=\"open\" shadowrootclonable=\"\"></template>", out);
}

test "script: an uncaught exception is an error event at the window; script types; cancelBubble and passive" {
    // WPT: testharness learns of an uncaught exception from the window's
    // error event, which was never fired (a failing assertion in a
    // listener passed); script-type-and-language-js.html; Event-
    // cancelBubble.html; passive-by-default.html.
    const tp = try TestPage.open(
        \\<body><script>
        \\  var log = [];
        \\  window.onerror = function (m, f, l, c, e) { log.push('onerror:' + m + ':' + (e && e.message) + ':' + (l > 0)); return true; };
        \\  window.addEventListener('error', function (ev) { log.push('listener:' + ev.message); });
        \\</script>
        \\<script>throw new Error('boom')</script>
        \\<script>document.body.addEventListener('x', function () { throw 7; }); document.body.dispatchEvent(new Event('x')); log.push('after');</script>
        \\<script type=" ">window.ranSpace = 1</script>
        \\<script type="text/javascript; charset=utf-8">window.ranParam = 1</script>
        \\<script type="application/x-javascript">window.ranX = 1</script>
        \\<script language="javascript ">window.ranLang = 1</script>
        \\<script language="javascript">window.ranLang2 = 1</script>
        \\<script>
        \\  var e = new Event('y'); e.cancelBubble = true; var heard = 0;
        \\  document.body.addEventListener('y', function () { heard++; });
        \\  document.body.dispatchEvent(e);
        \\  var w = new Event('wheel', { cancelable: true });
        \\  window.addEventListener('wheel', function (ev) { ev.preventDefault(); });
        \\  window.dispatchEvent(w);
        \\  window.result = [typeof ranSpace, typeof ranParam, ranX, typeof ranLang, ranLang2, heard, w.defaultPrevented, e.cancelBubble].join();
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    const out = tp.page.evalText("log.join('|') + '/' + result", std.testing.allocator).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("onerror:Uncaught Error: boom:boom:true|listener:Uncaught Error: boom|onerror:Uncaught 7:undefined:false|listener:Uncaught 7|after/undefined,undefined,1,undefined,1,0,false,false", out);
    // onerror returned true: handled, so not logged.
    try std.testing.expect(std.mem.indexOf(u8, tp.host.lines.items, "uncaught") == null);
}

test "script: import() from an inline classic script and from eval resolves against the document" {
    // WPT module/dynamic-import/string-compilation-*.html: the referrer
    // of code with no URL ("inline script", "eval") was taken as the
    // base, and a relative specifier never loaded.
    const tp = try TestPage.open(
        \\<body><script>
        \\  import('./lib/name.js').then(function (m) { window.a = m.name; }, function (e) { window.a = 'fail:' + e; });
        \\  eval("import('../dir/lib/name.js')").then(function (m) { window.b = m.name; }, function (e) { window.b = 'fail:' + e; });
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    const out = tp.page.evalText("a + ',' + b", std.testing.allocator).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("moss,moss", out);
}

test "script: a declarative shadow root at a fragment's top stays a template; insertAdjacent* by the standard" {
    // WPT declarative-shadow-dom-attachment.html: after a void element,
    // the adjusted current node is the fragment's context, which took
    // the shadow root and lost the template. insert_adjacent_html.html:
    // the errors are DOMExceptions; insertAdjacentElement on an element
    // with no parent gives null.
    const tp = try TestPage.open(
        \\<body><script>
        \\  var w = document.createElement('div');
        \\  w.setHTMLUnsafe('<area><template shadowrootmode=open>S</template>');
        \\  var e = document.createElement('p'), errs = [];
        \\  try { e.insertAdjacentHTML('afterend', 'x'); } catch (x) { errs.push(x.name + x.code); }
        \\  try { e.insertAdjacentHTML('bogus', 'x'); } catch (x) { errs.push(x.name + x.code); }
        \\  try { document.documentElement.insertAdjacentHTML('beforebegin', 'x'); } catch (x) { errs.push(x.name + x.code); }
        \\  try { document.querySelector('[['); } catch (x) { errs.push(x.name + x.code); }
        \\  window.result = [w.innerHTML, errs.join(), e.insertAdjacentElement('beforebegin', document.createElement('i'))].join('|');
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    const out = tp.page.evalText("result", std.testing.allocator).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("<area><template shadowrootmode=\"open\">S</template>|NoModificationAllowedError7,SyntaxError12,NoModificationAllowedError7,SyntaxError12|", out);
}

test "script: cloneNode copies a template's contents, a clonable shadow root, and a whole document" {
    // WPT: template.cloneNode(true).content was empty (the clone had no
    // contents); Event-dispatch-bubbles-*.html clones the document,
    // which gave a fragment.
    const tp = try TestPage.open(
        \\<body><template id=t><b>in</b></template><script>
        \\  var t = document.getElementById('t').cloneNode(true), s = document.getElementById('t').cloneNode(false);
        \\  var h = document.createElement('div');
        \\  h.attachShadow({ mode: 'open', clonable: true }).innerHTML = '<i>sh</i>';
        \\  var k = document.createElement('div');
        \\  k.attachShadow({ mode: 'open' }).innerHTML = '<i>no</i>';
        \\  var d = document.cloneNode(true);
        \\  window.result = [t.content.firstChild.outerHTML, s.content.childNodes.length, h.cloneNode(false).shadowRoot.innerHTML, k.cloneNode(true).shadowRoot, d.nodeType, d === document, d.body.lastChild.nodeName, d.documentElement !== document.documentElement].join();
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    const out = tp.page.evalText("result", std.testing.allocator).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("<b>in</b>,0,<i>sh</i>,,9,false,SCRIPT,true", out);
}

test "script: CDATA sections and processing instructions are nodes of their own types" {
    // WPT dom/common.js builds its ranges' fixtures with
    // createCDATASection and createProcessingInstruction: every Range
    // test file stopped there (dom/ranges, 140 subtests of ~27,000).
    const tp = try TestPage.open(
        \\<body><p id=p></p><script>
        \\  var x = new Document(), p = document.getElementById('p');
        \\  var c = x.createCDATASection('12'), pi = x.createProcessingInstruction('t', 'd d');
        \\  p.appendChild(c); p.append('34'); p.appendChild(pi);
        \\  var errs = [];
        \\  try { document.createCDATASection('a'); } catch (e) { errs.push(e.name); }
        \\  try { x.createCDATASection(']]>'); } catch (e) { errs.push(e.name); }
        \\  try { x.createProcessingInstruction('t', '?>'); } catch (e) { errs.push(e.name); }
        \\  var cc = c.cloneNode(), pc = pi.cloneNode();
        \\  window.result = [c.nodeType, c.nodeName, c instanceof Text, c instanceof CDATASection, pi.nodeType, pi.nodeName, pi.target, pi.data, p.textContent, p.innerHTML, cc.nodeType, pc.target, errs].join('|');
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    tp.vm.heap.collect();
    _ = tp.page.reclaim();
    const out = tp.page.evalText("result", std.testing.allocator).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("4|#cdata-section|true|true|7|t|t|d d|1234|1234<?t d d>|4|t|NotSupportedError,InvalidCharacterError,InvalidCharacterError", out);
}

test "script: a range answers for a point in another document, takes an unsigned offset, and goes when unheld" {
    // WPT Range-comparePoint/isPointInRange/intersectsNode: a node of
    // another document was "a node is needed" (or compared by ids that
    // are another document's); Range-set: setStart(n, -1) set 0. And the
    // live-range list held every Range ever made.
    const tp = try TestPage.open(
        \\<body><p id=p>text</p><script>
        \\  var t = document.getElementById('p').firstChild, other = document.implementation.createHTMLDocument('');
        \\  var r = document.createRange(); r.setStart(t, 1); r.setEnd(t, 3);
        \\  var out = [r.isPointInRange(other.body, 0), r.intersectsNode(other.body), r.comparePoint(t, 0), r.comparePoint(t, 2), r.comparePoint(t, 4)];
        \\  try { r.comparePoint(other.body, 0); } catch (e) { out.push(e.name); }
        \\  try { r.setStart(t, -1); } catch (e) { out.push(e.name); }
        \\  for (var i = 0; i < 500; i++) document.createRange();
        \\  window.result = out.join();
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    tp.vm.heap.collect();
    const out = tp.page.evalText("result", std.testing.allocator).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("false,false,-1,0,1,WrongDocumentError,IndexSizeError", out);
    try std.testing.expect(tp.page.ranges.items.len < 10);
}

test "script: a removed script waiting for its turn survives a reclaim and runs" {
    // WPT execution-timing/077.html under GC stress: the reclaim swept
    // the removed script's node, and the queue skipped it.
    const tp = try TestPage.open(
        \\<body><script>
        \\  (function () { var s = document.createElement('script'); s.src = '/classic.js'; document.body.appendChild(s); s.remove(); })();
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    tp.vm.heap.collect();
    _ = tp.page.reclaim();
    _ = tp.page.runDue(tp.page.now());
    const out = tp.page.evalText("typeof fromClassic", std.testing.allocator).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("string", out);
}

test "script: role and the aria properties reflect their attributes" {
    // WPT custom-elements/reactions/AriaMixin-*-attributes.html: a custom
    // element hears attributeChanged when `ariaLabel` is set.
    const tp = try TestPage.open(
        \\<body><div id=d aria-hidden=true></div><script>
        \\  var d = document.getElementById('d');
        \\  d.ariaLabel = 'name'; d.role = 'button';
        \\  var before = d.ariaPressed;
        \\  d.ariaHidden = null;
        \\  window.result = [d.getAttribute('aria-label'), d.getAttribute('role'), before, d.hasAttribute('aria-hidden'), d.ariaValueNow].join();
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    const out = tp.page.evalText("result", std.testing.allocator).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("name,button,,false,", out);
}

test "script: a module graph that failed to load fails again for the next graph sharing a module" {
    // WPT module/nested-imports.html: the second graph reached the first
    // one's half-loaded module, linked past its missing request and
    // dereferenced the hole while evaluating (a panic).
    const tp = try TestPage.open(
        \\<body>
        \\<script type="module">import { b } from '/hole/b.js'; window.first = b;</script>
        \\<script type="module">import '/hole/b.js'; window.second = 1;</script>
        \\<script>window.classic = 1;</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    const out = tp.page.evalText("[typeof first, typeof second, classic].join()", std.testing.allocator).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("undefined,undefined,1", out);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, tp.host.lines.items, "Cannot find module './gone.js'"));
}

test "script: the load runs as tasks: parser-blocking scripts first, then each deferred one, DOMContentLoaded, load" {
    const tp = try TestPage.open(
        \\<head><title>t</title><script>var order = ['inline:' + document.readyState];</script>
        \\<script src="/defer1.js" defer></script><script type="module">order.push('module');</script>
        \\<script src="/async1.js" async></script><script defer>order.push('inline-defer-blocks');</script></head><body>
        \\<script src="/classic.js"></script><script>order.push('blocking:' + fromClassic);
        \\document.addEventListener('DOMContentLoaded', function () { order.push('dcl'); });
        \\addEventListener('load', function () { order.push('load:' + document.readyState); console.log(order.join(' ')); });</script></body>
    );
    defer tp.close();
    tp.page.beginScripts();
    // Only the parser-blocking ones ran (an inline script's `defer` is
    // not one); the document is interactive, and three tasks of scripts,
    // then DOMContentLoaded and load, wait.
    try std.testing.expectEqual(ReadyState.interactive, tp.page.ready_state);
    try std.testing.expect(tp.page.loadTasksLeft());
    try tp.evalOk("if (order.join(' ') !== 'inline:loading inline-defer-blocks blocking:classic') throw new Error(order.join(' '))");
    var tasks: usize = 0;
    var names: [8][]const u8 = undefined;
    while (tp.page.runLoadTask()) : (tasks += 1) names[tasks] = tp.page.last_task_name;
    try std.testing.expectEqual(@as(usize, 5), tasks);
    try std.testing.expectEqualStrings("a deferred script", names[0]);
    try std.testing.expectEqualStrings("a module script", names[1]);
    try std.testing.expectEqualStrings("an async script", names[2]);
    try std.testing.expectEqualStrings("DOMContentLoaded", names[3]);
    try std.testing.expectEqualStrings("the load event", names[4]);
    const last = std.mem.lastIndexOf(u8, tp.host.lines.items, "log:").?;
    try std.testing.expectEqualStrings("log:inline:loading inline-defer-blocks blocking:classic defer:interactive module async dcl load:complete\n", tp.host.lines.items[last..]);
}

var storm_clock: f64 = 0;
fn stormNow() f64 {
    storm_clock += 3;
    return storm_clock;
}

test "script: a storm of zero-delay timers yields within a frame's budget, and idle callbacks get idle time" {
    const tp = try TestPage.open(
        \\<body><script>var n = 0, chained = 0, idle = [];
        \\for (var i = 0; i < 100; i++) setTimeout(function () { n++; }, 0);
        \\(function f() { chained++; if (chained < 50) setTimeout(f, 0); })();
        \\requestIdleCallback(function (d) { idle.push('a:' + (d.timeRemaining() > 0) + ':' + d.didTimeout); requestIdleCallback(function () { idle.push('c'); }); });
        \\requestIdleCallback(function (d) { idle.push('b'); });</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    tp.vm.host_now = stormNow;
    defer tp.vm.host_now = null;
    storm_clock = 0;
    // Every timer is due; the clock moves 3 ms a reading, and a frame's
    // budget (16 ms) lets a handful run before the loop turns.
    _ = tp.page.runDueUntil(1e9, 16);
    const out = tp.page.evalText("n + chained", std.testing.allocator).?;
    defer std.testing.allocator.free(out);
    const ran = try std.fmt.parseInt(u32, out, 10);
    try std.testing.expect(ran > 1 and ran < 10);
    // What is left is due at once: the loop's next turn runs it.
    try std.testing.expect(tp.page.nextDue().? <= 1e9);
    var turns: usize = 1;
    while (tp.page.nextDue() != null and turns < 400) : (turns += 1) {
        storm_clock = 0;
        _ = tp.page.runDueUntil(1e9, 16);
    }
    try tp.evalOk("if (n !== 100 || chained !== 50) throw new Error(n + ' ' + chained)");
    try std.testing.expect(turns > 10);
    // Idle time: the two callbacks asked for run in one period with time
    // left; the one asked for inside it waits for the next.
    try std.testing.expect(tp.page.idle_wanted);
    storm_clock = 0;
    tp.page.runIdle(50);
    try tp.evalOk("if (idle.join() !== 'a:true:false,b') throw new Error(idle.join())");
    try std.testing.expect(tp.page.idle_wanted);
    storm_clock = 0;
    tp.page.runIdle(50);
    try tp.evalOk("if (idle.join() !== 'a:true:false,b,c') throw new Error(idle.join())");
    try std.testing.expect(!tp.page.idle_wanted);
}

test "script: animation frames run at the rendering opportunity, not with the tasks" {
    const tp = try TestPage.open(
        \\<body><script>var log = [];
        \\requestAnimationFrame(function (t) { log.push('raf1:' + (typeof t)); requestAnimationFrame(function () { log.push('raf-next'); }); });
        \\setTimeout(function () { log.push('timer'); }, 0);
        \\requestAnimationFrame(function () { log.push('raf2'); });</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    try std.testing.expect(tp.page.framesWanted());
    _ = tp.page.runTasksUntil(1e9, null);
    try tp.evalOk("if (log.join() !== 'timer') throw new Error(log.join())");
    try std.testing.expect(tp.page.nextTaskDue() == null);
    _ = tp.page.runFrames(16);
    // The frame's callbacks in order; one asked for in a callback waits
    // for the next frame.
    try tp.evalOk("if (log.join() !== 'timer,raf1:number,raf2') throw new Error(log.join())");
    try std.testing.expect(tp.page.framesWanted());
    _ = tp.page.runFrames(32);
    try tp.evalOk("if (log.join() !== 'timer,raf1:number,raf2,raf-next') throw new Error(log.join())");
}

test "script: wheel and key handlers, attributes and properties, are counted for the window" {
    const tp = try TestPage.open(
        \\<body onwheel="1"><div id="a" onwheel="return false"></div><div id="b"></div>
        \\<script>document.getElementById('b').onkeydown = function () {}; document.body.onkeydown = null; window.onkeypress = function () {};</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    // The div's onwheel may cancel (the body's is passive); a key handler
    // on the div, and the window's own.
    try std.testing.expectEqual(@as(u32, 1), tp.page.wheel_cancelable);
    try std.testing.expect(tp.page.key_listeners >= 1);
    try std.testing.expect(tp.page.windowKeyHandler());
}

test "script: module scripts run deferred through the loader, location and history move the page" {
    const tp = try TestPage.open(
        \\<head><title>t</title></head><body>
        \\<script type="module">import { greet } from './lib/greet.js'; import d from '/lib/greet.js'; window.m1 = greet() + ':' + d + ':' + (typeof fromClassic); import('/late.js').then(function (m) { window.late = m.late; });</script>
        \\<script src="/classic.js"></script>
        \\<script type="module">window.m2 = 'second:' + window.m1;</script>
        \\<script type="module">import { nothing } from './lib/greet.js';</script>
        \\<script>
        \\  var out = [];
        \\  out.push('classic-first:' + (typeof window.m1));
        \\  window.addEventListener('hashchange', function () { out.push('hash:' + location.hash); });
        \\  window.addEventListener('popstate', function (e) { out.push('pop:' + JSON.stringify(e.state) + ':' + location.pathname + location.search); });
        \\  location.hash = 'sec';
        \\  history.pushState({ n: 1 }, '', '/one?a=1');
        \\  history.pushState({ n: 2 }, '', '/two');
        \\  out.push('len:' + history.length + ':' + history.state.n + ':' + location.pathname);
        \\  history.back();
        \\  history.back();
        \\  history.forward();
        \\  history.replaceState({ n: 9 }, '', '/nine');
        \\  out.push('state:' + history.state.n + ':' + location.pathname);
        \\  document.title = ' New  Title ';
        \\  var threw = false; try { history.pushState({}, '', 'http://other.test/x'); } catch (e) { threw = true; }
        \\  out.push('xo:' + threw);
        \\  location.href = 'next.html?q';
        \\  location.assign('/abs');
        \\  window.addEventListener('load', function () { out.push('modules:' + window.m1 + '|' + window.m2 + '|' + window.late); console.log(out.join(' ')); });
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    try std.testing.expect(std.mem.indexOf(u8, tp.host.lines.items, "does not provide an export named 'nothing'") != null);
    const last = std.mem.lastIndexOf(u8, tp.host.lines.items, "log:").?;
    try std.testing.expectEqualStrings(
        \\log:classic-first:undefined pop:null:/dir/page.html?q=1 hash:#sec len:4:2:/two pop:{"n":1}:/one?a=1 pop:null:/dir/page.html?q=1 pop:{"n":1}:/one?a=1 state:9:/nine xo:true modules:hi moss:42:string|second:hi moss:42:string|late
        \\
    , tp.host.lines.items[last..]);
    // Relative to the document's URL as pushState left it (/nine).
    try std.testing.expectEqualStrings("http://example.test:8080/next.html?q;http://example.test:8080/abs;", tp.host.navigated.items);
    // A fragment is an entry of its own, as pushState's are; every
    // change says what it was and where in the entries it left the page.
    try std.testing.expectEqualStrings("url(push 1)=http://example.test:8080/dir/page.html?q=1#sec;url(push 2)=http://example.test:8080/one?a=1;url(push 3)=http://example.test:8080/two;url(traverse 2)=http://example.test:8080/one?a=1;url(traverse 1)=http://example.test:8080/dir/page.html?q=1#sec;url(traverse 2)=http://example.test:8080/one?a=1;url(replace 2)=http://example.test:8080/nine;title=New  Title;", tp.host.changes.items);
    // The host's Back over the document's own entries: popstate, no load;
    // past them it is the host's history, and nothing happens here.
    tp.host.changes.clearRetainingCapacity();
    try std.testing.expect(try tp.page.traverse(-1));
    try std.testing.expect(!try tp.page.traverse(-2));
    try std.testing.expect(!try tp.page.traverse(3));
    try std.testing.expectEqualStrings("url(traverse 1)=http://example.test:8080/dir/page.html?q=1#sec;", tp.host.changes.items);
    try std.testing.expectEqualStrings("http://example.test:8080/next.html?q;http://example.test:8080/abs;", tp.host.navigated.items);
}

test "script: a page that fills a hidden form on DOMContentLoaded and submits it" {
    // The shape of a site's entry page: an async listener taken once,
    // `onsubmit` as a property, a control found by name, requestSubmit.
    const tp = try TestPage.open(
        \\<head><script>
        \\document.addEventListener("DOMContentLoaded",async function(){var e=document.forms[0],n=(e.onsubmit=function(t){return new URLSearchParams(document.location.search).forEach((e,n)=>t.target.appendChild(Object.assign(document.createElement("input"),{name:n,type:"hidden",value:e}))),!0},await(async e=>e+e)("ab"));e.elements.namedItem("solution").value=n,e.requestSubmit()},{once:!0});
        \\</script></head><body><main>x</main>
        \\<form hidden method="GET" action="/"><input type="hidden" name="solution" /><input type="hidden" name="k" value="1"/></form></body>
    );
    defer tp.close();
    tp.page.runScripts();
    try std.testing.expect(tp.host.submitted != null);
    // What the script set is what the form sends: the page host reads
    // the control's value where typing keeps it.
    var found = false;
    var w = tp.doc.walk(dom.document_id);
    while (w.next()) |id| if (tp.doc.isHtml(id, "input")) {
        if (std.mem.eql(u8, tp.doc.getAttr(id, "name") orelse "", "solution")) {
            found = true;
            try std.testing.expectEqualStrings("abab", tp.doc.getAttr(id, "value") orelse "");
        }
    };
    try std.testing.expect(found);
}

test "script: a promise rejected and left so is reported, a handled one is not" {
    const tp = try TestPage.open(
        \\<body><script>
        \\  document.addEventListener('DOMContentLoaded', async function () { await 1; undefinedFunction(); });
        \\  Promise.reject(new Error('tended')).catch(function () {});
        \\  var late = Promise.reject(new Error('late')); setTimeout(function () { late.catch(function () {}); }, 0);
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    var said: usize = 0;
    var listener = false;
    for (tp.host.lines.items) |c| said += @intFromBool(c == '\n');
    listener = std.mem.indexOf(u8, tp.host.lines.items, "undefinedFunction") != null;
    try std.testing.expect(listener);
    try std.testing.expect(std.mem.indexOf(u8, tp.host.lines.items, "a promise nobody handled") != null);
    try std.testing.expect(std.mem.indexOf(u8, tp.host.lines.items, "Error: tended") == null);
    // One not handled by the time the jobs drain is said, as browsers do.
    try std.testing.expect(std.mem.indexOf(u8, tp.host.lines.items, "Error: late") != null);
    try std.testing.expect(said >= 1);
}

test "script: forms fire submit, input and change, and a script can submit or reset one" {
    const tp = try TestPage.open(
        \\<body><form id="f" action="/go" method="POST"><input id="q" name="q" value="v"><select id="s"><option value="a">A</option><option value="b" selected>B</option></select><textarea id="t">tt</textarea><button id="b">Go</button></form><a id="l" href="/x">x</a>
        \\<script>
        \\  var out = [];
        \\  var f = document.getElementById('f'), q = document.getElementById('q');
        \\  out.push(f.method, f.action, f.elements.length, f.length, q.form === f, document.forms.length, document.getElementById('s').value, document.getElementById('s').selectedIndex, document.getElementById('t').value, f instanceof HTMLFormElement);
        \\  var prevent = true;
        \\  f.addEventListener('submit', function (e) { out.push('submit:' + (e.target === f)); if (prevent) e.preventDefault(); });
        \\  q.addEventListener('input', function (e) { out.push('input:' + q.value); });
        \\  q.addEventListener('change', function (e) { out.push('change:' + q.value); });
        \\  f.requestSubmit();
        \\  prevent = false;
        \\  f.requestSubmit();
        \\  document.getElementById('l').addEventListener('click', function (e) { out.push('lclick'); });
        \\  document.getElementById('l').click();
        \\  window.report = function () { console.log(out.join(' ')); };
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    try std.testing.expect(tp.host.submitted != null);
    var w = tp.doc.walk(dom.document_id);
    var form: NodeId = 0;
    var input: NodeId = 0;
    var link: NodeId = 0;
    while (w.next()) |id| {
        if (tp.doc.isHtml(id, "form")) form = id;
        if (tp.doc.isHtml(id, "input")) input = id;
        if (tp.doc.isHtml(id, "a")) link = id;
    }
    try std.testing.expectEqual(form, tp.host.submitted.?);
    try std.testing.expectEqual(link, tp.host.activated.?);
    // The user types: the page reports input, then commits the change.
    try tp.doc.setAttr(input, "value", "vw");
    tp.page.fireInput(input);
    tp.page.fireChange(input);
    // The user presses Enter in the form: submit fires (not prevented now).
    try std.testing.expect(tp.page.fireSubmit(form));
    tp.page.runSource("report()", "check");
    try std.testing.expectEqualStrings("log:post /go 4 4 true 1 b 1 tt true submit:true submit:true lclick input:vw input:vw change:vw submit:true\n", tp.host.lines.items);
}

test "script: localStorage and sessionStorage go through the host, a quota is a DOMException" {
    const tp = try TestPage.open(
        \\<body><script>
        \\  var out = [];
        \\  localStorage.setItem('a', '1'); localStorage.setItem('b', 'two'); localStorage.setItem('a', 'one');
        \\  out.push(localStorage.length, localStorage.getItem('a'), localStorage.getItem('b'), localStorage.getItem('zz'), localStorage.key(0), localStorage.key(1), localStorage.key(2));
        \\  localStorage.removeItem('a');
        \\  out.push(localStorage.length, localStorage.getItem('a'));
        \\  var q = ''; try { localStorage.setItem('big', 'x'.repeat(100)); } catch (e) { q = e.name + '/' + e.code + '/' + (e instanceof DOMException); }
        \\  out.push('quota:' + q);
        \\  localStorage.n = 1; out.push(typeof localStorage.n, localStorage.n, 'n' in localStorage, Object.keys(localStorage).join(','));
        \\  var fk = []; for (var k in localStorage) if (Object.prototype.hasOwnProperty.call(localStorage, k)) fk.push(k); out.push(fk.join(','));
        \\  delete localStorage.n; out.push(localStorage.getItem('n'), 'n' in localStorage);
        \\  localStorage.setItem('getItem', 'shadow'); out.push(typeof localStorage.getItem, localStorage.getItem('getItem'));
        \\  localStorage.removeItem('getItem');
        \\  document.cookie = 'a=b; Path=/'; out.push(document.cookie, navigator.cookieEnabled);
        \\  sessionStorage.setItem('s', 'v'); sessionStorage.setItem('t', 'w');
        \\  out.push(sessionStorage.length, sessionStorage.getItem('s'), sessionStorage.key(1), localStorage.getItem('s'));
        \\  sessionStorage.clear();
        \\  out.push(sessionStorage.length, localStorage.length, localStorage instanceof Storage);
        \\  console.log(out.join(' '));
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    // (`join` renders a null as nothing.)
    try std.testing.expectEqualStrings("log:2 one two  a b  1  quota:QuotaExceededError/22/true string 1 true b,n b,n  false function shadow a=b; Path=/ true 2 v t  0 1 true\n", tp.host.lines.items);
    try std.testing.expectEqual(@as(usize, 1), tp.host.store.items.len);
}

test "script: keys reach the focused element as keyboard events, and stylesheets read and change" {
    const tp = try TestPage.open(
        \\<head><style id="s">h1 { color: red; }
        \\@media (min-width: 10px) { p { margin: 0 } }</style><link rel="stylesheet" href="/x.css" media="print"></head>
        \\<body><input id="i"><script>
        \\  var out = [];
        \\  var i = document.getElementById('i');
        \\  i.addEventListener('keydown', function (e) { out.push('down:' + e.key + ':' + e.code + ':' + e.keyCode + ':' + e.shiftKey + ':' + (e.target === i) + ':' + (e instanceof KeyboardEvent)); if (e.key === 'x') e.preventDefault(); });
        \\  i.addEventListener('keypress', function (e) { out.push('press:' + e.key + ':' + e.charCode); });
        \\  document.body.addEventListener('keyup', function (e) { out.push('up:' + e.key); });
        \\  var sheets = document.styleSheets;
        \\  var s = sheets[0], l = sheets[1];
        \\  out.push('sheets:' + sheets.length + ':' + (s instanceof CSSStyleSheet) + ':' + (s.ownerNode === document.getElementById('s')) + ':' + s.href + ':' + l.href + ':' + l.media + ':' + l.cssRules.length);
        \\  out.push('rules:' + s.cssRules.length + ':' + s.cssRules[0].selectorText + ':' + s.cssRules[0].style.cssText + ':' + s.cssRules[1].type + ':' + s.cssRules[1].conditionText);
        \\  s.insertRule('body { margin: 0 }', 0);
        \\  s.deleteRule(2);
        \\  out.push('after:' + s.cssRules.length + ':' + s.cssRules[0].cssText + ':' + s.cssRules[1].selectorText);
        \\  window.report = function () { console.log(out.join(' ')); };
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    var w = tp.doc.walk(dom.document_id);
    var input: NodeId = 0;
    var style: NodeId = 0;
    while (w.next()) |id| {
        if (tp.doc.isHtml(id, "input")) input = id;
        if (tp.doc.isHtml(id, "style")) style = id;
    }
    try std.testing.expect(tp.page.fireKey(input, keyFromByte('a')));
    try std.testing.expect(!tp.page.fireKey(input, keyFromByte('x')));
    try std.testing.expect(tp.page.fireKey(input, keyFromByte('\n')));
    try std.testing.expect(tp.page.fireKey(null, keyNamed("ArrowUp", 38, false)));
    tp.page.runSource("report()", "check");
    try std.testing.expectEqualStrings(
        \\log:sheets:2:true:true:null:http://example.test:8080/x.css:print:0 rules:2:h1:color: red;:4:(min-width: 10px) after:2:body { margin: 0 }:h1 down:a:KeyA:65:false:true:true press:a:97 up:a down:x:KeyX:88:false:true:true up:x down:Enter:Enter:13:false:true:true press:Enter:13 up:Enter up:ArrowUp
        \\
    , tp.host.lines.items);
    try std.testing.expect(std.mem.indexOf(u8, tp.doc.textContent(style, tp.arena.allocator()) catch "", "body { margin: 0 }") != null);
}

/// What the page host does with a key event word (user/webpage.zig's
/// `keyWord`, without the field's editing): keydown (and keypress),
/// then for text `beforeinput` and `input`; a release is its press's
/// keyup.
fn testKeyWord(p: *Page, focus: NodeId, w: u64, press: u64) void {
    const e = keys.Event.unpack(w);
    var b: keys.KeyText = undefined;
    if (e.phase == .release) return p.fireKeyUp(focus, keys.releaseOf(press, w, &b));
    const k = keys.fromWord(w, &b);
    if (!p.fireKeyDown(focus, k)) return;
    if (e.text() != null and p.fireBeforeInput(focus, k.key, "insertText")) p.fireTextInput(focus, k.key, "insertText");
}

test "script: a key event word is keydown, keypress, beforeinput, input and keyup, as UI Events orders them" {
    const tp = try TestPage.open(
        \\<body><input id="i"><script>
        \\  var out = [];
        \\  var i = document.getElementById('i');
        \\  function m(e) { return (e.shiftKey ? 'S' : '') + (e.ctrlKey ? 'C' : '') + (e.altKey ? 'A' : '') + (e.metaKey ? 'M' : '') + (e.repeat ? 'R' : '') + (e.getModifierState('CapsLock') ? 'K' : '') + (e.getModifierState('AltGraph') ? 'G' : ''); }
        \\  i.addEventListener('keydown', function (e) { out.push('down:' + e.key + ':' + e.code + ':' + e.keyCode + ':' + e.location + ':' + m(e)); if (e.key === 'q') e.preventDefault(); });
        \\  i.addEventListener('keypress', function (e) { out.push('press:' + e.key + ':' + e.charCode); });
        \\  i.addEventListener('beforeinput', function (e) { out.push('before:' + e.data + ':' + e.inputType + ':' + e.isComposing + ':' + (e instanceof InputEvent)); if (e.data === 'W') e.preventDefault(); });
        \\  i.addEventListener('input', function (e) { out.push('input:' + e.data + ':' + e.inputType); });
        \\  i.addEventListener('keyup', function (e) { out.push('up:' + e.key + ':' + e.code + ':' + m(e)); });
        \\  window.report = function () { console.log(out.join(' ')); };
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    var w = tp.doc.walk(dom.document_id);
    var input: NodeId = 0;
    while (w.next()) |id| if (tp.doc.isHtml(id, "input")) {
        input = id;
    };
    const E = keys.Event;
    const K = keys;
    const seq = [_]E{
        // A letter.
        .{ .cp = 'a', .code = 30 },
        .{ .cp = 'a', .code = 30, .phase = .release },
        // Shift and a letter: Shift alone first (no keypress), then A.
        .{ .code = K.code.lshift, .mods = .{ .shift = true } },
        .{ .cp = 'A', .code = 30, .mods = .{ .shift = true } },
        .{ .cp = 'A', .code = 30, .mods = .{ .shift = true }, .phase = .release },
        .{ .code = K.code.lshift, .phase = .release },
        // A dead acute (it types nothing yet), then e: é.
        .{ .code = 40, .dead_pending = true },
        .{ .code = 40, .phase = .release },
        .{ .cp = 0xe9, .code = 18, .composed = true },
        .{ .code = 18, .phase = .release },
        // An arrow: a key that types nothing.
        .{ .action = K.action.left, .code = 105 },
        .{ .action = K.action.left, .code = 105, .phase = .release },
        // A held key: its press, two repeats, its release.
        .{ .cp = 'x', .code = 45 },
        .{ .cp = 'x', .code = 45, .phase = .repeat },
        .{ .cp = 'x', .code = 45, .phase = .repeat },
        .{ .cp = 'x', .code = 45, .phase = .release },
        // Prevented: q's keydown (no keypress, no text), w's beforeinput
        // (no input), with Caps Lock on.
        .{ .cp = 'q', .code = 16 },
        .{ .cp = 'W', .code = 17, .mods = .{ .caps = true } },
    };
    var press: [128]u64 = @splat(0);
    for (seq) |e| {
        const word = e.pack();
        if (e.phase == .press) press[e.code] = word;
        testKeyWord(&tp.page, input, word, press[e.code]);
    }
    tp.page.runSource("report()", "check");
    try std.testing.expectEqualStrings(
        \\log:down:a:KeyA:65:0: press:a:97 before:a:insertText:false:true input:a:insertText up:a:KeyA: down:Shift:ShiftLeft:16:1:S down:A:KeyA:65:0:S press:A:65 before:A:insertText:false:true input:A:insertText up:A:KeyA:S up:Shift:ShiftLeft: down:Dead:Quote:222:0: up:Dead:Quote: down:é:KeyE:69:0: press:é:233 before:é:insertText:false:true input:é:insertText up:é:KeyE: down:ArrowLeft:ArrowLeft:37:0: up:ArrowLeft:ArrowLeft: down:x:KeyX:88:0: press:x:120 before:x:insertText:false:true input:x:insertText down:x:KeyX:88:0:R press:x:120 before:x:insertText:false:true input:x:insertText down:x:KeyX:88:0:R press:x:120 before:x:insertText:false:true input:x:insertText up:x:KeyX: down:q:KeyQ:81:0: down:W:KeyW:87:0:K press:W:87 before:W:insertText:false:true
        \\
    , tp.host.lines.items);
}

test "script: mutation observers see the tree, attributes and text change, delivered as a microtask" {
    const tp = try TestPage.open(
        \\<body><div id="d"><p id="p">text</p></div><script>
        \\  var out = [];
        \\  var d = document.getElementById('d'), p = document.getElementById('p');
        \\  var mo = new MutationObserver(function (records, observer) {
        \\    out.push(records.map(function (r) { return r.type + ':' + (r.target.id || r.target.nodeName) + ':' + r.addedNodes.length + ':' + r.removedNodes.length + ':' + r.attributeName; }).join(',') + '|' + (observer === mo));
        \\  });
        \\  mo.observe(d, { childList: true, attributes: true, characterData: true, subtree: true });
        \\  var e = document.createElement('span'); e.id = 'e'; d.appendChild(e);
        \\  p.setAttribute('title', 't'); p.classList.add('c'); p.style.color = 'red';
        \\  p.firstChild.data = 'changed';
        \\  p.remove();
        \\  out.push('sync:' + out.length);
        \\  Promise.resolve().then(function () { out.push('after:' + out.length); });
        \\  var other = new MutationObserver(function () { out.push('other'); });
        \\  other.observe(document.body, { childList: true });
        \\  d.appendChild(document.createElement('i'));
        \\  out.push('taken:' + other.takeRecords().length);
        \\  other.disconnect();
        \\  document.body.appendChild(document.createElement('b'));
        \\  window.report = function () { console.log(out.join(' ')); };
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    tp.page.runSource("report()", "check");
    try std.testing.expectEqualStrings("log:sync:0 taken:0 childList:d:1:0:null,attributes:p:0:0:title,attributes:p:0:0:class,attributes:p:0:0:style,characterData:#text:0:0:null,childList:d:0:1:null,childList:d:1:0:null|true after:3\n", tp.host.lines.items);
}

test "script: a storage answers to names through its proxy" {
    const tp = try TestPage.open(
        \\<body><script>
        \\  var out = [];
        \\  localStorage.color = 'blue'; localStorage['n'] = 3;
        \\  out.push(localStorage.color, localStorage.n, typeof localStorage.n, localStorage.getItem('color'), localStorage.length, 'color' in localStorage, 'zz' in localStorage, localStorage.zz);
        \\  delete localStorage.color;
        \\  out.push(localStorage.length, Object.keys(localStorage).join('+'), localStorage instanceof Storage, typeof localStorage.setItem);
        \\  sessionStorage.x = 'y'; out.push(sessionStorage.getItem('x'), localStorage.getItem('x'));
        \\  console.log(out.join(' '));
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    // (`join` renders undefined and null as nothing.)
    try std.testing.expectEqualStrings("log:blue 3 string blue 2 true false  1 n true function y \n", tp.host.lines.items);
}

test "script: handler attributes and properties run, and document.write inserts after its script" {
    const tp = try TestPage.open(
        \\<body onload="window.loaded = 'body:' + (this === document.body) + ':' + event.type">
        \\<button id="b" onclick="out.push('attr:' + event.type + ':' + (this === document.getElementById('b'))); return false">B</button>
        \\<a id="l" href="/x" onclick="return false">x</a>
        \\<p id="before">before</p><script>var out = []; document.write('<i id="w">w</i>'); out.push('written:' + (document.getElementById('w').previousSibling.tagName));</script><p id="after">after</p>
        \\<script>
        \\  var b = document.getElementById('b');
        \\  b.addEventListener('click', function (e) { out.push('listener:' + e.defaultPrevented); });
        \\  b.onclick = function (e) { out.push('prop'); };
        \\  document.getElementById('w').onmouseover = null;
        \\  window.addEventListener('load', function () { out.push(window.loaded); document.write('late'); console.log(out.join(' ')); });
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    var w = tp.doc.walk(dom.document_id);
    var button: NodeId = 0;
    var link: NodeId = 0;
    while (w.next()) |id| {
        if (tp.doc.isHtml(id, "button")) button = id;
        if (tp.doc.isHtml(id, "a")) link = id;
    }
    // The property set by script replaced the attribute's handler: no
    // 'return false' now, so the click goes on; the link's attribute
    // still prevents.
    try std.testing.expect(tp.page.click(button));
    try std.testing.expect(!tp.page.click(link));
    tp.page.runSource("console.log(out.join(' '))", "check");
    // (The load listener's document.write is refused first, then it logs.)
    try std.testing.expectEqualStrings("warn:script: document.write outside a parser-inserted script is ignored\nlog:written:SCRIPT body:true:load\nlog:written:SCRIPT body:true:load prop listener:false\n", tp.host.lines.items);
}

// Acid3 on the host, when fetched (tools/fetch-acid3.sh): the page's
// scripts run, its timer chain is driven to the end on a fake clock,
// and the score is printed with the document arena's growth — the
// stage's exit criterion measured in the fast loop, never asserted.
test "script: acid3 on the host (when fetched): the score, printed" {
    const ta = std.testing.allocator;
    const dir = "tools/testdata/acid3";
    const markup = std.Io.Dir.cwd().readFileAlloc(std.testing.io, dir ++ "/test.html", ta, .limited(4 << 20)) catch return error.SkipZigTest;
    defer ta.free(markup);
    const tp = try TestPage.open(markup);
    defer tp.close();
    tp.host.dir = dir;
    try tp.page.setUrl("http://acid3.test/acid3/test.html");
    const arena_before = tp.arena.queryCapacity();
    tp.page.runScripts();
    var now: f64 = 0;
    var ticks: usize = 0;
    while (tp.page.nextDue()) |due| : (ticks += 1) {
        now = @max(now + 1, due);
        tp.page.fake_now = now;
        _ = tp.page.runDue(now);
        if (now > 300_000 or ticks > 100_000) break;
    }
    var score: []const u8 = "?";
    var w = tp.doc.walk(dom.document_id);
    while (w.next()) |id| if (tp.doc.get(id).kind == .element) if (tp.doc.getAttr(id, "id")) |i| if (std.mem.eql(u8, i, "score")) {
        score = try tp.doc.textContent(id, tp.arena.allocator());
    };
    std.debug.print("acid3 (host): {s}/100 after {d} timer ticks and {d} ms of page time; document arena +{d} KB; {d} script errors\n", .{ score, ticks, @as(u64, @intFromFloat(now)), (tp.arena.queryCapacity() - arena_before) / 1024, tp.page.script_errors });
    // The harness's log names each failing test: printed for the next round.
    tp.page.runSource("console.log(typeof log === 'string' ? log : '(no log)')", "acid3 log");
    const at = std.mem.lastIndexOf(u8, tp.host.lines.items, "log:") orelse 0;
    std.debug.print("{s}\n", .{tp.host.lines.items[at..]});
}

test "script: a frame's scripts run in a realm of their own and reach the parent" {
    const tp = try TestPage.open(
        \\<body><script>
        \\  var marker = 1; var got = null;
        \\  var f = document.createElement('iframe'); f.src = '/frame.html'; document.body.appendChild(f);
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    _ = tp.page.runDue(1000); // the frame's load: its document, realm and scripts
    try tp.evalOk("console.log(got, count, f.contentWindow.fromFrame, f.contentWindow.Array === Array, f.contentWindow.document.getElementById('fp') instanceof f.contentWindow.HTMLElement, f.contentWindow.parent === window, f.contentDocument.body.tagName)");
    try std.testing.expectEqualStrings("log:number:own:IFRAME:in the frame 1 7 false true true BODY\n", tp.host.lines.items);
}

test "script: a reclaim frees detached nodes and keeps what a script or the tree holds" {
    const tp = try TestPage.open(
        \\<body><div id="d"><span>a</span></div>
        \\<script>
        \\  var d = document.getElementById('d');
        \\  for (var i = 0; i < 300; i++) d.innerHTML = '<p class="c' + i + '">' + i + '</p><b>x</b>';
        \\  globalThis.keep = document.createElement('div');
        \\  keep.foo = 7; keep.appendChild(document.createElement('span')); keep.firstChild.textContent = 'held';
        \\  var gone = document.createElement('i'); gone.appendChild(document.createElement('u')); gone = null;
        \\  document.body.expando = 42;
        \\  document.body.addEventListener('click', function () { document.body.setAttribute('hit', 'yes'); });
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    const before = tp.doc.nodes.len;
    try std.testing.expect(before > 600);
    const freed = tp.page.reclaim();
    try std.testing.expect(freed >= 590); // 300 rewrites, two elements and a text each, less the last
    try std.testing.expectEqual(freed, tp.doc.free_ids.items.len);
    // The held subtree, the in-tree expando and the listener are all there.
    try tp.evalOk("var q = document.querySelector('#d p'); console.log(keep.foo, keep.firstChild && keep.firstChild.textContent, document.body.expando, q && q.textContent, d.childNodes.length, keep.childNodes.length)");
    try std.testing.expectEqualStrings("log:7 held 42 299 2 1\n", tp.host.lines.items);
    // New nodes take the freed slots: the store does not grow.
    try tp.evalOk("for (var j = 0; j < 100; j++) d.innerHTML = '<p>' + j + '</p>'");
    try std.testing.expectEqual(before, tp.doc.nodes.len);
    var w2 = tp.doc.walk(dom.document_id);
    var body: NodeId = 0;
    while (w2.next()) |id| if (tp.doc.isHtml(id, "body")) {
        body = id;
    };
    try std.testing.expect(tp.page.click(body));
    try std.testing.expectEqualStrings("yes", tp.doc.getAttr(body, "hit").?);
}

test "script: a created element whose attributes were set by property is reclaimed whole" {
    // The names here ("class", "style", "id", "hidden") are the engine's
    // own literals; the node owns its strings and frees them when swept.
    const tp = try TestPage.openOnHeap(
        \\<body><script>
        \\  for (var i = 0; i < 50; i++) {
        \\    var e = document.createElement('div');
        \\    e.className = 'a b'; e.id = 'x' + i; e.style.color = 'red'; e.hidden = true;
        \\    e.classList.add('c'); e.toggleAttribute('open'); e.setAttribute('data-n', i); e.setAttribute('data-n', i + 1);
        \\    var c = e.cloneNode(true); c.className = 'z'; c.title = 't';
        \\  }
        \\  e = null; c = null;
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    try std.testing.expect(tp.page.reclaim() >= 98);
    try std.testing.expectEqualStrings("", tp.host.lines.items);
}

test "script: what a polyfill loader asks before it loads: script kinds and the observer entry" {
    const tp = try TestPage.open(
        \\<body><script>
        \\  console.log(HTMLScriptElement.supports('importmap'), HTMLScriptElement.supports('module'), HTMLScriptElement.supports('speculationrules'));
        \\  console.log('IntersectionObserver' in window && 'IntersectionObserverEntry' in window && 'intersectionRatio' in IntersectionObserverEntry.prototype && 'isIntersecting' in IntersectionObserverEntry.prototype);
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    try std.testing.expectEqualStrings("log:true true false\nlog:true\n", tp.host.lines.items);
}

test "script: a control keeps a custom validity message and is invalid while it has one" {
    const tp = try TestPage.open(
        \\<body><input id="i"><button id="b" disabled></button><script>
        \\  var i = document.getElementById('i'), heard = 0;
        \\  i.addEventListener('invalid', function () { heard++; });
        \\  console.log(i.checkValidity(), i.validity.valid, i.validationMessage === '', i.willValidate, document.getElementById('b').willValidate);
        \\  i.setCustomValidity('no');
        \\  console.log(i.checkValidity(), i.reportValidity(), i.validity.customError, i.validationMessage, heard);
        \\  i.setCustomValidity('');
        \\  console.log(i.checkValidity(), i.validity.valid);
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    try std.testing.expectEqualStrings("log:true true true true false\nlog:false false true no 2\nlog:true true\n", tp.host.lines.items);
}

test "script: a blob: URL is its Blob's text for a script, an import and an inserted module, until revoked" {
    const tp = try TestPage.open(
        \\<body><script>
        \\  var u = URL.createObjectURL(new Blob(['globalThis.classic = 7;'], { type: 'text/javascript' }));
        \\  var s = document.createElement('script'); s.src = u; s.onload = function () { console.log('classic', classic); };
        \\  document.head.appendChild(s);
        \\  var m = URL.createObjectURL(new Blob(['export const v = 41; globalThis.ran = (globalThis.ran || 0) + 1;'], { type: 'text/javascript' }));
        \\  import(m).then(function (ns) {
        \\    console.log('import', ns.v, ran);
        \\    URL.revokeObjectURL(m);
        \\    var gone = URL.createObjectURL(new Blob(['export default 1'])); URL.revokeObjectURL(gone);
        \\    return import(gone).then(function () { console.log('revoked loaded'); }, function () { console.log('revoked refused'); });
        \\  });
        \\  try { URL.createObjectURL('x'); } catch (e) { console.log(e instanceof TypeError); }
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    var i: usize = 0;
    while (i < 8) : (i += 1) _ = tp.page.runDue(@floatFromInt(i * 10));
    const out = tp.host.lines.items;
    try std.testing.expect(std.mem.indexOf(u8, out, "log:true\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "log:classic 7\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "log:import 41 1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "log:revoked refused\n") != null);
}

test "script: the wrappers survive a collection at every safe point" {
    const tp = try TestPage.open(
        \\<body><div id="d"><span>a</span><span>b</span></div>
        \\<script>
        \\  var d = document.getElementById('d');
        \\  d.addEventListener('click', function () { d.setAttribute('clicked', 'yes'); });
        \\  for (var i = 0; i < 200; i++) { var s = document.createElement('span'); s.textContent = 'n' + i; d.appendChild(s); }
        \\  var kept = d.children[3];
        \\  for (var j = 0; j < 2000; j++) { var junk = { a: [j, j + 1], b: 'x' + j }; }
        \\  console.log(d.children.length, kept === d.children[3], kept.textContent);
        \\</script></body>
    );
    defer tp.close();
    tp.vm.heap.stress = true;
    tp.page.runScripts();
    var w = tp.doc.walk(dom.document_id);
    var div: NodeId = 0;
    while (w.next()) |id| if (tp.doc.isHtml(id, "div")) {
        div = id;
    };
    try std.testing.expect(tp.page.click(div));
    try std.testing.expectEqualStrings("yes", tp.doc.getAttr(div, "clicked").?);
    try std.testing.expectEqualStrings("log:202 true n1\n", tp.host.lines.items);
    try std.testing.expect(tp.vm.heap.collections > 0);
}

test "script: a bare wrapper of a node in the tree goes when nothing holds it; one with something on it stays" {
    const tp = try TestPage.open(
        \\<body><div id=d></div><script>
        \\  var d = document.getElementById('d');
        \\  for (var i = 0; i < 300; i++) d.appendChild(document.createElement('p'));
        \\  var ps = d.querySelectorAll('p');
        \\  ps[1].mark = 'expando';
        \\  ps[2].addEventListener('click', function () {});
        \\  var wm = new WeakMap(); wm.set(ps[3], 'weak');
        \\  var ws = new WeakSet(); ws.add(ps[4]);
        \\  var held = ps[5];
        \\  ps = null;
        \\  function check() {
        \\    var c = d.children;
        \\    return [c[1].mark, wm.get(c[3]), ws.has(c[4]), c[5] === held, c[0] === d.children[0], c[6].tagName].join(',');
        \\  }
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    const before = tp.page.wrappers.count();
    // Two collections: one handed out since the last is kept through the
    // next (`wrapper_touched`).
    tp.vm.heap.collect();
    tp.vm.heap.collect();
    const after = tp.page.wrappers.count();
    // 300 wrappers made by the scan; the bare ones went (the five kept,
    // the div, the body and the document's own stay).
    try std.testing.expect(before >= 300);
    try std.testing.expect(after < 20);
    tp.page.runSource("console.log(check())", "check");
    try std.testing.expectEqualStrings("log:expando,weak,true,true,true,P\n", tp.host.lines.items);
}

test "script: a detached tree's wrappers live while the script holds any of it" {
    // Svelte's shape: expandos (a symbol-keyed object, a listener, an
    // identity kept in a Map) set on the elements of a template's clone,
    // the elements let go, collections, then the clone inserted and the
    // elements found again from the document.
    const tp = try TestPage.open(
        \\<body><ul id=list></ul><script>
        \\  var key = Symbol('events');
        \\  var t = document.createElement('template');
        \\  t.innerHTML = '<li><label>a</label><button>x</button></li>';
        \\  var seen = new Map();
        \\  function make(i) {
        \\    var frag = t.content.cloneNode(true);
        \\    var label = frag.firstChild.firstChild;
        \\    label[key] = { dblclick: 'h' + i };
        \\    label.addEventListener('click', function () { label.setAttribute('heard', 'yes'); });
        \\    seen.set(frag.firstChild.lastChild, i);
        \\    return frag;
        \\  }
        \\  var frags = [];
        \\  for (var i = 0; i < 3; i++) frags.push(make(i));
        \\  for (var j = 0; j < 3000; j++) { var junk = { a: [j], b: 'x' + j }; }
        \\  var list = document.getElementById('list');
        \\  frags.forEach(function (f) { list.appendChild(f); });
        \\  frags = null;
        \\  var out = [];
        \\  for (var k = 0; k < 3; k++) {
        \\    var li = list.children[k];
        \\    out.push(li.firstChild[key] && li.firstChild[key].dblclick, seen.get(li.lastChild));
        \\  }
        \\  console.log(out.join(','));
        \\</script></body>
    );
    defer tp.close();
    tp.vm.heap.stress = true;
    tp.page.runScripts();
    try std.testing.expectEqualStrings("log:h0,0,h1,1,h2,2\n", tp.host.lines.items);
    var w = tp.doc.walk(dom.document_id);
    var label: NodeId = 0;
    while (w.next()) |id| if (tp.doc.isHtml(id, "label")) {
        label = id;
        break;
    };
    try std.testing.expect(tp.page.click(label));
    try std.testing.expectEqualStrings("yes", tp.doc.getAttr(label, "heard").?);
    try std.testing.expect(tp.vm.heap.collections > 0);
}

test "script: custom elements upgrade, construct and hear their reactions when the operation ends" {
    // HTML §4.13: the parser's elements upgrade in document order when
    // their definition arrives; createElement constructs at once; each
    // callback runs after the DOM operation that caused it and before
    // the script sees the operation return.
    const tp = try TestPage.open(
        \\<body><x-a id=one data-k=1></x-a><div><x-a id=two></x-a></div><x-b id=early></x-b><script>
        \\  var out = [];
        \\  var log = function (s) { out.push(s); };
        \\  log('undef:' + document.querySelectorAll(':not(:defined)').length);
        \\  class A extends HTMLElement {
        \\    static get observedAttributes() { return ['data-k']; }
        \\    constructor() { super(); this.made = true; log('ctor:' + (this.id || '?')); }
        \\    connectedCallback() { log('conn:' + this.id); }
        \\    disconnectedCallback() { log('disc:' + this.id); }
        \\    attributeChangedCallback(n, o, v) { log('attr:' + this.id + ':' + n + ':' + o + '>' + v); }
        \\  }
        \\  customElements.whenDefined('x-a').then(function (c) { log('when:' + (c === A)); });
        \\  customElements.define('x-a', A);
        \\  log('defined:' + (customElements.get('x-a') === A) + ':' + customElements.getName(A));
        \\  var one = document.getElementById('one');
        \\  log('proto:' + (one instanceof A) + ':' + one.made + ':' + one.matches(':defined'));
        \\  one.setAttribute('data-k', '2');
        \\  log('after-set');
        \\  one.setAttribute('title', 'not watched');
        \\  var c = document.createElement('x-a');
        \\  log('created:' + (c instanceof A) + ':' + c.made);
        \\  c.id = 'three';
        \\  document.body.appendChild(c);
        \\  log('appended');
        \\  c.remove();
        \\  log('removed');
        \\  var host = document.createElement('div');
        \\  host.innerHTML = '<x-a id=four></x-a>';
        \\  log('detached:' + (host.firstChild instanceof A));
        \\  document.body.appendChild(host);
        \\  log('inner:' + (host.firstChild instanceof A));
        \\  var n = new A();
        \\  log('new:' + n.localName + ':' + n.made);
        \\  var clone = one.cloneNode();
        \\  log('clone:' + (clone instanceof A));
        \\  try { customElements.define('x-a', class extends HTMLElement {}); } catch (e) { log('dup:' + e.name); }
        \\  try { customElements.define('nohyphen', class extends HTMLElement {}); } catch (e) { log('bad:' + e.name); }
        \\  try { new HTMLElement(); } catch (e) { log('illegal:' + e.name); }
        \\  customElements.define('x-b', class extends HTMLElement { constructor() { super(); throw new Error('boom'); } });
        \\  log('failed:' + document.getElementById('early').matches(':defined'));
        \\  window.report = function () { console.log(out.join(' ')); };
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    tp.page.runSource("report()", "check");
    try std.testing.expect(std.mem.startsWith(u8, tp.host.lines.items, "err:script: uncaught Error: boom"));
    const want = "undef:3 ctor:one attr:one:data-k:null>1 conn:one ctor:two conn:two defined:true:x-a proto:true:true:true attr:one:data-k:1>2 after-set ctor:? created:true:true conn:three appended disc:three removed detached:false ctor:four conn:four inner:true ctor:? new:x-a:true ctor:one attr:one:data-k:null>2 clone:true dup:NotSupportedError bad:SyntaxError illegal:TypeError failed:false when:true\n";
    const at = std.mem.indexOf(u8, tp.host.lines.items, "log:") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(want, tp.host.lines.items[at + 4 ..]);
}

test "script: scripts a script inserts run, a src or a module on the next turn, then hear load or error" {
    // HTML §4.12.1.1: an inline classic script runs as its insertion
    // returns; a `src` or module script from the loop's next turn, in
    // order, then `load` (or `error`); one `innerHTML` made never runs;
    // a `data:` module is importable (a saved page's inlined modules).
    const tp = try TestPage.open(
        \\<body><script>
        \\  var out = [];
        \\  var s = document.createElement('script');
        \\  s.textContent = "out.push('inline:' + (document.currentScript === s));";
        \\  document.body.appendChild(s);
        \\  out.push('after-inline');
        \\  var c = document.createElement('script');
        \\  c.onload = function () { out.push('load:' + fromClassic); };
        \\  c.src = 'classic.js';
        \\  document.body.appendChild(c);
        \\  out.push('queued:' + typeof fromClassic);
        \\  var m = document.createElement('script');
        \\  m.type = 'module';
        \\  m.src = 'lib/greet.js';
        \\  m.addEventListener('load', function () { out.push('module-load'); });
        \\  document.body.appendChild(m);
        \\  var bad = document.createElement('script');
        \\  bad.src = 'nowhere.js';
        \\  bad.onerror = function () { out.push('error'); };
        \\  document.body.appendChild(bad);
        \\  var d = document.createElement('div');
        \\  d.innerHTML = "<script>out.push('never')<\/script>";
        \\  document.body.appendChild(d);
        \\  document.body.appendChild(s);
        \\  import('data:text/javascript,export const v = 41 + 1;').then(function (ns) { out.push('data:' + ns.v); });
        \\  window.report = function () { console.log(out.join(' ')); };
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    while (tp.page.nextDue()) |due| {
        tp.page.fake_now = due;
        _ = tp.page.runDue(due);
    }
    tp.page.runSource("report()", "check");
    const at = std.mem.indexOf(u8, tp.host.lines.items, "log:") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("inline:true after-inline queued:undefined data:42 load:classic module-load error\n", tp.host.lines.items[at + 4 ..]);
}

test "script: what a component library leans on: a template's innerHTML, subclassed platform classes, polling timers" {
    // A template's markup is its content (Lit builds every component's
    // template so); `class X extends EventTarget` gets X's prototype;
    // element.scroll exists; a zero timeout set from a timer waits for
    // the next turn, and nested past five deep waits 4 ms (HTML §8.6).
    const tp = try TestPage.open(
        \\<body><script>
        \\  var out = [];
        \\  var t = document.createElement('template');
        \\  t.innerHTML = '<slot></slot><b>x</b>';
        \\  out.push('template:' + t.content.childNodes.length + ':' + t.childNodes.length + ':' + t.innerHTML);
        \\  class Bus extends EventTarget { hi() { return 'hi'; } }
        \\  var b = new Bus();
        \\  out.push('subclass:' + (b instanceof Bus) + ':' + b.hi());
        \\  out.push('scroll:' + typeof document.body.scroll + ':' + typeof document.body.scrollTo);
        \\  var n = 0, at = [];
        \\  function poll() { n++; at.push(performance.now()); if (n < 8) setTimeout(poll, 0); }
        \\  setTimeout(poll, 0);
        \\  window.report = function () { out.push('polls:' + n); console.log(out.join(' ')); };
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    // One turn at time 0 runs only the first poll.
    _ = tp.page.runDue(0);
    tp.page.runSource("report()", "check");
    try std.testing.expect(std.mem.indexOf(u8, tp.host.lines.items, "log:template:2:0:<slot></slot><b>x</b> subclass:true:hi scroll:function:function polls:1") != null);
    // The rest, on later turns: the clock moves 4 ms a poll past five.
    var turns: usize = 0;
    while (tp.page.nextDue()) |due| : (turns += 1) {
        if (turns > 100) break;
        tp.page.fake_now = due;
        _ = tp.page.runDue(due);
    }
    tp.page.runSource("report()", "check");
    try std.testing.expect(std.mem.indexOf(u8, tp.host.lines.items, "polls:8") != null);
    try std.testing.expect(tp.page.fake_now >= 8);
}

test "script: shadow trees: slots, retargeted events, scoped and adopted styles, declarative roots" {
    // DOM §4.2.2 and §4.8, CSS Scoping: a custom element's shadow root,
    // its slots taking the host's children by name, events leaving the
    // shadow tree retargeted to the host, `:host`, `::slotted` and a
    // shadow tree's own rules (from a constructed sheet it adopted) that
    // neither leak out nor let the page's rules in; and a
    // `<template shadowrootmode>` the parser turned into a shadow root.
    const tp = try TestPage.open(
        \\<body><style>p { color: rgb(0, 0, 255) } x-card { display: block; padding-left: 1px } .outer { margin-left: 3px }</style>
        \\<x-card id=card><span id=t slot=title class=outer>Title</span><p id=body>Body text</p></x-card>
        \\<div id=dsd><template shadowrootmode=open><style>:host { border-top: 2px solid } p { color: rgb(255, 0, 0) }</style><p id=inner>inner</p><slot></slot></template><p id=light>light</p></div>
        \\<div id=shut></div>
        \\<script>
        \\  var out = [];
        \\  var log = function (s) { out.push(s); };
        \\  class Card extends HTMLElement {
        \\    constructor() {
        \\      super();
        \\      var r = this.attachShadow({ mode: 'open' });
        \\      var sheet = new CSSStyleSheet();
        \\      sheet.replaceSync(':host { padding-left: 7px } ::slotted(span) { color: rgb(0, 128, 0) } h2 { color: rgb(1, 2, 3) } p { color: rgb(9, 9, 9) }');
        \\      r.adoptedStyleSheets = [sheet];
        \\      r.innerHTML = '<div class=wrap><h2 id=h><slot name=title>Untitled</slot></h2><slot id=main></slot><slot name=empty><b id=fb>fallback</b></slot></div>';
        \\      r.querySelector('#main').addEventListener('slotchange', function (e) { log('slotchange:' + e.target.id + ':' + e.target.assignedNodes().length); });
        \\    }
        \\  }
        \\  customElements.define('x-card', Card);
        \\  var card = document.getElementById('card'), r = card.shadowRoot;
        \\  log('root:' + r.mode + ':' + (r.host === card) + ':' + (r instanceof ShadowRoot) + ':' + (r instanceof DocumentFragment));
        \\  var h = r.querySelector('#h');
        \\  log('scoped:' + (document.getElementById('h') === null) + ':' + (r.getElementById('h') === h) + ':' + document.querySelectorAll('slot').length);
        \\  var t = document.getElementById('t');
        \\  var titleSlot = r.querySelector('slot[name=title]');
        \\  log('slot:' + (t.assignedSlot === titleSlot) + ':' + titleSlot.assignedNodes().length + ':' + r.querySelector('#main').assignedElements()[0].id + ':' + r.querySelector('slot[name=empty]').assignedNodes().length + ':' + r.querySelector('slot[name=empty]').assignedNodes({ flatten: true })[0].id);
        \\  log('root-node:' + (h.getRootNode() === r) + ':' + (h.getRootNode({ composed: true }) === document) + ':' + h.isConnected + ':' + (h.parentNode.parentNode === r) + ':' + (r.parentNode === null));
        \\  var dsd = document.getElementById('dsd');
        \\  log('declarative:' + (dsd.shadowRoot !== null) + ':' + dsd.shadowRoot.querySelector('#inner').textContent + ':' + (dsd.querySelector('template') === null));
        \\  var shut = document.getElementById('shut').attachShadow({ mode: 'closed' });
        \\  log('closed:' + (document.getElementById('shut').shadowRoot === null) + ':' + shut.mode);
        \\  try { document.createElement('a').attachShadow({ mode: 'open' }); } catch (e) { log('host:' + e.name); }
        \\  card.addEventListener('click', function (e) { log('card-sees:' + e.target.id + ':' + e.composedPath().length); });
        \\  r.addEventListener('click', function (e) { log('root-sees:' + e.target.id); });
        \\  document.addEventListener('click', function (e) { log('doc-sees:' + e.target.id); });
        \\  document.addEventListener('ping', function () { log('ping-escaped'); });
        \\  r.addEventListener('ping', function (e) { log('ping:' + e.target.id + ':' + e.composed); });
        \\  h.click();
        \\  h.dispatchEvent(new CustomEvent('ping', { bubbles: true }));
        \\  card.appendChild(document.createElement('i'));
        \\  window.report = function () {
        \\    var c = function (el, p) { return getComputedStyle(el).getPropertyValue(p); };
        \\    log('style:' + c(h, 'color') + '|' + c(document.getElementById('body'), 'color') + '|' + c(t, 'color') + '|' + c(t, 'margin-left') + '|' + c(card, 'padding-left') + '|' + c(dsd.shadowRoot.querySelector('#inner'), 'color') + '|' + c(document.getElementById('light'), 'color') + '|' + c(dsd, 'border-top-width'));
        \\    console.log(out.join(' '));
        \\  };
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    tp.page.runSource("report()", "check");
    const at = std.mem.indexOf(u8, tp.host.lines.items, "log:") orelse {
        std.debug.print("{s}\n", .{tp.host.lines.items});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqualStrings("root:open:true:true:true scoped:true:true:0 slot:true:1:body:0:fb root-node:true:true:true:true:true declarative:true:inner:true closed:true:closed host:NotSupportedError root-sees:h card-sees:card:8 doc-sees:card slotchange:main:1 ping:h:false slotchange:main:2 style:rgb(1, 2, 3)|rgb(0, 0, 255)|rgb(0, 128, 0)|3px|1px|rgb(255, 0, 0)|rgb(0, 0, 255)|2px\n", tp.host.lines.items[at + 4 ..]);
}

/// Run `markup`'s scripts (and the timers they set, to quiet), then
/// expect the page's log to be `want` exactly.
fn expectPageLog(markup: []const u8, want: []const u8) !void {
    const tp = try TestPage.open(markup);
    defer tp.close();
    tp.page.runScripts();
    var turns: usize = 0;
    while (tp.page.nextDue()) |due| : (turns += 1) {
        if (turns > 200) break;
        tp.page.fake_now = @max(tp.page.fake_now, due);
        _ = tp.page.runDue(tp.page.fake_now);
    }
    std.testing.expectEqualStrings(want, tp.host.lines.items) catch |e| {
        std.debug.print("got:\n{s}\n", .{tp.host.lines.items});
        return e;
    };
}

test "script: attribute nodes and the live NamedNodeMap" {
    // DOM §4.9: an Attr is a Node of its element's attribute, the same
    // object each time; `attributes` is live, indexed and named.
    try expectPageLog(
        \\<body><div id="d" title="t" data-x="1"></div><script>
        \\  var d = document.getElementById('d'), m = d.attributes, o = [];
        \\  o.push(m === d.attributes, m.length, m[0].name, m[1].value, m.title.value, m['data-x'].name, m.item(5), m[9], typeof Attr, m instanceof NamedNodeMap);
        \\  var a = d.getAttributeNode('title');
        \\  o.push(a === d.getAttributeNode('title'), a === m.title, a instanceof Attr, a instanceof Node, a.nodeType, a.nodeName, a.ownerElement === d, a.specified, a.namespaceURI, a.prefix, a.localName);
        \\  a.value = 'u'; o.push(d.getAttribute('title'));
        \\  d.setAttribute('title', 'v'); o.push(a.value);
        \\  d.setAttribute('lang', 'en'); o.push(m.length, m[2].name, Object.keys(m).join(','), 'lang' in m, 2 in m, 3 in m);
        \\  var c = document.createAttribute('Foo'); c.value = 'bar';
        \\  o.push(c.name, c.ownerElement, d.setAttributeNode(c), d.getAttribute('foo'), c.ownerElement === d, m.length);
        \\  var c2 = document.createAttribute('foo'); c2.value = 'baz';
        \\  o.push(d.setAttributeNode(c2) === c, c.ownerElement, c.value, d.getAttribute('foo'));
        \\  var e = document.createElement('p');
        \\  try { e.setAttributeNode(c2); } catch (x) { o.push(x.name); }
        \\  o.push(d.removeAttributeNode(c2) === c2, c2.ownerElement, d.hasAttribute('foo'));
        \\  try { d.removeAttributeNode(c2); } catch (x) { o.push(x.name); }
        \\  d.removeAttribute('lang'); o.push(m.length, m.lang);
        \\  var t = m.removeNamedItem('title'); o.push(t === a, a.ownerElement, a.value, d.hasAttribute('title'));
        \\  try { m.removeNamedItem('nope'); } catch (x) { o.push(x.name); }
        \\  o.push(m.setNamedItem(a), d.getAttribute('title'), typeof m.item, Object.prototype.toString.call(m), Object.prototype.toString.call(a));
        \\  var names = []; for (var at of d.attributes) names.push(at.name + '=' + at.value); o.push(names.join('&'));
        \\  o.push(d.getAttributeNames().join(','), d.hasAttributes(), e.hasAttributes(), e.attributes.length);
        \\  try { document.createAttribute('a b'); } catch (x) { o.push(x.name); }
        \\  console.log(o.join(' '));
        \\</script></body>
    ,
        "log:true 3 id t t data-x   function true true true true true 2 title true true   title u v 4 data-x 0,1,2,3 true true true foo   bar true 5 true  bar baz InUseAttributeError true  false NotFoundError 3  true  v false NotFoundError  v function [object NamedNodeMap] [object Attr] id=d&data-x=1&title=v id,data-x,title true false 0 InvalidCharacterError\n",
    );
}

test "script: :scope in queries, and CSS.supports answers what the style parser keeps" {
    // Selectors 4 §14.3: `:scope` is the element queried (a site's
    // `querySelector(':scope > a')` was null); CSS Conditional 3 §8.1:
    // `CSS.supports` had answered false to everything.
    try expectPageLog(
        \\<body><div id="d"><a id="a1"></a><p><a id="a2"></a></p></div><script>
        \\  var d = document.getElementById('d'), o = [];
        \\  o.push(d.querySelector(':scope > a').id, d.querySelectorAll(':scope a').length, d.querySelectorAll(':scope > p > a')[0].id, d.querySelector(':scope'), d.matches(':scope'), document.getElementById('a2').closest(':scope') && document.getElementById('a2').closest(':scope').id, document.querySelectorAll(':scope').length);
        \\  o.push(CSS.supports('display', 'grid'), CSS.supports('display', 'nonsense'), CSS.supports('(display: flex)'), CSS.supports('display: flex'), CSS.supports('(display: flex) and (not (color: nope))'), CSS.supports('(gap: 1px) or (bogus-prop: 1)'), CSS.supports('selector(:has(a))'), CSS.supports('selector(a >>> b)'), CSS.supports('--x', 'anything'), CSS.supports('margin', '1px 2px'), CSS.supports('color', 'red !important'), CSS.supports(''));
        \\  o.push(CSS.escape('a b'), CSS.escape('1x'), CSS.escape('-'), CSS.escape('-1'), CSS.escape('x.y#z'), CSS.escape('\0'));
        \\  console.log(o.join(' '));
        \\</script></body>
    ,
        "log:a1 2 a2  true a2 1 true false true true true true true false true true true false a\\ b \\31 x \\- -\\31  x\\.y\\#z \u{FFFD}\n",
    );
}

test "script: streams come in on first touch and carry the platform's bodies" {
    // A Next.js bootstrap's `new ReadableStream({start(c){…}})` met a
    // ReferenceError on the board; `response.body.getReader()` reads the
    // fetched bytes; compression round-trips over std's flate.
    try expectPageLog(
        \\<body><script>
        \\  var o = [];
        \\  var log = function () { o.push(Array.prototype.join.call(arguments, ':')); };
        \\  log('types', typeof ReadableStream, typeof WritableStream, typeof TransformStream, typeof TextDecoderStream, typeof DecompressionStream, typeof Attr);
        \\  var chunks = ['a', 'b'];
        \\  var rs = new ReadableStream({ start: function (c) { chunks.forEach(function (x) { c.enqueue(x); }); c.close(); } });
        \\  (async function () {
        \\    var got = []; for await (var x of rs) got.push(x); log('iter', got.join(''));
        \\    var r = await fetch('/api/data.json');
        \\    log('fetched', r instanceof Response, r.bodyUsed, r.headers.get('content-type'), r.redirected);
        \\    var rd = r.body.getReader(), all = [];
        \\    for (;;) { var step = await rd.read(); if (step.done) break; all.push(step.value instanceof Uint8Array, step.value.length); }
        \\    log('read', all.join(','), r.bodyUsed);
        \\    try { await r.text(); } catch (e) { log('again', e.name); }
        \\    var r2 = await fetch('/api/data.json'); var c2 = r2.clone();
        \\    log('json', (await r2.json()).n, (await c2.text()).length);
        \\    log('made', await new Response(new ReadableStream({ start: function (c) { c.enqueue(new TextEncoder().encode('h\u00e9')); c.enqueue(new Uint8Array([0x6c, 0x6c, 0x6f])); c.close(); } })).text());
        \\    log('bytes', (await new Response('xyz').arrayBuffer()).byteLength, (await new Response(new Uint8Array([1, 2])).bytes()).join(''));
        \\    log('blob', await new Response(new Blob(['in a blob']).stream()).text());
        \\    var ts = new ReadableStream({ start: function (c) { var b = new TextEncoder().encode('\u20ac!'); c.enqueue(b.subarray(0, 2)); c.enqueue(b.subarray(2)); c.close(); } }).pipeThrough(new TextDecoderStream());
        \\    var parts = []; for await (var p of ts) parts.push(p); log('decoded', parts.join('|'));
        \\    var packed = new Uint8Array([31, 139, 8, 0, 0, 0, 0, 0, 2, 255, 203, 72, 205, 201, 201, 87, 200, 64, 144, 0, 128, 136, 249, 229, 17, 0, 0, 0]);
        \\    var back = await new Response(new Response(packed).body.pipeThrough(new DecompressionStream('gzip'))).text();
        \\    var raw = await new Response(new Response(new Uint8Array([203, 72, 205, 201, 201, 87, 200, 64, 144, 0])).body.pipeThrough(new DecompressionStream('deflate-raw'))).text();
        \\    log('gzip', typeof CompressionStream, back, raw);
        \\    try { await new Response(new Response(new Uint8Array([1, 2, 3])).body.pipeThrough(new DecompressionStream('deflate'))).text(); } catch (e) { log('corrupt', e.name); }
        \\    var rq = new Request('/post', { method: 'POST', body: 'a=1' });
        \\    log('request', rq.url, rq.method, await rq.text(), rq.bodyUsed);
        \\    var ac = new AbortController(); ac.abort();
        \\    try { await fetch('/api/data.json', { signal: ac.signal }); } catch (e) { log('aborted', e.name); }
        \\    log('timeout', AbortSignal.timeout(5).aborted);
        \\    console.log(o.join(' '));
        \\  })().catch(function (e) { console.log('failed', e, o.join(' ')); });
        \\</script></body>
    ,
        "log:types:function:function:function:function:function:function iter:ab fetched:true:false:application/json:false read:true,8:true again:TypeError json:7:8 made:h\u{e9}llo bytes:3:12 blob:in a blob decoded:\u{20ac}! gzip:undefined:hello hello hello:hello hello hello corrupt:TypeError request:http://example.test:8080/post:POST:a=1:true aborted:AbortError timeout:false\n",
    );
}

test "script: a feed read three ways, round after round, in a small heap: the level holds" {
    // bench/js/page/feed-mem.js, shorter: a reply read whole, as a stream
    // with `s += chunk`, and as Uint8Arrays into a Blob, compared, parsed
    // and put in, eight times in a 6 MB cell heap with a reply a
    // fiftieth of it. The cell heap kept dead large cells the size
    // they were made and small ones in their class: a page reading a
    // 700 KB reply as a stream had 43 MB of its 48 free and could not
    // have 1 KB (2026-12-19).
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    var posts: usize = 0;
    while (body.items.len < 120 << 10) : (posts += 1) try body.print(std.testing.allocator, "<article data-id=\"{d}\"><h2>Post {d} \u{2014} caf\u{e9}</h2><p>Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor.</p></article>\n", .{ posts, posts });
    const tp = try TestPage.openSized(
        \\<body><main id=feed></main><script>
        \\  var feed = document.getElementById('feed'), out = [], kept = [];
        \\  var put = function (html, how) { var part = document.createElement('section'); if (how === 0) { var t = document.createElement('template'); t.innerHTML = html; part.appendChild(t.content); } else if (how === 1) { var d = new DOMParser().parseFromString(html, 'text/html'); part.append.apply(part, Array.prototype.slice.call(d.body.childNodes)); } else part.setHTMLUnsafe(html); feed.appendChild(part); kept.push(part); while (kept.length > 1) kept.shift().remove(); return part.querySelectorAll('article').length; };
        \\  (async function () {
        \\    for (var i = 0; i < 8; i++) {
        \\      var a = await (await fetch('/feed?' + i)).text();
        \\      var r = await fetch('/feed?' + i), rd = r.body.getReader(), dec = new TextDecoder(), b = '';
        \\      for (;;) { var s = await rd.read(); if (s.done) break; b += dec.decode(s.value, { stream: true }); }
        \\      b += dec.decode();
        \\      var chunks = []; for await (var c of (await fetch('/feed?' + i)).body) chunks.push(c);
        \\      var t = await new Blob(chunks).text();
        \\      out.push((a === b && b === t) + ':' + put(a, i % 3));
        \\      __round();
        \\    }
        \\    console.log(out.join(' '));
        \\  })().catch(function (e) { console.log('failed ' + e); });
        \\</script></body>
    , true, 6 << 20);
    defer tp.close();
    const Rounds = struct {
        var live: [8]usize = @splat(0);
        var n: usize = 0;
        fn round(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
            vm.heap.collect();
            if (n < live.len) live[n] = vm.heap.live_bytes;
            n += 1;
            return Value.undefined_;
        }
    };
    Rounds.n = 0;
    _ = try tp.vm.defineNative(tp.vm.global, "__round", 0, Rounds.round);
    tp.host.mpage = &tp.page;
    tp.page.host.start = TestHost.start;
    tp.page.runScripts();
    const p = &tp.page;
    var done: u32 = 0;
    var turns: usize = 0;
    while (turns < 200) : (turns += 1) {
        if (done < tp.host.n_started) {
            const id = done;
            done += 1;
            p.netDeliver(id, .{ .head = .{ .status = 200, .url = "http://example.test:8080/feed", .ct = "text/html", .redirected = false } }, false);
            // Network-sized chunks, a character cut now and then.
            var at: usize = 0;
            var k: usize = 0;
            while (at < body.items.len) : (k += 1) {
                const n = @min(body.items.len - at, @as(usize, 1000) + (k % 7) * 1531);
                p.netDeliver(id, .{ .chunk = body.items[at .. at + n] }, false);
                at += n;
            }
            p.netDeliver(id, .{ .end = null }, false);
            _ = p.reclaim();
            continue;
        }
        const due = p.nextDue() orelse break;
        p.fake_now = @max(p.fake_now, due);
        _ = p.runDue(p.fake_now);
    }
    const lines = tp.host.lines.items;
    std.testing.expect(std.mem.indexOf(u8, lines, "err:") == null) catch |e| {
        std.debug.print("{s}\n", .{lines});
        return e;
    };
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(std.testing.allocator);
    try want.appendSlice(std.testing.allocator, "log:");
    for (0..8) |i| try want.print(std.testing.allocator, "{s}true:{d}", .{ if (i == 0) "" else " ", posts });
    try want.append(std.testing.allocator, '\n');
    try std.testing.expectEqualStrings(want.items, lines[(std.mem.lastIndexOf(u8, lines, "log:") orelse 0)..]);
    // The level after the last round is the level after the second.
    try std.testing.expectEqual(@as(usize, 8), Rounds.n);
    try std.testing.expect(Rounds.live[7] <= Rounds.live[1] + Rounds.live[1] / 8 + (64 << 10));
}

var spin_clock: u64 = 0;
fn spinClock() u64 {
    // Every read of the clock is a second later: a loop runs past the
    // task's limit within a few polls.
    spin_clock += 1000;
    return spin_clock;
}

test "script: a task stuck in a loop is stopped, uncatchably, and the page goes on" {
    // The interrupt (`Vm.poll`): past the task limit a script is
    // terminated — its `catch` and `finally` do not run, its microtasks
    // go — the line names the task and the function; the next task runs;
    // an interval stopped three times is cancelled.
    const tp = try TestPage.open(
        \\<body><script>
        \\  var out = [], n = 0;
        \\  setTimeout(function spin() { Promise.resolve().then(function () { out.push('microtask'); }); try { for (;;) {} } catch (e) { out.push('caught'); } finally { out.push('finally'); } }, 0);
        \\  setTimeout(function next() { out.push('next'); }, 1);
        \\  var iv = setInterval(function again() { n++; for (;;) {} }, 5);
        \\  window.report = function () { console.log(out.join(' ') + ' runs:' + n); };
        \\</script></body>
    );
    defer tp.close();
    tp.vm.task_clock = spinClock;
    tp.vm.setTaskDeadline(task_limit_ms);
    tp.page.runScripts();
    var turns: usize = 0;
    while (tp.page.nextDue()) |due| : (turns += 1) {
        if (turns > 50) break;
        tp.page.fake_now = @max(tp.page.fake_now, due);
        _ = tp.page.runDue(tp.page.fake_now);
    }
    tp.vm.setTaskDeadline(0);
    tp.page.runSource("report()", "check");
    const lines = tp.host.lines.items;
    try std.testing.expect(std.mem.indexOf(u8, lines, "err:script: a timer ran past 10 s and was stopped") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "at spin (") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "err:script: a timer stopped 3 times is cancelled") != null);
    const at = std.mem.lastIndexOf(u8, lines, "log:") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("log:next runs:3\n", lines[at..]);
    try std.testing.expectEqual(@as(usize, 0), tp.page.pendingTimers());
}

test "script: a streaming TextDecoder keeps a character a chunk cut, and a Blob of chunks is one text" {
    // Encoding §7.2: `decode(chunk, {stream: true})` carries an unfinished
    // sequence to the next call (each chunk was decoded alone: a cut
    // character became two U+FFFDs); a BOM only at the start; a Blob of
    // byte chunks decodes them as one stream; TextEncoder is the engine's.
    try expectPageLog(
        \\<body><script>
        \\  var o = [], td = new TextDecoder(), e = new TextEncoder();
        \\  var b = e.encode('a\u2014b\u{1F600}c\u00e9');
        \\  var s = '';
        \\  for (var i = 0; i < b.length; i++) s += td.decode(b.subarray(i, i + 1), { stream: true });
        \\  s += td.decode();
        \\  o.push(s === 'a\u2014b\u{1F600}c\u00e9', s.length, b.length);
        \\  o.push(JSON.stringify(td.decode(new Uint8Array([0xe2, 0x80]), { stream: true }) + td.decode()));
        \\  o.push(new TextDecoder().decode(new Uint8Array([0xef, 0xbb, 0xbf, 0x41])), td.decode(new Uint8Array([0x41]), { stream: true }) + td.decode(new Uint8Array([0xef, 0xbb, 0xbf, 0x42])));
        \\  o.push(Array.prototype.join.call(e.encode('\ud800x'), ','), e.encode('').length, e.encode('\u00ff').length);
        \\  var parts = []; for (var j = 0; j < b.length; j += 2) parts.push(b.slice(j, j + 2));
        \\  var bl = new Blob(parts.concat(['!']));
        \\  bl.text().then(function (t) { o.push(t === 'a\u2014b\u{1F600}c\u00e9!', bl.size); console.log(o.join(' ')); });
        \\</script></body>
    ,
        "log:true 7 12 \"\u{FFFD}\" A A\u{FEFF}B 239,191,189,120 0 2 true 13\n",
    );
}

test "script: errors have a V8-shaped stack, kept when made and written when read" {
    // Sites log `e?.stack` ("Error loading async bundle undefined" on the
    // board); bundles call Error.captureStackTrace and set stackTraceLimit.
    try expectPageLog(
        \\<body><script>
        \\  function inner() { return new Error('boom'); }
        \\  function outer() { return inner(); }
        \\  var e = outer(), l = e.stack.split('\n'), o = [];
        \\  o.push(l[0], /^    at inner \(.+:2:\d+\)$/.test(l[1]), /^    at outer \(/.test(l[2]), l.length >= 4, Object.keys(e).length, 'stack' in e);
        \\  var t; try { null.x; } catch (x) { t = x; }
        \\  o.push(t.stack.split('\n')[0].slice(0, 10), t.stack.split('\n').length > 1);
        \\  var c = { name: 'Custom', message: 'm' }; Error.captureStackTrace(c, outer);
        \\  o.push(c.stack.split('\n')[0], /^    at /.test(c.stack.split('\n')[1]));
        \\  Error.stackTraceLimit = 1; o.push(outer().stack.split('\n').length, Error.stackTraceLimit); Error.stackTraceLimit = Infinity; o.push(Error.stackTraceLimit);
        \\  e.stack = 'mine'; o.push(e.stack);
        \\  class Mine extends Error { constructor(m) { super(m); this.name = 'Mine'; } }
        \\  o.push(new Mine('q').stack.split('\n')[0], typeof new DOMException('d', 'NotFoundError').stack);
        \\  console.log(o.join('|'));
        \\</script></body>
    ,
        "log:Error: boom|true|true|true|0|true|TypeError:|true|Custom: m|true|2|1|10|mine|Mine: q|string\n",
    );
}

test "script: console arguments are formatted as a devtools console shows them" {
    // The board's log said `[object Object]` five times on a site; an
    // object, an Error and a node now say what they are.
    try expectPageLog(
        \\<body><div id="d" class="a b"></div><script>
        \\  console.log('plain', 1.5, true, null, undefined, 10n, Symbol('s'));
        \\  console.log({ a: 1, b: 'x', c: [1, 2, { d: { e: 1 } }], f: function named() {} });
        \\  var cyc = { n: 1 }; cyc.self = cyc; console.log(cyc);
        \\  console.error(new TypeError('it broke'));
        \\  console.warn('%s is %d years and %o', 'Al', 41.9, { k: 'v' }, 'extra');
        \\  console.log('%c styled', 'color: red');
        \\  console.log(document.getElementById('d'), document.createTextNode('t'), document);
        \\  console.log([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14]);
        \\  console.log(new Map([[1, 2]]), new Set(), Promise.resolve(1), new Date(0), /x/g);
        \\  class Point { constructor() { this.x = 1; } } console.log(new Point(), Object.defineProperty({}, 'g', { get: function () { throw 1; }, enumerable: true }));
        \\  console.count(); console.count(); console.count('k'); console.countReset(); console.count();
        \\  console.assert(1 === 2, 'not equal'); console.assert(true, 'quiet');
        \\  console.table([1]); console.dir({ z: 1 }); console.group('G'); console.groupEnd(); console.time('t'); console.timeLog('t'); console.timeEnd('t'); console.timeEnd('none');
        \\</script></body>
    ,
        "log:plain 1.5 true null undefined 10n Symbol(s)\n" ++
            "log:{ a: 1, b: 'x', c: [1, 2, {…}], f: [Function: named] }\n" ++
            "log:{ n: 1, self: [Circular] }\n" ++
            "err:TypeError: it broke\n    at inline script:5:3\n" ++
            "warn:Al is 41 years and { k: 'v' } extra\n" ++
            "log: styled\n" ++
            "log:<div id=\"d\" class=\"a b\"> #text \"t\" #document\n" ++
            "log:[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, … 2 more]\n" ++
            "log:Map(1) {…} Set(0) {…} Promise {…} Thu Jan 01 1970 00:00:00 GMT+0000 (Coordinated Universal Time) /x/g\n" ++
            "log:Point { x: 1 } { g: [Getter] }\n" ++
            "log:default: 1\nlog:default: 2\nlog:k: 1\nlog:default: 1\n" ++
            "err:not equal\n" ++
            "log:[1]\nlog:{ z: 1 }\nlog:G\nlog:t: 0.000 ms\nlog:t: 0.000 ms\nwarn:Timer 'none' does not exist\n",
    );
}

test "script: the globals a framework bundle expects are there and work" {
    // The sweep of 2026-12-17: every name here was looked up by a
    // mainstream bundle (a site's cached bundles, and the common set a
    // framework's runtime touches). A name that is absent by decision is
    // in `absent_ok`; anything else missing fails the test with its name.
    try expectPageLog(
        \\<body><script>
        \\  var need = ['AbortController', 'AbortSignal', 'AggregateError', 'Attr', 'Blob', 'BroadcastChannel', 'ByteLengthQueuingStrategy', 'CSS', 'CSSStyleSheet', 'CountQueuingStrategy', 'CustomEvent', 'DOMException', 'DOMMatrix', 'DOMParser', 'DOMPoint', 'DOMRect', 'DecompressionStream', 'Document', 'DocumentFragment', 'Element', 'ErrorEvent', 'Event', 'EventTarget', 'File', 'FileReader', 'FinalizationRegistry', 'FocusEvent', 'FormData', 'HTMLElement', 'Headers', 'History', 'Image', 'InputEvent', 'IntersectionObserver', 'IntersectionObserverEntry', 'Intl', 'KeyboardEvent', 'Location', 'MessageChannel', 'MessageEvent', 'MouseEvent', 'MutationObserver', 'NamedNodeMap', 'Node', 'NodeFilter', 'Notification', 'Performance', 'PerformanceObserver', 'PointerEvent', 'PromiseRejectionEvent', 'Range', 'ReadableStream', 'Request', 'ResizeObserver', 'Response', 'ShadowRoot', 'Text', 'TextDecoder', 'TextDecoderStream', 'TextEncoder', 'TextEncoderStream', 'TransformStream', 'URL', 'URLSearchParams', 'WeakRef', 'WebSocket', 'Worker', 'WritableStream', 'XMLHttpRequest', 'XMLSerializer', 'atob', 'btoa', 'cancelAnimationFrame', 'cancelIdleCallback', 'clearInterval', 'clearTimeout', 'crypto', 'customElements', 'fetch', 'getComputedStyle', 'matchMedia', 'performance', 'queueMicrotask', 'reportError', 'requestAnimationFrame', 'requestIdleCallback', 'setInterval', 'setTimeout', 'structuredClone', 'visualViewport'];
        \\  var missing = need.filter(function (n) { return typeof window[n] === 'undefined'; });
        \\  var o = ['missing:' + missing.join(',')];
        \\  var check = function (name, f) { try { var r = f(); o.push(name + ':' + r); } catch (e) { o.push(name + ':threw ' + e.name + ' ' + e.message); } };
        \\  check('AbortSignal.timeout/any', function () { return typeof AbortSignal.timeout + typeof AbortSignal.any; });
        \\  check('structuredClone', function () { var d = new Date(5), m = new Map([[1, { a: [1] }]]), c = structuredClone({ d: d, m: m, s: new Set([2]), u: new Uint8Array([3]), r: /x/g, big: 2n, und: undefined }); return (c.d instanceof Date) + ',' + c.d.getTime() + ',' + c.m.get(1).a[0] + ',' + c.s.has(2) + ',' + c.u[0] + ',' + c.r.flags + ',' + (c.big === 2n) + ',' + ('und' in c); });
        \\  check('structuredClone-cycle', function () { var a = { n: 1 }; a.self = a; var c = structuredClone(a); return c.self === c; });
        \\  check('structuredClone-fn', function () { try { structuredClone(function () {}); return 'no throw'; } catch (e) { return e.name; } });
        \\  check('crypto', function () { var a = crypto.getRandomValues(new Uint8Array(4)); return a.length + ',' + /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(crypto.randomUUID()) + ',' + typeof crypto.subtle; });
        \\  check('performance', function () { performance.mark('a'); performance.mark('b'); var m = performance.measure('ab', 'a', 'b'); return performance.getEntriesByType('mark').length + ',' + performance.getEntriesByName('ab').length + ',' + (m && m.name) + ',' + typeof PerformanceObserver.supportedEntryTypes; });
        \\  check('navigator', function () { return [typeof navigator.sendBeacon, typeof navigator.userAgentData, typeof navigator.clipboard, typeof navigator.locks, typeof navigator.serviceWorker].join(','); });
        \\  check('intl', function () { return [new Intl.NumberFormat('en-US').format(1234567.891), new Intl.DateTimeFormat('en-US', { year: 'numeric', month: 'short', day: 'numeric', timeZone: 'UTC' }).format(new Date(0)), new Intl.PluralRules('en').select(1), new Intl.PluralRules('en').select(2), new Intl.ListFormat('en').format(['a', 'b', 'c']), (1234.5).toLocaleString('en-US')].join('|'); });
        \\  check('lang', function () { return [Symbol.asyncIterator.toString(), [1, 2, 3].at(-1), [1, 2, 3].findLast(function (x) { return x < 3; }), [3, 1].toSorted().join(''), typeof Object.groupBy, typeof Promise.withResolvers, typeof Promise.allSettled, typeof Promise.any, 'aXa'.replaceAll('a', 'b'), 'ab'.at(-1), new Error('x', { cause: 7 }).cause].join(','); });
        \\  check('dom', function () { var r = new DOMRect(1, 2, 3, 4); return r.right + ',' + new DOMMatrix().isIdentity + ',' + new DOMPoint(1).x + ',' + typeof new CSSStyleSheet().replaceSync + ',' + CSS.escape('a.b') + ',' + matchMedia('(min-width: 1px)').matches; });
        \\  check('events', function () { var t = new EventTarget(), got = 0; t.addEventListener('x', function (e) { got = e.detail; }); t.dispatchEvent(new CustomEvent('x', { detail: 3 })); return got + ',' + new PromiseRejectionEvent('unhandledrejection', { promise: Promise.resolve(), reason: 1 }).reason; });
        \\  check('filereader', function () { var fr = new FileReader(); return typeof fr.readAsText + ',' + FileReader.DONE; });
        \\  console.log(o.join(' | '));
        \\</script></body>
    ,
        "log:missing: | AbortSignal.timeout/any:functionfunction | structuredClone:true,5,1,true,3,g,true,true | structuredClone-cycle:true | structuredClone-fn:DataCloneError | crypto:4,true,object | performance:2,1,ab,object | navigator:function,undefined,object,object,undefined | intl:1,234,567.891|Jan 1, 1970|one|other|a, b, and c|1,234.5 | lang:Symbol(Symbol.asyncIterator),3,2,13,function,function,function,function,bXb,b,7 | dom:4,true,1,function,a\\.b,true | events:3,1 | filereader:function,2\n",
    );
}

test "script: the caught-exception log says what failed even when the page swallows it" {
    // A site's feed loader caught every exception and turned it into an
    // event nobody logged; the log now says each distinct one once.
    const tp = try TestPage.open(
        \\<body><script>
        \\  try { undefinedThing(); } catch (e) {}
        \\  for (var i = 0; i < 5; i++) try { null.x; } catch (e) {}
        \\  try { document.createElement(''); } catch (e) {}
        \\  var t = typeof nope, plain = ({}).userAgentData;
        \\  var a = navigator.userAgentData, b = navigator.userAgentData, c = document.body.attachInternals;
        \\  window.addEventListener('unhandledrejection', function (e) { console.log('heard', e instanceof PromiseRejectionEvent, e.reason.message); if (e.reason.message === 'handled') e.preventDefault(); });
        \\  Promise.reject(new Error('handled'));
        \\  Promise.reject(new Error('left'));
        \\  window.dispatchEvent(new ErrorEvent('error', { message: 'a library says' }));
        \\  for (var j = 0; j < 60; j++) try { undefined['p' + j]; } catch (e) {}
        \\</script></body>
    );
    defer tp.close();
    tp.page.log_caught = true;
    tp.page.runScripts();
    const out = tp.host.lines.items;
    const want = [_][]const u8{
        "log:caught: ReferenceError: undefinedThing is not defined at inline script:2:",
        "log:caught: TypeError: ",
        "log:caught: InvalidCharacterError: ",
        "log:caught: missing: navigator.userAgentData is a web API this engine lacks",
        "log:caught: missing: an element.attachInternals is a web API",
        "log:heard true handled",
        "log:caught: Error: handled",
        "log:heard true left",
        "err:script: uncaught Error: left",
        "log:caught: an error event dispatched at the window: a library says",
        "log:caught: 1 more distinct exceptions not shown (the first 40 were)",
    };
    for (want) |w| if (std.mem.indexOf(u8, out, w) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ w, out });
        return error.TestUnexpectedResult;
    };
    // Each distinct one once: the loop's TypeError and the second read
    // of the same missing API are not said again; `typeof` and a plain
    // object's miss are never said.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "(reading 'x')"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "missing: navigator.userAgentData"));
    try std.testing.expect(std.mem.indexOf(u8, out, "ReferenceError: nope") == null);
}

test "script: a read of null says where the null came from" {
    // A third-party widget on a Pi failed with "Cannot read properties of
    // null (reading '1')" and nothing else (2026-12-19): the log now names
    // the expression that produced the null, quoting a string only when
    // the engine supplied it.
    const tp = try TestPage.open(
        \\<body><script>
        \\  try { var m = navigator.userAgent.match(/Chrome\/(\d+)/); m[1]; } catch (e) {}
        \\  try { var secret = 'private-' + 'token-value'; secret.match(/zz(z)/)[1]; } catch (e) {}
        \\  try { location.ancestorOriginz.slice(0); } catch (e) {}
        \\  try { document.querySelector('#nope').id; } catch (e) {}
        \\  try { var a = [1]; a[3].x; } catch (e) {}
        \\  try { var o = {}; o.notHere(); } catch (e) {}
        \\</script></body>
    );
    defer tp.close();
    tp.page.log_caught = true;
    tp.page.runScripts();
    const out = tp.host.lines.items;
    const want = [_][]const u8{
        "(reading '1'); the null came from String.prototype.match (no match) on a ",
        "-byte string, the user agent: \"Mozilla/5.0 (moss; ",
        "(reading '1'); the null came from String.prototype.match (no match) on a 19-byte string at",
        "(reading 'slice'); the undefined came from property 'ancestorOriginz' of Location, which it lacks",
        "(reading 'id'); the null came from Document.querySelector",
        "(reading 'x'); the undefined came from element [3] of an Array of length 1",
        "undefined is not a function; the undefined came from property 'notHere' of an Object, which it lacks",
    };
    for (want) |w| if (std.mem.indexOf(u8, out, w) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ w, out });
        return error.TestUnexpectedResult;
    };
    // A page's own string is measured, never quoted.
    try std.testing.expect(std.mem.indexOf(u8, out, "private-token") == null);
}

test "script: a cross-origin frame has its own document and origin, and only the safe window members" {
    // The third-party widget's shape (2026-12-19): the page makes an
    // invisible frame of another origin with a query; the frame's script
    // reads its own location, referrer and name, resolves URLs against
    // its own base, is held off the parent, and talks to it by messages.
    const tp = try TestPage.open(
        \\<body><script>
        \\  var got = [];
        \\  window.addEventListener('message', function (e) { got.push(JSON.stringify(e.data) + '|' + e.origin + '|' + (e.source === f.contentWindow)); });
        \\  var f = document.createElement('iframe');
        \\  f.setAttribute('name', 'widget');
        \\  f.src = 'http://other.test:9090/w/anchor.html?k=1#frag';
        \\  f.style.display = 'none';
        \\  document.body.appendChild(f);
        \\</script></body>
    );
    defer tp.close();
    tp.host.page = &tp.page;
    tp.host.frame_doc =
        \\<html><body><script id="s">
        \\  var r = [location.href, location.origin, location.search, location.hash, document.URL, document.referrer, location.ancestorOrigins.length, location.ancestorOrigins[0], location.ancestorOrigins.contains('http://example.test:8080'), window.name, self === top, parent === top, document.currentScript && document.currentScript.id, document.scripts.length, document.readyState];
        \\  var a = document.createElement('a'); a.href = 'api2/log'; r.push(a.href);
        \\  var x = new XMLHttpRequest(); x.open('GET', 'api2/jserrorlogging', false); x.send(); r.push(x.responseURL);
        \\  try { parent.document; r.push('read parent.document'); } catch (e) { r.push(e.name); }
        \\  try { r.push(String(frameElement)); } catch (e) { r.push('fe:' + e.name); }
        \\  try { parent.location.href; r.push('read parent href'); } catch (e) { r.push('href:' + e.name); }
        \\  r.push(typeof parent.postMessage, parent.length, parent.frames === parent, parent.self === parent, parent.closed);
        \\  window.addEventListener('message', function (e) {
        \\    parent.postMessage({ echo: e.data, origin: e.origin, srcIsParent: e.source === parent, ports: e.ports.length }, 'http://example.test:8080');
        \\    if (e.ports[0]) e.ports[0].postMessage('via port');
        \\  });
        \\  parent.postMessage('wrong origin', 'http://nope.test');
        \\  parent.postMessage({ ready: r }, 'http://example.test:8080');
        \\  localStorage.setItem('k', 'v');
        \\</script></body></html>
    ;
    tp.page.runScripts();
    var t: f64 = 0;
    while (t < 200) : (t += 10) _ = tp.page.runDue(t);
    try tp.evalOk(
        \\var cw = f.contentWindow, o = [];
        \\o.push(f.contentDocument === null, cw === frames[0], window.length, cw.parent === window, cw.top === window, cw.closed, typeof cw.postMessage, cw.self === cw, cw.window === cw);
        \\try { cw.document; o.push('read'); } catch (e) { o.push(e.name); }
        \\try { 'document' in cw; o.push('in'); } catch (e) { o.push(e.name); }
        \\try { cw.location.href; o.push('href read'); } catch (e) { o.push(e.name); }
        \\try { cw.foo = 1; o.push('set'); } catch (e) { o.push(e.name); }
        \\o.push(Object.getPrototypeOf(cw) === null, cw.then === undefined);
        \\console.log('parent:', o.join(','));
        \\console.log('got:', got.join(' ; '));
        \\var mc = new MessageChannel();
        \\mc.port1.onmessage = function (e) { console.log('port:', e.data); };
        \\cw.postMessage({ hello: 1 }, 'http://other.test:9090', [mc.port2]);
        \\cw.postMessage('dropped', 'http://example.test:8080');
    );
    t = 200;
    while (t < 400) : (t += 10) _ = tp.page.runDue(t);
    try tp.evalOk("console.log('got2:', got.slice(1).join(' ; '))");
    const out = tp.host.lines.items;
    const want = [_][]const u8{
        "got: {\"ready\":[\"http://other.test:9090/w/anchor.html?k=1#frag\",\"http://other.test:9090\",\"?k=1\",\"#frag\",\"http://other.test:9090/w/anchor.html?k=1#frag\",\"http://example.test:8080/\",1,\"http://example.test:8080\",true,\"widget\",false,true,\"s\",1,\"loading\",\"http://other.test:9090/w/api2/log\",\"http://other.test:9090/w/api2/jserrorlogging\",\"SecurityError\",\"null\",\"href:SecurityError\",\"function\",1,true,true,false]}|http://other.test:9090|true",
        "parent: true,true,1,true,true,false,function,true,true,SecurityError,SecurityError,SecurityError,SecurityError,true,true",
        "got2: {\"echo\":{\"hello\":1},\"origin\":\"http://example.test:8080\",\"srcIsParent\":true,\"ports\":1}|http://other.test:9090|true",
        "port: via port",
    };
    for (want) |w| if (std.mem.indexOf(u8, out, w) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ w, out });
        return error.TestUnexpectedResult;
    };
    // The message to the wrong origin and the one the frame was not of
    // were dropped: one 'ready', one echo.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "wrong origin") + 1);
    try std.testing.expect(std.mem.indexOf(u8, out, "dropped") == null);
    // The host was asked for slot 1 from the page's document, by the
    // default policy; the frame's storage was asked as slot 1.
    try std.testing.expect(std.mem.indexOf(u8, tp.host.frames_asked.items, "http://other.test:9090/w/anchor.html?k=1#frag from 0 as 1 policy 0;") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, tp.host.storage_docs.items, '1') != null);
}

test "script: a frame that forbids framing, a sandboxed one, srcdoc and about:blank" {
    const tp = try TestPage.open(
        \\<body>
        \\<iframe id="deny" src="http://other.test:9090/deny"></iframe>
        \\<iframe id="sb" sandbox srcdoc="<script>parent.ran = 1</script><p>x</p>"></iframe>
        \\<iframe id="sbs" sandbox="allow-scripts" srcdoc="<script>try { parent.document; parent.leak = 1 } catch (e) { top.postMessage(e.name + ':' + location.origin + ':' + origin, '*') }</script>"></iframe>
        \\<iframe id="sd" srcdoc="<p id=q>hi</p><script>parent.sd = document.getElementById('q').textContent + ':' + location.href + ':' + (parent.document.title)</script>"></iframe>
        \\<iframe id="blank"></iframe>
        \\<script>
        \\  var loads = [], msgs = [];
        \\  window.onmessage = function (e) { msgs.push(e.data + '|' + e.origin); };
        \\  ['deny', 'sb', 'sbs', 'sd', 'blank'].forEach(function (id) { document.getElementById(id).addEventListener('load', function () { loads.push(id); }); });
        \\  document.title = 'T';
        \\</script></body>
    );
    defer tp.close();
    tp.page.runScripts();
    var t: f64 = 0;
    while (t < 200) : (t += 10) _ = tp.page.runDue(t);
    try tp.evalOk(
        \\var b = document.getElementById('blank');
        \\console.log('r:', loads.sort().join(','), typeof ran, typeof leak, sd, msgs.join(';'), b.contentDocument.body !== null, b.contentWindow.location.href, b.contentDocument.URL, document.getElementById('deny').contentDocument === null, document.getElementById('deny').contentWindow.location !== undefined);
    );
    const out = tp.host.lines.items;
    const w = "r: blank,deny,sb,sbs,sd undefined undefined hi:about:srcdoc:T SecurityError:null:null|null true about:blank about:blank true true";
    if (std.mem.indexOf(u8, out, w) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ w, out });
        return error.TestUnexpectedResult;
    }
}

test "script: a frame removed tears its realm down, and frames made and removed in a loop return the heap" {
    const tp = try TestPage.open(
        \\<body><script>
        \\  var n = 0;
        \\  function once() {
        \\    var f = document.createElement('iframe');
        \\    f.src = 'http://other.test:9090/w/anchor.html?n=' + (n++);
        \\    document.body.appendChild(f);
        \\    return f;
        \\  }
        \\</script></body>
    );
    defer tp.close();
    tp.host.frame_doc = "<html><body><script>var big = []; for (var i = 0; i < 2000; i++) big.push({ i: i, s: 'x' + i }); setInterval(function () { parent.postMessage('tick', '*'); }, 5);</script></body></html>";
    tp.page.runScripts();
    var t: f64 = 0;
    var live: [3]usize = undefined;
    for (0..30) |round| {
        try tp.evalOk("var fr = once();");
        var k: usize = 0;
        while (k < 4) : (k += 1) {
            t += 10;
            _ = tp.page.runDue(t);
        }
        try tp.evalOk("fr.remove(); fr = null;");
        t += 10;
        _ = tp.page.runDue(t);
        tp.vm.heap.collect();
        tp.vm.heap.collect();
        if (round == 9) live[0] = tp.vm.heap.live_bytes;
        if (round == 19) live[1] = tp.vm.heap.live_bytes;
        if (round == 29) live[2] = tp.vm.heap.live_bytes;
    }
    // Every frame's realm went: the realms are the page's alone, no
    // timer of a frame is left, and the heap is level across the rounds.
    try std.testing.expectEqual(@as(usize, 1), tp.vm.realms.items.len);
    try std.testing.expectEqual(@as(usize, 0), tp.page.timers.items.len);
    try std.testing.expectEqual(@as(u32, 30), tp.page.frames_torn);
    try std.testing.expect(live[2] <= live[0] + (64 << 10));
    try std.testing.expect(live[1] <= live[0] + (64 << 10));
}

test "script: a cross-origin frame's own window is its own, and a refused read of the parent's is a catchable SecurityError that the log names" {
    // The widget's frame threw "Blocked a frame … (document of a window
    // of <the page>)" at its start on the board (2026-12-19). Every way
    // a frame's script reaches its own window must be its own (no
    // throw); every read of the parent's document must be a DOMException
    // of the frame's realm, named SecurityError, code 18, caught where
    // the script catches it; and an uncaught one says which member, of
    // which window, reached how.
    const tp = try TestPage.open(
        \\<body><script>
        \\  var f = document.createElement('iframe');
        \\  f.src = 'http://other.test:9090/w/anchor.html';
        \\  document.body.appendChild(f);
        \\</script></body>
    );
    defer tp.close();
    tp.host.frame_doc =
        \\<html><body><script id="s">
        \\  var ok = [], bad = [];
        \\  var own = function (n, f) { try { var v = f(); if (v && v.nodeType === 9 && v === document) ok.push(n); else bad.push(n + ':' + v); } catch (e) { bad.push(n + ' threw ' + e.name); } };
        \\  own('document', function () { return document; });
        \\  own('window', function () { return window.document; });
        \\  own('self', function () { return self.document; });
        \\  own('globalThis', function () { return globalThis.document; });
        \\  own('window.window', function () { return window.window.document; });
        \\  own('frames', function () { return frames.document; });
        \\  own('defaultView', function () { return document.defaultView.document; });
        \\  own('ownerDocument', function () { return document.body.ownerDocument.defaultView.document; });
        \\  own('currentScript', function () { return document.currentScript.ownerDocument; });
        \\  own('this', function () { return this.document; });
        \\  own('sloppy this', (function () { return function () { return (function () { return this; })().document; }; })());
        \\  own('event.view', function () { var v; var e = new UIEvent('x', { view: window }); return e.view.document; });
        \\  own('location', function () { return location.href.indexOf('other.test') > 0 ? document : null; });
        \\  var safe = [];
        \\  try { safe.push(parent.length, parent.frames === parent, top === parent, window.parent !== window, typeof parent.postMessage, window.opener); } catch (e) { bad.push('safe threw ' + e.name); }
        \\  var xo = [];
        \\  var catchIt = function (n, f) { try { f(); xo.push(n + ':read'); } catch (e) { xo.push(n + ':' + e.name + ':' + e.code + ':' + (e instanceof DOMException) + ':' + (e instanceof Error)); } };
        \\  catchIt('parent.document', function () { return parent.document; });
        \\  catchIt('top.document', function () { return top.document; });
        \\  catchIt('typeof', function () { return typeof parent.document; });
        \\  catchIt('in', function () { return 'document' in parent; });
        \\  catchIt('href', function () { return !!parent.location.href; });
        \\  parent.postMessage({ ok: ok.join(','), bad: bad.join(','), safe: safe.join(','), xo: xo.join(' ') }, '*');
        \\  top.document;
        \\</script></body></html>
    ;
    try tp.evalOk("window.got = []; window.addEventListener('message', function (e) { got.push(JSON.stringify(e.data)); })");
    tp.page.runScripts();
    var t: f64 = 0;
    while (t < 100) : (t += 10) _ = tp.page.runDue(t);
    try tp.evalOk("console.log('got:', got.join(' '))");
    const out = tp.host.lines.items;
    const want = [_][]const u8{
        "got: {\"ok\":\"document,window,self,globalThis,window.window,frames,defaultView,ownerDocument,currentScript,this,sloppy this,event.view,location\",\"bad\":\"\",\"safe\":\"1,true,true,true,function,\",",
        "\"xo\":\"parent.document:SecurityError:18:true:true top.document:SecurityError:18:true:true typeof:SecurityError:18:true:true in:SecurityError:18:true:true href:SecurityError:18:true:true\"}",
        "the read was 'document' of the top window (document 0, cross-origin); the Window was reached as: top",
    };
    for (want) |w| if (std.mem.indexOf(u8, out, w) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ w, out });
        return error.TestUnexpectedResult;
    };
}

test "script: what a widget's frame reads at its start has the shapes browsers give" {
    // The values a third-party widget reads first (boot/web/widget.html
    // checks the same on the target): each of the type and shape a
    // browser gives, never null or undefined where a browser has a
    // string, an array or an object.
    const tp = try TestPage.open(
        \\<body><script>
        \\  var f = document.createElement('iframe');
        \\  f.setAttribute('name', 'w-frame');
        \\  f.src = 'http://other.test:9090/w/widget.html?k=abc#frag';
        \\  document.body.appendChild(f);
        \\</script></body>
    );
    defer tp.close();
    tp.host.frame_doc =
        \\<html><body><script id="w">
        \\  var fails = [];
        \\  var t = function (name, f) { try { if (!f()) fails.push(name); } catch (e) { fails.push(name + ' threw ' + e.message); } };
        \\  var str = function (v) { return typeof v === 'string'; };
        \\  var num = function (v) { return typeof v === 'number' && isFinite(v); };
        \\  var fn = function (v) { return typeof v === 'function'; };
        \\  t('location.hash', function () { return location.hash === '#frag'; });
        \\  t('ancestorOrigins', function () { return location.ancestorOrigins.length === 1 && location.ancestorOrigins.item(0) === 'http://example.test:8080'; });
        \\  t('referrer', function () { return document.referrer === 'http://example.test:8080/'; });
        \\  t('domain', function () { return document.domain === 'other.test'; });
        \\  t('currentScript', function () { return document.currentScript.id === 'w'; });
        \\  t('scripts', function () { return document.scripts.length === 1; });
        \\  t('cookie', function () { return str(document.cookie); });
        \\  t('name', function () { return window.name === 'w-frame'; });
        \\  t('ua', function () { return /^Mozilla\/5\.0 \([^)]+\) /.test(navigator.userAgent) && navigator.userAgent.match(/\(([^)]*)\)/) !== null; });
        \\  t('languages', function () { return Array.isArray(navigator.languages) && str(navigator.languages[0]); });
        \\  t('platform', function () { return str(navigator.platform); });
        \\  t('hardwareConcurrency', function () { return num(navigator.hardwareConcurrency); });
        \\  t('deviceMemory', function () { return num(navigator.deviceMemory); });
        \\  t('plugins', function () { return num(navigator.plugins.length) && fn(navigator.plugins.item); });
        \\  t('mimeTypes', function () { return num(navigator.mimeTypes.length); });
        \\  t('webdriver', function () { return navigator.webdriver === false; });
        \\  t('screen', function () { return num(screen.width) && num(screen.height) && num(screen.availWidth) && num(screen.colorDepth); });
        \\  t('window sizes', function () { return num(innerWidth) && num(innerHeight) && num(outerWidth) && num(outerHeight) && num(devicePixelRatio); });
        \\  t('performance', function () { return num(performance.now()) && num(performance.timing.navigationStart) && num(performance.timeOrigin) && Array.isArray(performance.getEntriesByType('navigation')) && Array.isArray(performance.getEntries()); });
        \\  t('timeZone', function () { return str(Intl.DateTimeFormat().resolvedOptions().timeZone); });
        \\  t('stack', function () { var s = new Error('x').stack; return str(s) && /\n    at /.test(s); });
        \\  t('native toString', function () { return /^function \w*\(\) \{\s*\[native code\]\s*\}$/.test(Function.prototype.toString.call(Math.max)) && /\[native code\]/.test(String(document.createElement)); });
        \\  t('canvas', function () { var c = document.createElement('canvas'); return c.getContext('2d') === null && /^data:[^,]*,/.test(c.toDataURL()) && c.width === 300 && c instanceof HTMLCanvasElement; });
        \\  t('crypto', function () { return crypto.getRandomValues(new Uint8Array(8)).length === 8; });
        \\  t('TextEncoder', function () { return new TextEncoder().encode('ab').length === 2; });
        \\  t('base64', function () { return atob(btoa('moss')) === 'moss'; });
        \\  t('raf', function () { return fn(requestAnimationFrame); });
        \\  t('MutationObserver', function () { return fn(new MutationObserver(function () {}).observe); });
        \\  t('history', function () { return num(history.length) && history.state === null; });
        \\  t('origin', function () { return origin === 'http://other.test:9090' && isSecureContext === false; });
        \\  parent.postMessage('fails: ' + (fails.join(' | ') || 'none'), '*');
        \\</script></body></html>
    ;
    tp.page.log_caught = true;
    try tp.evalOk("window.onmessage = function (e) { console.log(e.data); };");
    tp.page.runScripts();
    var t: f64 = 0;
    while (t < 100) : (t += 10) _ = tp.page.runDue(t);
    const out = tp.host.lines.items;
    if (std.mem.indexOf(u8, out, "log:fails: none") == null) {
        std.debug.print("{s}\n", .{out});
        return error.TestUnexpectedResult;
    }
}

test "script: the APIs a feed's partial loader uses on a reply, each as a browser answers" {
    // A site's feed loads its next part by fetching markup and putting it
    // in place; the loader catches every error, so each step is checked
    // here against what a browser does.
    try expectPageLog(
        \\<body><div id="feed"></div><script>
        \\  var o = [], log = function () { o.push(Array.prototype.join.call(arguments, ':')); };
        \\  var upgraded = 0;
        \\  customElements.define('x-post', class extends HTMLElement { connectedCallback() { upgraded++; } });
        \\  var markup = '<x-post id="p1"><template shadowrootmode="open"><slot></slot><b>in</b></template>light</x-post><x-post id="p2">two</x-post>';
        \\  var d = new DOMParser().parseFromString(markup, 'text/html');
        \\  log('parse', d.body.children.length, !!d.getElementById('p1').shadowRoot, d.getElementById('p1').shadowRoot && d.getElementById('p1').shadowRoot.innerHTML, d.contentType);
        \\  var u = Document.parseHTMLUnsafe(markup);
        \\  log('unsafe', !!u.getElementById('p1').shadowRoot, u.getElementById('p1').getHTML({ serializableShadowRoots: true }).length > 0);
        \\  var t = document.createElement('template'); t.innerHTML = markup;
        \\  log('template', t.content.childNodes.length, t.content.firstChild.localName, t.content.firstChild.shadowRoot ? 'shadow' : 'no-shadow');
        \\  var host = document.createElement('div'); host.setHTMLUnsafe(markup);
        \\  log('setHTMLUnsafe', host.children.length, !!host.firstChild.shadowRoot);
        \\  var imported = document.importNode(d.getElementById('p2'), true);
        \\  log('import', imported.ownerDocument === document, imported.textContent, d.getElementById('p2') !== null);
        \\  var adopted = document.adoptNode(d.getElementById('p2'));
        \\  log('adopt', adopted.ownerDocument === document, adopted.parentNode, d.getElementById('p2'));
        \\  var feed = document.getElementById('feed');
        \\  var r = document.createRange(); r.selectNodeContents(feed);
        \\  var frag = r.createContextualFragment('<x-post id="c1">ctx</x-post><span>s</span>');
        \\  log('contextual', frag.childNodes.length, upgraded);
        \\  feed.appendChild(frag);
        \\  log('upgraded-after-insert', upgraded, document.getElementById('c1') instanceof HTMLElement);
        \\  feed.insertAdjacentHTML('beforeend', '<x-post id="a1">adj</x-post>');
        \\  log('adjacent', feed.lastElementChild.id, upgraded);
        \\  var n1 = document.createElement('i'), n2 = document.createElement('u');
        \\  feed.firstElementChild.after(n1, 'txt'); feed.firstElementChild.before(n2);
        \\  log('after-before', Array.prototype.map.call(feed.childNodes, function (n) { return n.nodeName; }).join(','));
        \\  n1.replaceWith(document.createElement('em')); feed.replaceChildren(document.createElement('p'), 'end');
        \\  log('replace', feed.innerHTML);
        \\  var x = new XMLSerializer().serializeToString(new DOMParser().parseFromString('<p a="1&amp;2">x<br>y</p>', 'text/html').body.firstChild);
        \\  log('xml', x, new DOMParser().parseFromString(x, 'text/html').body.innerHTML);
        \\  var sr = document.createElement('div'); var root = sr.attachShadow({ mode: 'open' }); root.innerHTML = '<slot name="after"></slot>';
        \\  document.body.appendChild(sr);
        \\  var slotted = 0; root.firstChild.addEventListener('slotchange', function () { slotted++; });
        \\  var part = document.createElement('div'); part.slot = 'after'; sr.appendChild(part);
        \\  var io = new IntersectionObserver(function () {}); io.observe(part);
        \\  (async function () {
        \\    await Promise.resolve();
        \\    log('slotchange', slotted, part.assignedSlot === root.firstChild);
        \\    var resp = await fetch('/api/data.json');
        \\    log('fetch', resp.ok, resp.status, resp.url, resp.redirected, resp.headers.get('Content-Type'), (await resp.text()).length);
        \\    var ac = new AbortController(); var p = fetch('/api/data.json', { signal: ac.signal }); ac.abort();
        \\    try { var rr = await p; log('abort-late', rr.status); } catch (e) { log('abort-late', e.name); }
        \\    var ac2 = new AbortController(); ac2.abort(new Error('mine'));
        \\    try { await fetch('/api/data.json', { signal: ac2.signal }); } catch (e) { log('abort-reason', e.message); }
        \\    console.log(o.join(' | '));
        \\  })();
        \\</script></body>
    ,
        "log:parse:2:false::text/html | unsafe:true:true | template:2:x-post:no-shadow | setHTMLUnsafe:2:true | import:true:two:true | adopt:true:: | contextual:2:0 | upgraded-after-insert:1:true | adjacent:a1:2 | after-before:U,X-POST,I,#text,SPAN,X-POST | replace:<p></p>end | xml:<p xmlns=\"http://www.w3.org/1999/xhtml\" a=\"1&amp;2\">x<br />y</p>:<p xmlns=\"http://www.w3.org/1999/xhtml\" a=\"1&amp;2\">x<br>y</p> | slotchange:1:true | fetch:true:200:http://example.test:8080/api/data.json:false:application/json:8 | abort-late:AbortError | abort-reason:mine\n",
    );
}
